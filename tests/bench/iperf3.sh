#!/usr/bin/env bash
# L4 throughput through TMM vs pod-to-pod. Server pod + Service in ns bnk-bench; the client runs as a
# Job. Pass --via <VIP> to go through a BNK L4 listener that forwards to the iperf3 Service, or omit
# it for the direct baseline. JSON results land in tests/bench/results/<ts>-iperf3-<label>/.
#   tests/bench/iperf3.sh --label direct
#   tests/bench/iperf3.sh --label bnk --via 10.60.10.51
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$HERE/../.."
LABEL=direct; VIA=""; NS=bnk-bench; SECS=30; STREAMS=4
while [[ $# -gt 0 ]]; do case "$1" in --label) LABEL=$2; shift 2;; --via) VIA=$2; shift 2;;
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
    spec: {containers: [{name: s, image: $IMG, args: [-s], ports: [{containerPort: 5201}]}]}
---
apiVersion: v1
kind: Service
metadata: {name: iperf3-server}
spec: {selector: {app: iperf3-server}, ports: [{port: 5201, targetPort: 5201}]}
YAML
kubectl -n "$NS" rollout status deploy/iperf3-server --timeout=180s >/dev/null
TARGET=${VIA:-iperf3-server.$NS.svc}
JOB="iperf3-$LABEL-$(date +%s)"
kubectl -n "$NS" create job "$JOB" --image="$IMG" -- iperf3 -c "$TARGET" -t "$SECS" -P "$STREAMS" -J >/dev/null
kubectl -n "$NS" wait --for=condition=complete "job/$JOB" --timeout=$((SECS+120))s >/dev/null
D="$HERE/results/$(date -u +%Y%m%dT%H%M%SZ)-iperf3-$LABEL"; mkdir -p "$D"
kubectl -n "$NS" logs "job/$JOB" > "$D/iperf3.json"
python3 - "$D/iperf3.json" <<'PY'
import json,sys
r=json.load(open(sys.argv[1]))["end"]
print(f"sent {r['sum_sent']['bits_per_second']/1e9:.2f} Gbit/s, received {r['sum_received']['bits_per_second']/1e9:.2f} Gbit/s, retransmits {r['sum_sent'].get('retransmits','-')}")
PY
