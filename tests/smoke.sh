#!/usr/bin/env bash
# After install: traffic through TMM end to end. A Gateway with a VIP from the listener pool, an
# HTTPRoute to an echo backend, requests from a client pod; then the Gateway is removed again.
#   tests/smoke.sh --cluster clusters/bnk-eks-lab.yaml [--keep]
set -euo pipefail
KEEP=0
while [[ $# -gt 0 ]]; do case "$1" in --cluster) F=$2; shift 2;; --keep) KEEP=1; shift;; *) echo "unknown $1"; exit 2;; esac; done
N="$(yq -r .name "$F")"; R="$(yq -r .aws.region "$F")"; NS=bnk-smoke
FACTS="$(aws ssm get-parameter --region "$R" --name "/bnk-cloud-deploy/$N/facts" --query Parameter.Value --output text)"
EXT="$(jq -r .subnets.ext.cidr <<<"$FACTS")"; VIP="${EXT%.*/*}.150"
pass=0; fail=0; t() { if eval "$2"; then echo "PASS $1"; pass=$((pass+1)); else echo "FAIL $1"; fail=$((fail+1)); fi; }

t "licence Active" '[[ "$(kubectl -n f5-cne-core get license bnk-license -o jsonpath={.status.state})" == Active ]]'
t "Infra Programmed" 'kubectl -n f5-cne-system get infra infra -o jsonpath="{.status.conditions[?(@.type==\"Programmed\")].status}" | grep -qx True'
t "TMM pod Running" 'kubectl -n f5-cne-system get pods -l app=f5-tmm -o jsonpath="{.items[*].status.phase}" | grep -q Running'
t "controller has IRSA credentials" 'kubectl -n f5-cne-system get deploy f5-cne-controller -o json | jq -e "[.spec.template.spec.containers[].env[]?.name] | index(\"AWS_ROLE_ARN\")" >/dev/null || kubectl -n f5-cne-system get pods -l app=f5-cne-controller -o json | jq -e "[.items[0].spec.containers[].env[]?.name] | index(\"AWS_ROLE_ARN\")" >/dev/null'

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: echo, namespace: $NS}
spec:
  replicas: 2
  selector: {matchLabels: {app: echo}}
  template:
    metadata: {labels: {app: echo}}
    spec: {containers: [{name: echo, image: registry.k8s.io/e2e-test-images/agnhost:2.53, args: [netexec, --http-port=8080]}]}
---
apiVersion: v1
kind: Service
metadata: {name: echo, namespace: $NS}
spec: {selector: {app: echo}, ports: [{port: 8080}]}
---
apiVersion: gateway.k8s.f5.com/v1alpha1
kind: GatewaySettings
metadata: {name: smoke, namespace: $NS}
spec:
  ingressConfig:
    defaultListenerNetwork:
      ipamRefs: [{name: listener-pool}]
      networkRefs: [{name: ext-vlan-infra}]
      sourceNATConfig: {type: Automap}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: smoke, namespace: $NS}
spec:
  gatewayClassName: $N-gatewayclass
  infrastructure: {parametersRef: {group: gateway.k8s.f5.com, kind: GatewaySettings, name: smoke}}
  addresses: [{type: IPAddress, value: "$VIP"}]
  listeners: [{name: http, port: 80, protocol: HTTP}]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: smoke, namespace: $NS}
spec:
  parentRefs: [{name: smoke}]
  rules: [{backendRefs: [{name: echo, port: 8080}]}]
YAML
kubectl -n "$NS" rollout status deploy/echo --timeout=180s >/dev/null
t "Gateway Programmed" 'for i in $(seq 30); do kubectl -n $NS get gateway smoke -o jsonpath="{.status.conditions[?(@.type==\"Programmed\")].status}" | grep -qx True && break; sleep 10; done; kubectl -n $NS get gateway smoke -o jsonpath="{.status.conditions[?(@.type==\"Programmed\")].status}" | grep -qx True'
# The controller (2.4.3, v14.91.12) sometimes assigns, unassigns and re-assigns the VIP within ~3 s
# while a new Gateway reconciles. After such a flap the address took 60-80 s to show on the ENI
# (single assign: 13 s), and in production run 52752014461 more than 180 s, while 20/20 requests
# through the VIP passed right after. The contract is that the VIP lands on TMM's ENI and stays there:
# wait up to VIP_WAIT (default 420 s), report how long it took, and check again after the traffic.
VIP_WAIT="${VIP_WAIT:-420}"
ENI="$(jq -r .enis.ext.id <<<"$FACTS")"
eni_ips() { aws ec2 describe-network-interfaces --region "$R" --network-interface-ids "$ENI" \
  --query "NetworkInterfaces[0].PrivateIpAddresses[].PrivateIpAddress" --output text | tr "\t" "\n"; }
vip_on_eni() { eni_ips | grep -qx "$VIP"; }
vip_evidence() {   # the cluster is gone by the time anyone reads the job log: put the evidence in it
  echo "    ENI $ENI holds: $(eni_ips | tr "\n" " ")" >&2
  kubectl -n f5-cne-system logs deploy/f5-cne-controller --since=15m 2>/dev/null | grep -F "$VIP" | tail -20 | sed 's/^/    /' >&2 || true
}
wait_vip() { local s=$SECONDS; until vip_on_eni; do (( SECONDS - s >= VIP_WAIT )) && { vip_evidence; return 1; }; sleep 5; done
  echo "    VIP on the ENI after $(( SECONDS - s )) s" >&2; }
t "VIP $VIP is on TMM's ENI (cloud mode, via IRSA)" 'wait_vip'
# The address on the ENI is not the whole data path: in production run 52943062063 the VIP was on the
# ENI after 6 s and the 20 requests right after it failed (their output was not kept, so the cause is
# unconfirmed). So: one client pod, a warm-up of up to TRAFFIC_WARMUP s (default 120) until the first
# good answer, then 20 requests that must all pass. Every attempt's result is kept, and printed on
# failure, with the route state, because the cluster is gone by the time anyone reads the log.
TRAFFIC_WARMUP="${TRAFFIC_WARMUP:-120}"
# Not "kubectl run -i --rm": it attaches after the container starts, and a client that finishes in a
# second loses its output (run 52968168703 kept only kubectl's banner). Run to completion, then read
# the log, which keeps every line however fast the pod was.
CLIENT="curl-$RANDOM"
kubectl -n "$NS" run "$CLIENT" --restart=Never --image=curlimages/curl:8.11.1 --command -- \
  sh -c "s=\$(date +%s); w=0
    until curl -sf -m 3 -o /dev/null http://$VIP/hostname; do
      [ \$((\$(date +%s) - s)) -ge $TRAFFIC_WARMUP ] && { echo WARMUP=timeout; break; }; w=\$((w+1)); sleep 2; done
    echo WARMUP=\$((\$(date +%s) - s))s_after_\${w}_failures
    ok=0; for i in \$(seq 20); do
      r=\$(curl -sS -m 3 -w ' code=%{http_code}' http://$VIP/hostname 2>&1) && ok=\$((ok+1)); echo \"\$r\"; done
    echo OK=\$ok" >/dev/null
phase=""; for _ in $(seq $(( (TRAFFIC_WARMUP + 240) / 5 ))); do
  phase="$(kubectl -n "$NS" get pod "$CLIENT" -o jsonpath='{.status.phase}' 2>/dev/null)"
  [[ "$phase" == Succeeded || "$phase" == Failed ]] && break; sleep 5; done
# shellcheck disable=SC2034  # read inside the eval in t()
out="$(kubectl -n "$NS" logs "$CLIENT" 2>&1 || true)"
[[ "$phase" == Succeeded || "$phase" == Failed ]] || out+=$'\n'"client pod $CLIENT never finished (phase '${phase:-none}'): $(kubectl -n "$NS" describe pod "$CLIENT" 2>&1 | sed -n '/^Events:/,$p' | tail -8)"
kubectl -n "$NS" delete pod "$CLIENT" --wait=false >/dev/null 2>&1 || true
traffic_evidence() {
  sed 's/^/    client: /' <<<"$out" | tail -30 >&2
  kubectl -n "$NS" get gateway,httproute,pods,endpointslices -o wide 2>&1 | sed 's/^/    /' >&2 || true
  kubectl -n "$NS" get httproute -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.parents[*].conditions[*].type}={.status.parents[*].conditions[*].status}{"\n"}{end}' 2>&1 | sed 's/^/    /' >&2 || true
}
grep -o 'WARMUP=[^ ]*' <<<"$out" | sed 's/^/    /' >&2 || true
t "20/20 requests through the VIP" 'grep -q "OK=20" <<<"$out" || { traffic_evidence; false; }'
t "both echo pods answered (load balanced)" '[[ $(grep "^echo-" <<<"$out" | sed "s/ code=.*//" | sort -u | wc -l) -ge 2 ]]'
t "VIP $VIP still on TMM's ENI after the traffic" 'vip_on_eni || { vip_evidence; false; }'
[[ "$KEEP" == 1 ]] || kubectl delete namespace "$NS" --wait=false >/dev/null
echo "smoke: $pass passed, $fail failed"; exit $(( fail > 0 ))
