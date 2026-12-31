#!/usr/bin/env bash
# Inference stage: NVIDIA Dynamo on the cluster's GPU nodes, behind BNK with F5's endpoint picker.
# Needs a BNK-ready cluster (installer/install.sh) with GPU nodes joined (gpu_nodes.enabled, or the e2e GPU window).
#   apps/dynamo/install.sh --cluster clusters/bnk-eks-lab.yaml [--plan]
#   apps/dynamo/install.sh --cluster clusters/bnk-eks-lab.yaml --uninstall
# Versions come from releases/dynamo/<cluster .dynamo>.yaml and releases/tools.yaml, nothing here.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
trap 'printf "  ✗ failed: %s:%s: %s\n" "${BASH_SOURCE[0]#"$ROOT"/}" "$LINENO" "$BASH_COMMAND" >&2' ERR
DRY_RUN=0; UNINSTALL=0; export DRY_RUN   # read by plan() in common.sh
# shellcheck disable=SC2034  # CLUSTER_FILE is read by cl() in common.sh
while [[ $# -gt 0 ]]; do case "$1" in --cluster) CLUSTER_FILE=$2; shift 2;; --plan) DRY_RUN=1; shift;;
  --uninstall) UNINSTALL=1; shift;; *) echo "unknown $1"; exit 2;; esac; done
[[ "$DRY_RUN$UNINSTALL" == 11 ]] && { echo "--plan and --uninstall together: a plan never deletes"; exit 2; }
# shellcheck source=../../installer/lib/common.sh
source "$ROOT/installer/lib/common.sh"
REL="$ROOT/releases/dynamo/$(cl .dynamo).yaml"; [[ -f "$REL" ]] || die "no release file $REL"
dy() { yq -r "$1" "$REL"; }
export CLUSTER NS=dynamo DYNAMO_VERSION MODEL MAX_MODEL_LEN GPU_MEM_UTIL OTEL_ENABLED OTEL_GRPC_ENDPOINT BLOCK_SIZE REPLAY_PORT WORKERS IMG_FRONTEND IMG_SIDECAR IMG_VLLM VIP_EPP VIP_FRONTEND VIP_RR REPLAY_PORT_MINUS REPLAY_PORT_PLUS
CLUSTER="$(cl .name)"; DYNAMO_VERSION="$(dy .version)"; MODEL="$(cl .inference.model)"
MAX_MODEL_LEN="$(cl '.inference.max_model_len // 4096')"; GPU_MEM_UTIL="$(cl '.inference.gpu_memory_utilization // 0.85')"
# apps/observability runs first when .observability.mode is not off: its collector takes the traces
OBS_MODE="$(cl '.observability.mode // "off"')"; OTEL_ENABLED=false; OTEL_GRPC_ENDPOINT=""
if [[ "$OBS_MODE" != off ]]; then OTEL_ENABLED=true; OTEL_GRPC_ENDPOINT="http://otel-collector.monitoring.svc:4317"; fi
BLOCK_SIZE="$(dy .f5epp.block_size)"; REPLAY_PORT="$(dy .f5epp.zmq_replay_port)"; REPLAY_PORT_MINUS=$((REPLAY_PORT-1)); REPLAY_PORT_PLUS=$((REPLAY_PORT+1)); WORKERS="$(cl '.aws.gpu_nodes.count')"
IMG_FRONTEND="$(dy .images.frontend)"; IMG_SIDECAR="$(dy .images.sidecar)"; IMG_VLLM="$(dy .images.vllm)"
REGION="$(cl .aws.region)"
assert_cluster "$CLUSTER" "$REGION"
FACTS="$(aws ssm get-parameter --region "$REGION" --name "/bnk-cloud-deploy/$CLUSTER/facts" --query Parameter.Value --output text)"
EXT="$(jq -r .subnets.ext.cidr <<<"$FACTS")"; P="${EXT%.*/*}"
VIP_EPP="$P.$(cl .inference.vips.epp)"; VIP_FRONTEND="$P.$(cl .inference.vips.frontend)"; VIP_RR="$P.$(cl '.inference.vips.rr // 112')"
M="$ROOT/apps/dynamo/manifests"

if [[ "$UNINSTALL" == 1 ]]; then
  # reverse order; the operator must still run while its DGD is deleted (finalizers)
  render "$M/netpol.yaml" | kubectl delete --ignore-not-found -f - >/dev/null || true
  kubectl -n "$NS" delete networkpolicy worker-kv-events --ignore-not-found >/dev/null || true   # pre-allowlist name
  render "$M/bench-targets.yaml" | kubectl delete --ignore-not-found -f - >/dev/null || true
  render "$M/inference.yaml" | kubectl delete --ignore-not-found -f - >/dev/null || true
  render "$M/dgd.yaml" | kubectl delete --ignore-not-found --wait=true --timeout=300s -f - >/dev/null || true
  helm -n dynamo-system uninstall dynamo-platform --wait >/dev/null 2>&1 || true
  kubectl delete -f "https://raw.githubusercontent.com/NVIDIA/k8s-device-plugin/$(yq -r .nvidia_device_plugin "$ROOT/releases/tools.yaml")/deployments/static/nvidia-device-plugin.yml" --ignore-not-found >/dev/null
  ok "Dynamo, picker, gateways and device plugin removed (GPU nodes: set gpu_nodes.enabled false and apply)"; exit 0
fi

echo "Dynamo $DYNAMO_VERSION on $CLUSTER: $WORKERS worker(s), $MODEL$(plan && echo '  (plan)')"
# Gate on the cluster, not the file: the e2e GPU window (terraform gpu_override=on) adds GPU nodes
# while git still says gpu_nodes.enabled false.
GPU_NODES="$(kubectl get nodes -l bnk-cloud-deploy/role=gpu -o name | wc -l)"
if [[ "$GPU_NODES" -eq 0 ]]; then
  if plan; then info "  (no GPU nodes yet: planning anyway, to check everything before paying for GPUs)"
  else die "no GPU nodes in $CLUSTER (label bnk-cloud-deploy/role=gpu): set gpu_nodes.enabled, or use the ci/e2e.sh GPU window"; fi
fi
# Same test the installer passed (bnk_ready). Wait for it: e2e run 21 read the old one-shot
# CNEInstance Available check 3 s after the GPU nodes joined and stopped there.
if plan; then bnk_ready "$CLUSTER" || info "  (BNK not ready now: $BNK_READY_SEEN)"
else wait_bnk_ready "$CLUSTER" 600 || die "BNK not ready after 10 min (run installer/install.sh first?): $BNK_READY_SEEN"
  ok "BNK ready: $BNK_READY_SEEN"; fi

# 1. GPUs as a schedulable resource (AL2023 NVIDIA AMI ships driver + toolkit, not the device plugin)
DP="$(yq -r .nvidia_device_plugin "$ROOT/releases/tools.yaml")"
curl -fsSL "https://raw.githubusercontent.com/NVIDIA/k8s-device-plugin/$DP/deployments/static/nvidia-device-plugin.yml" | kapply
if ! plan; then
  for _ in $(seq 60); do
    n="$(kubectl get nodes -l bnk-cloud-deploy/role=gpu -o json | jq '[.items[] | select((.status.allocatable["nvidia.com/gpu"] // "0") | tonumber > 0)] | length')"
    [[ "$n" -ge "$WORKERS" ]] && break; sleep 10; done
  [[ "$n" -ge "$WORKERS" ]] || die "only $n of $WORKERS GPU nodes advertise nvidia.com/gpu"
fi
if plan; then ok "plan: NVIDIA device plugin $DP"; else ok "NVIDIA device plugin $DP: $n GPU node(s) schedulable"; fi

# 2. Dynamo platform (operator, cluster-wide; NATS/etcd stay off in 1.8, events over ZMQ)
if plan; then ok "plan: would install dynamo-platform $(dy .platform_chart_version)"
else
  # With the Prometheus CRDs present (apps/observability ran first) the chart creates its PodMonitors
  # itself (.Capabilities check in its operator/templates/prometheus.yaml); the endpoint feeds the planner.
  PROM=(); if [[ "$OBS_MODE" == bundled ]]; then PROM=(--set "dynamo-operator.dynamo.metrics.prometheusEndpoint=http://kps-prometheus.monitoring.svc:9090"); fi
  helm upgrade --install dynamo-platform "$(dy .platform_chart)" -n dynamo-system --create-namespace "${PROM[@]}" --wait --timeout 10m >/dev/null
  wait_crd dynamographdeployments.nvidia.com; ok "dynamo-platform $(dy .platform_chart_version)"
fi

# 3. the model graph, then the BNK side (picker, pool, two VIPs)
kubectl create namespace "$NS" --dry-run=client -o yaml | kapply
render "$M/dgd.yaml" | kapply_retry
ok "DGD vllm-agg: $WORKERS worker(s), block size $BLOCK_SIZE, KV events :20080 replay :$REPLAY_PORT"
render "$M/inference.yaml" | kapply_retry
ok "InferencePool + F5EPP, VIPs $VIP_EPP (picker) and $VIP_FRONTEND (Dynamo frontend)"
render "$M/bench-targets.yaml" | kapply_retry
render "$M/netpol.yaml" | kapply_retry
# Then retire the pre-allowlist policy (renamed worker-kv-events -> worker-ingress). Policies are additive,
# so the overlap is safe; deleting first would leave the KV ports open for a moment, and a plan never deletes.
if plan; then info "  (would delete networkpolicy worker-kv-events if present)"
else kubectl -n "$NS" delete networkpolicy worker-kv-events --ignore-not-found >/dev/null; fi
ok "NetworkPolicy worker-ingress: :8000 for all, every other port only from the picker and the Dynamo frontend"
ok "benchmark targets: Service vllm-worker-direct (no BNK), VIP $VIP_RR (BNK round robin)"
plan && { echo "done"; exit 0; }

# 4. ready: every worker serving, both gateways programmed, one real completion through each VIP
for _ in $(seq 90); do
  r="$(kubectl -n "$NS" get pods -l nvidia.com/dynamo-component-type=worker -o json | jq '[.items[] | select(.status.phase == "Running" and ((.status.containerStatuses // []) | length > 0 and all(.ready)))] | length')"  # all() of [] is true: a Pending pod would count
  [[ "$r" -ge "$WORKERS" ]] && break; sleep 20; done
[[ "$r" -ge "$WORKERS" ]] || die "$r of $WORKERS workers ready after 30 min"
ok "$r worker(s) ready"
for g in inference-epp inference-frontend; do wait_cond Programmed 300 -n "$NS" gateway "$g" || die "Gateway $g not programmed"; done
for v in "$VIP_EPP" "$VIP_FRONTEND"; do
  out="$(kubectl -n "$NS" run "probe-$RANDOM" --rm -i --restart=Never --image=curlimages/curl:8.11.1 --command -- \
    curl -s -m 60 -w '\n' "http://$v/v1/chat/completions" -H 'content-type: application/json' \
    -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"Say OK\"}],\"max_tokens\":8}" 2>/dev/null || true)"
  # kubectl run --rm appends 'pod "..." deleted': curl ends its JSON with a newline (-w) and only that line is parsed
  grep '^{' <<<"$out" | jq -e '.choices[0].message' >/dev/null 2>&1 || die "no completion through $v: ${out:0:200}"
  ok "completion through $v"
done
# 5. the fence: an unlabelled pod reaches :8000 and nothing else
W_IP="$(kubectl -n "$NS" get pods -l nvidia.com/dynamo-component-type=worker -o jsonpath='{.items[0].status.podIP}')"
AGNHOST="$(yq -r .agnhost_image "$ROOT/releases/tools.yaml")"
# agnhost connect: rc 0 once TCP connects, "TIMEOUT" when the policy drops the SYN. (curl telnet:// was
# tried and is useless here: a connected session also ends in its -m timeout, rc 28 either way.)
reach() { kubectl -n "$NS" run "fence-$RANDOM" --rm -i --restart=Never --image="$AGNHOST" --command -- \
  sh -c "/agnhost connect $W_IP:$1 --timeout=5s 2>&1; echo rc=\$?" 2>/dev/null | grep -E 'rc=|TIMEOUT|REFUSED' | tr '\n' ' '; }
r8000="$(reach 8000)"; r20080="$(reach 20080)"; r30001="$(reach 30001)"
[[ "$r8000" == *"rc=0"* ]] || die "fence: :8000 not reachable from an unlabelled pod ($r8000)"
[[ "$r20080" == *TIMEOUT* ]] || die "fence: KV-event :20080 not dropped for an unlabelled pod ($r20080)"
# :30001 dropped for pods while the workers above turned Ready: kubelet's probes still pass the allowlist
[[ "$r30001" == *TIMEOUT* ]] || die "fence: health :30001 not dropped for an unlabelled pod ($r30001): allowlist not enforced"
ok "fence: unlabelled pod reaches :8000, is dropped on :20080 and :30001 (kubelet probes still pass)"
echo "done"
