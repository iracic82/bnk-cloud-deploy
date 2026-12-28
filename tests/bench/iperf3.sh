#!/usr/bin/env bash
# L4 throughput through TMM vs pod-to-pod. Server pod + Service in ns bnk-bench; the client runs as a
# Job. Pass --via <VIP> to go through a BNK L4 listener that forwards to the iperf3 Service, or omit
# it for the direct baseline. JSON results land in tests/bench/results/<ts>-iperf3-<label>/.
#   tests/bench/iperf3.sh --label direct
#   tests/bench/iperf3.sh --label bnk --via 10.60.10.151 --gateway-class bnk-eks-lab-gatewayclass
# With --gateway-class the script creates the L4 listener itself: a Gateway with a TCP listener and
# F5's L4Route (gateway.k8s.f5.com/v1). BNK 2.4.3 refuses the Gateway API TCPRoute on TCP listeners
# ("Unsupported route kinds for protocol TCP: [TCPRoute]", dynamo18 lab 2026-12-28).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$HERE/../.."
LABEL=direct; VIA=""; GWC=""; GWPARAMS=""; NS=bnk-bench; SECS=30; STREAMS=4
while [[ $# -gt 0 ]]; do case "$1" in --label) LABEL=$2; shift 2;; --via) VIA=$2; shift 2;; --gateway-class) GWC=$2; shift 2;;
  --gateway-params) GWPARAMS=$2; shift 2;;
  --seconds) SECS=$2; shift 2;; --streams) STREAMS=$2; shift 2;; *) echo "unknown $1"; exit 2;; esac; done
IMG=$(yq -r .iperf3_image "$ROOT/releases/tools.yaml")
kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: iperf3-server}
spec:
  selector: {matchLabels: {app: iperf3-server}}
  template:
    metadata: {labels: {app: iperf3-server}}
    spec: {affinity: {nodeAffinity: {requiredDuringSchedulingIgnoredDuringExecution: {nodeSelectorTerms: [{matchExpressions: [{key: bnk-cloud-deploy/role, operator: NotIn, values: [tmm]}]}]}}}, containers: [{name: s, image: $IMG, args: [-s], ports: [{containerPort: 5201}]}]}
---
apiVersion: v1
kind: Service
metadata: {name: iperf3-server}
spec: {selector: {app: iperf3-server}, ports: [{port: 5201, targetPort: 5201}]}
YAML
kubectl -n "$NS" rollout status deploy/iperf3-server --timeout=180s >/dev/null
if [[ -n "$VIA" && -n "$GWC" ]]; then
  # --gateway-params "<group>/<kind>/<name>" when the class needs per-Gateway settings (EKS: GatewaySettings)
  params=""; [[ -n "$GWPARAMS" ]] && IFS=/ read -r g k n <<<"$GWPARAMS" && params="  infrastructure: {parametersRef: {group: $g, kind: $k, name: $n}}"
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: iperf3-l4, namespace: $NS}
spec:
  gatewayClassName: $GWC
$params
  addresses: [{type: IPAddress, value: "$VIA"}]
  listeners: [{name: iperf, port: 5201, protocol: TCP, allowedRoutes: {kinds: [{group: gateway.k8s.f5.com, kind: L4Route}]}}]
---
apiVersion: gateway.k8s.f5.com/v1
kind: L4Route
metadata: {name: iperf3, namespace: $NS}
spec:
  protocol: TCP
  parentRefs: [{name: iperf3-l4, sectionName: iperf}]
  rules: [{backendRefs: [{name: iperf3-server, port: 5201}]}]
YAML
  for _ in $(seq 30); do
    kubectl -n "$NS" get gateway iperf3-l4 -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' | grep -qx True && break; sleep 10
  done
fi
TARGET=${VIA:-iperf3-server.$NS.svc}
JOB="iperf3-$LABEL-$(date +%s)"
# The client never shares a node with the server (same-node traffic is a veth loopback, not a network
# baseline), and neither runs on the TMM node (keeps TMM's CPUs for TMM).
kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: $JOB}
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      affinity:
        podAntiAffinity:
          requiredDuringSchedulingIgnoredDuringExecution: [{labelSelector: {matchLabels: {app: iperf3-server}}, topologyKey: kubernetes.io/hostname}]
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms: [{matchExpressions: [{key: bnk-cloud-deploy/role, operator: NotIn, values: [tmm]}]}]
      containers: [{name: iperf3, image: "$IMG", args: [-c, "$TARGET", -t, "$SECS", -P, "$STREAMS", -J]}]
YAML
kubectl -n "$NS" wait --for=condition=complete "job/$JOB" --timeout=$((SECS+120))s >/dev/null
D="$HERE/results/$(date -u +%Y%m%dT%H%M%SZ)-iperf3-$LABEL"; mkdir -p "$D"
kubectl -n "$NS" logs "job/$JOB" > "$D/iperf3.json"
echo "client $(kubectl -n "$NS" get pods -l job-name="$JOB" -o jsonpath='{.items[0].spec.nodeName}') -> server $(kubectl -n "$NS" get pods -l app=iperf3-server -o jsonpath='{.items[0].spec.nodeName}') via ${VIA:-pod network}" | tee "$D/placement.txt"
python3 - "$D/iperf3.json" <<'PY'
import json,sys
r=json.load(open(sys.argv[1]))["end"]
print(f"sent {r['sum_sent']['bits_per_second']/1e9:.2f} Gbit/s, received {r['sum_received']['bits_per_second']/1e9:.2f} Gbit/s, retransmits {r['sum_sent'].get('retransmits','-')}")
PY
