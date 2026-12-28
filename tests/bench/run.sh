#!/usr/bin/env bash
# Run one AIPerf benchmark as a Job inside the cluster and collect its artifacts, then reconcile the
# client view against the servers. The client runs in-cluster so results measure the BNK path, not
# the operator's laptop link.
#
#   tests/bench/run.sh --target bnk-epp --url http://10.60.10.50 --model Qwen/Qwen3-0.6B \
#       --workload prefix --scrape dynamo:nvidia.com/dynamo-component-type=worker:8000 \
#       [--scrape ns:selector:port ...] [--metrics-url http://x:9400/metrics ...] [--gpu-telemetry URL|pynvml]
#
# --scrape ns:selector:port   every pod matching the selector is scraped at http://<podIP>:<port>/metrics,
#                             so routing share and prefix hits come out per pod
# Artifacts land in tests/bench/results/<timestamp>-<target>-<workload>[-c<N>]/
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$HERE/../.."
TARGET=""; URL=""; MODEL=""; WORKLOAD=smoke; NS=bnk-bench; SCRAPES=(); EXTRA_URLS=(); GPU=""
while [[ $# -gt 0 ]]; do case "$1" in
  --target) TARGET=$2; shift 2;; --url) URL=$2; shift 2;; --model) MODEL=$2; shift 2;;
  --workload) WORKLOAD=$2; shift 2;; --namespace) NS=$2; shift 2;;
  --scrape) SCRAPES+=("$2"); shift 2;; --metrics-url) EXTRA_URLS+=("$2"); shift 2;;
  --gpu-telemetry) GPU=$2; shift 2;; *) echo "unknown flag $1"; exit 2;; esac; done
[[ -n "$TARGET" && -n "$URL" && -n "$MODEL" ]] || { echo "need --target --url --model"; exit 2; }

AIPERF_VERSION=$(yq -r .aiperf "$ROOT/releases/tools.yaml"); IMAGE=$(yq -r .python_image "$ROOT/releases/tools.yaml")
SC="$HERE/scenarios.yaml"
mapfile -t COMMON < <(yq -r '.common_args[]' "$SC")
# The workload name reaches yq as data (strenv), never as expression text.
W="$WORKLOAD" yq -e '.workloads | has(strenv(W))' "$SC" >/dev/null 2>&1 || { echo "unknown workload '$WORKLOAD'"; exit 2; }
[[ "$TARGET" =~ ^[a-z0-9-]+$ ]] || { echo "bad --target '$TARGET'"; exit 2; }
mapfile -t WARGS < <(W="$WORKLOAD" yq -r '.workloads[strenv(W)].args[]' "$SC")
mapfile -t LEVELS < <(W="$WORKLOAD" yq -r '.workloads[strenv(W)].concurrency[]? // ""' "$SC")

urls=("${EXTRA_URLS[@]}")
for s in "${SCRAPES[@]}"; do
  IFS=: read -r sns sel port <<<"$s"
  while read -r ip; do [[ -n "$ip" ]] && urls+=("http://$ip:$port/metrics"); done \
    < <(kubectl -n "$sns" get pods -l "$sel" --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.status.podIP}{"\n"}{end}')
done
echo "server metrics from: ${urls[*]:-<none>}"

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
run_one() { # $1 = suffix, rest = aiperf args
  local suffix=$1; shift
  local id; id="$(date -u +%Y%m%dT%H%M%SZ)-$TARGET-$WORKLOAD$suffix"
  local job; job="aiperf-$(echo "$id" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9-' '-' | cut -c1-55 | sed 's/-*$//')"
  # Own seed per (target, workload, concurrency): reruns repeat their prompts, but no run can hit
  # prefixes another run left in the cache. One shared seed made prefix-hit rates rise with run
  # order instead of routing (EKS matrix, 2026-12-28).
  local seed; seed=$(( $(cksum <<<"$TARGET/$WORKLOAD$suffix" | cut -d' ' -f1) % 1000000 ))
  local cmd=(aiperf profile --model "$MODEL" --url "$URL" "${COMMON[@]}" "$@" --random-seed "$seed" --artifact-dir /out)
  [[ ${#urls[@]} -gt 0 ]] && cmd+=(--server-metrics "${urls[@]}")
  [[ -n "$GPU" ]] && cmd+=(--gpu-telemetry "$GPU")
  local q; q=$(printf '%q ' "${cmd[@]}")
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: $job, labels: {app: aiperf, target: $TARGET}}
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 3600
  template:
    metadata: {labels: {app: aiperf, job: $job}}
    spec:
      restartPolicy: Never
      containers:
      - name: aiperf
        image: $IMAGE
        resources: {requests: {cpu: "2", memory: 4Gi}}
        command: [bash, -c]
        args:
        - |
          pip install -q "aiperf==$AIPERF_VERSION" && $q; rc=\$?; echo AIPERF_RC=\$rc
          touch /out/.done; sleep 600
YAML
  echo "job $job: waiting for the benchmark"
  local pod=""
  for _ in $(seq 1 360); do
    pod=$(kubectl -n "$NS" get pods -l job="$job" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    [[ -n "$pod" ]] && kubectl -n "$NS" exec "$pod" -- test -f /out/.done 2>/dev/null && break
    sleep 10
  done
  local dest="$HERE/results/$id"; mkdir -p "$dest"
  kubectl -n "$NS" cp "$pod:/out" "$dest" >/dev/null
  # AIPerf also scrapes <--url>/metrics on its own; reconcile.py counts only the endpoints asked for
  printf '%s\n' "${urls[@]}" > "$dest/scrape_urls.txt"
  kubectl -n "$NS" logs "$pod" > "$dest/job.log" 2>&1 || true
  kubectl -n "$NS" delete job "$job" --wait=false >/dev/null
  grep -q 'AIPERF_RC=0' "$dest/job.log" || { echo "aiperf failed, see $dest/job.log"; return 1; }
  python3 "$HERE/reconcile.py" "$dest" --label "$id" | tee "$dest/report.md"
}

rc=0
if [[ -n "${LEVELS[0]:-}" ]]; then
  for c in "${LEVELS[@]}"; do run_one "-c$c" "${WARGS[@]}" --concurrency "$c" || rc=1; done
else
  run_one "" "${WARGS[@]}" || rc=1
fi
exit $rc
