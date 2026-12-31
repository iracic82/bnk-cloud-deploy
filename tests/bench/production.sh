#!/usr/bin/env bash
# The production benchmark: numbers you can quote, with their uncertainty. Settings in
# tests/bench/scenarios.yaml (.production); the flags below override the common ones.
#
#   tests/bench/production.sh --cluster clusters/bnk-eks-lab.yaml [--reps 5] [--targets "bnk-epp bnk-rr"]
#       [--workloads "mixed prefix"] [--rates "0.5 1 2"] [--duration 120] [--no-capacity] [--plan]
#   tests/bench/production.sh --cluster clusters/bnk-eks-lab.yaml --preflight
#       start the AIPerf runner pod and leave it up, before the GPUs come on: a runner that cannot
#       be scheduled fails here, cheaply, with the scheduler's evidence, and it holds its requests
#       while Dynamo is placed. The benchmark run reuses it.
#
# Method
#   matrix    every (workload, path) cell runs --reps times. Reps are interleaved and the path order
#             is shuffled per rep with a fixed seed, so slow drift (thermal, cache, a noisy neighbour)
#             lands on every path alike. Each cell has its own prompt seed (path, workload, rep): no
#             cell can hit prefixes another cell left in the KV cache.
#   capacity  open loop: Poisson arrivals at each offered rate on each capacity path, goodput against
#             the SLO, then the SLO capacity (aggregate.py).
#   per cell  warm-up, then a fixed-duration steady state, then a grace period for in-flight
#             requests; client view (AIPerf) reconciled against the servers (vLLM metrics per worker
#             pod) by reconcile.py; the client metrics also stream over OTLP to the cluster's
#             collector (apps/observability), labelled bench.target/workload/rep/run, when it exists.
# One AIPerf pod runs every cell (one pip install); each cell runs detached inside it and is polled,
# so a dropped kubectl connection never kills a measurement.
# Artifacts: tests/bench/results/<run>/cells/<cell>/ plus summary.md and summary.json. Exit 1 if any
# cell failed (all cells still run).
set -Eeuo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$HERE/../.."
trap 'printf "  ✗ failed: %s:%s: %s\n" "${BASH_SOURCE[0]##*/}" "$LINENO" "$BASH_COMMAND" >&2' ERR   # never end silently
REPS=""; TARGETS=""; WORKLOADS=""; RATES=""; DURATION=""; CAPACITY=1; PLAN=0; PREFLIGHT=0; NS=bnk-bench
while [[ $# -gt 0 ]]; do case "$1" in
  --cluster) F=$2; shift 2;; --reps) REPS=$2; shift 2;; --targets) TARGETS=$2; shift 2;;
  --workloads) WORKLOADS=$2; shift 2;; --rates) RATES=$2; shift 2;; --duration) DURATION=$2; shift 2;;
  --no-capacity) CAPACITY=0; shift;; --plan) PLAN=1; shift;; --preflight) PREFLIGHT=1; shift;; *) echo "unknown $1"; exit 2;; esac; done
[[ -f "${F:-}" ]] || { echo "need --cluster <file>"; exit 2; }
SC="$HERE/scenarios.yaml"; p() { yq -r ".production.$1" "$SC"; }
REPS="${REPS:-$(p reps)}"; TARGETS="${TARGETS:-$(p 'targets | join(" ")')}"; WORKLOADS="${WORKLOADS:-$(p 'workloads | keys | join(" ")')}"
RATES="${RATES:-$(p 'capacity.rates | join(" ")')}"; CAP_TARGETS="$(p 'capacity.targets | join(" ")')"; CAP_REPS="$(p capacity.reps)"
SEED="$(p order_seed)"; COOL="$(p cooldown_s)"; WARM="$(p warmup_s)"; GRACE="$(p grace_s)"; ATTAIN="$(p slo_attainment)"
GOODPUT="$(yq -r '.production.slo | to_entries | map(.key + ":" + (.value|tostring)) | join(" ")' "$SC")"
mapfile -t COMMON < <(p 'common[]')
[[ "$REPS" =~ ^[1-9][0-9]*$ ]] || { echo "--reps: a positive whole number"; exit 2; }
for w in $WORKLOADS; do W="$w" yq -e '.production.workloads | has(strenv(W))' "$SC" >/dev/null || { echo "unknown workload '$w'"; exit 2; }; done
for t in $TARGETS $CAP_TARGETS; do [[ "$t" =~ ^(direct|bnk-rr|bnk-epp|dynamo-frontend)$ ]] || { echo "unknown target '$t'"; exit 2; }; done
for r in $RATES; do [[ "$r" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "bad rate '$r'"; exit 2; }; done

MODEL="$(yq -r .inference.model "$F")"; RUN="$(date -u +%Y%m%dT%H%M%SZ)-production"
OUT="$HERE/results/$RUN"; mkdir -p "$OUT/cells"
AIPERF_VERSION="$(yq -r .aiperf "$ROOT/releases/tools.yaml" | sed 's/ *#.*//')"; IMAGE="$(yq -r .python_image "$ROOT/releases/tools.yaml" | sed 's/ *#.*//')"

# The cell list, in run order: rep-major, paths shuffled per rep (fixed seed), then the capacity sweep.
python3 - "$SEED" "$REPS" "$WORKLOADS" "$TARGETS" "$CAPACITY" "$CAP_TARGETS" "$RATES" "$CAP_REPS" > "$OUT/plan.tsv" <<'PY'
import random, sys
seed, reps, wls, tgts, cap, ctg, rates, creps = sys.argv[1:]
rng = random.Random(int(seed))
for rep in range(1, int(reps) + 1):
    for w in wls.split():
        ts = tgts.split(); rng.shuffle(ts)
        for t in ts: print(f"matrix\t{w}\t{t}\t{rep}\t-")
if cap == "1":
    for rep in range(1, int(creps) + 1):
        for r in rates.split():
            ts = ctg.split(); rng.shuffle(ts)
            for t in ts: print(f"capacity\tcapacity\t{t}\t{rep}\t{r}")
PY
N="$(wc -l < "$OUT/plan.tsv")"
secs=0
while IFS=$'\t' read -r kind w _ _ _; do
  d="$( [[ "$kind" == capacity ]] && p capacity.duration_s || W="$w" yq -r '.production.workloads[strenv(W)].duration_s' "$SC")"
  secs=$(( secs + ${DURATION:-$d} + WARM + COOL + 30 ))
done < "$OUT/plan.tsv"
echo "production benchmark $RUN: $N cells (reps $REPS; workloads $WORKLOADS; paths $TARGETS; capacity $([[ $CAPACITY == 1 ]] && echo "$CAP_TARGETS at $RATES req/s" || echo off)), about $(( secs / 60 )) min"
echo "SLO: $GOODPUT ms, capacity at >= $ATTAIN good"
if [[ "$PLAN" == 1 ]]; then column -t "$OUT/plan.tsv"; rm -rf "$OUT"; exit 0; fi

# The runner asks for what the matrix runner (run.sh) has run every cell with. It is pinned to the
# system nodes, which BNK and observability share: run 52789644703 spent its whole 300 s wait on
# a 4-CPU runner that never became Ready, and printed nothing about why.
POD=aiperf-runner
runner_evidence() {
  kubectl -n "$NS" get pod "$POD" -o wide 2>&1 || true
  kubectl -n "$NS" describe pod "$POD" 2>&1 | sed -n '/^Conditions:/,$p' || true
  kubectl describe nodes -l bnk-cloud-deploy/role=system 2>&1 | grep -E '^Name:|^  (cpu|memory) ' || true
}
runner_ok() { kubectl -n "$NS" exec "$POD" -- test -f /tmp/ready 2>/dev/null; }
# Free CPU (allocatable minus requests, millicores) on the system nodes, one "node free" line each.
# Production run 52949695873: both system nodes at 96-98 % requested, and the runner Pending on
# "Insufficient cpu". Checking first turns a 300 s wait into a clear answer.
# The runner's CPU request: a reservation for scheduling, not a cap (no CPU limit), so the client
# still uses idle CPU on the node. 2000m fitted no system node in runs 52949695873 and 52957471595:
# with 3 nodes the workloads spread and left 1474m-1918m free on each. AIPerf at <= 3 req/s is light.
RUNNER_CPU_M="${RUNNER_CPU_M:-1000}"
system_cpu_free() {
  local d rc=0; d="$(mktemp -d)"
  # files, not --argjson: a cluster's pod list is larger than the kernel's argument limit (run 52957471595)
  kubectl get nodes -l bnk-cloud-deploy/role=system -o json > "$d/nodes" \
    && kubectl get pods -A --field-selector=status.phase!=Succeeded,status.phase!=Failed -o json > "$d/pods" \
    && jq -r --slurpfile pods "$d/pods" '
      def m: if . == null then 0 elif endswith("m") then (.[:-1] | tonumber) else (tonumber * 1000) end;
      .items[] | .metadata.name as $n | (.status.allocatable.cpu | m) as $a
      | ([$pods[0].items[] | select(.spec.nodeName == $n) | .spec.containers[].resources.requests.cpu | m] | add // 0) as $r
      | "\($n) \($a - $r)"' "$d/nodes" || rc=1
  rm -rf "$d"; return $rc
}
runner_fits() {
  local free; free="$(system_cpu_free)" || return 0   # cannot tell: let the scheduler decide
  if awk -v need="$RUNNER_CPU_M" '$2 >= need {ok=1} END {exit !ok}' <<<"$free"; then return 0; fi
  echo "AIPerf runner needs ${RUNNER_CPU_M}m CPU on a system node; free CPU per system node:" >&2
  sed 's/^/  /; s/$/m/' <<<"$free" >&2
  echo "Raise aws.system_nodes.count (or instance_type) in the cluster file and apply." >&2
  return 1
}
runner_up() {
  kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  if [[ "$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.metadata.annotations.aiperf-version}' 2>/dev/null)" == "$AIPERF_VERSION" ]] && runner_ok; then
    echo "AIPerf $AIPERF_VERSION runner $POD already up (preflight)"; return 0
  fi
  kubectl -n "$NS" delete pod "$POD" --ignore-not-found --wait=true >/dev/null
  runner_fits || return 1
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $POD, labels: {app: aiperf}, annotations: {aiperf-version: "$AIPERF_VERSION"}}
spec:
  restartPolicy: Never
  nodeSelector: {bnk-cloud-deploy/role: system}
  containers:
  - name: aiperf
    image: $IMAGE
    resources: {requests: {cpu: "${RUNNER_CPU_M}m", memory: 4Gi}, limits: {memory: 12Gi}}
    command: [bash, -c, 'pip install -q "aiperf[otel]==$AIPERF_VERSION" && touch /tmp/ready && sleep infinity']
YAML
  if ! kubectl -n "$NS" wait --for=condition=Ready "pod/$POD" --timeout=300s >/dev/null; then
    echo "AIPerf runner $POD not Ready after 300 s:"; runner_evidence; return 1
  fi
  for _ in $(seq 60); do runner_ok && break; sleep 5; done
  runner_ok || { echo "aiperf $AIPERF_VERSION did not install in $POD:"; kubectl -n "$NS" logs "$POD" --tail=20 2>&1 || true; runner_evidence; return 1; }
  echo "AIPerf $AIPERF_VERSION runner $POD up"
}
if [[ "$PREFLIGHT" == 1 ]]; then rm -rf "$OUT"; runner_up; exit $?; fi

# shellcheck source=lib.sh
source "$HERE/lib.sh"
declare -A URL; bench_urls "$F"
OTEL=(); if kubectl -n monitoring get svc otel-collector >/dev/null 2>&1; then OTEL=(--otel-url http://otel-collector.monitoring.svc:4318); fi
echo "client metrics over OTLP: ${OTEL[1]:-off (no collector in namespace monitoring)}"

runner_up || exit 1
worker_placement > "$OUT/placement.json" 2>/dev/null || echo "[]" > "$OUT/placement.json"
jq -r '"worker \(.[] | "\(.pod) on \(.node) (\(.instance_type)\(if .gpu then ", \(.gpu)" else "" end))")"' "$OUT/placement.json" || true
cleanup() { kubectl -n "$NS" delete pod "$POD" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT

i=0; FAILED=()
while IFS=$'\t' read -r kind w t rep rate; do
  i=$((i + 1))
  # no "$([[ ]] && echo)" here: for a matrix cell it returns 1, and set -e ends the run silently (e2e run 52983975293)
  id="$(printf '%03d' "$i")-$w-$t-r$rep"; [[ "$kind" == capacity ]] && id+="-q$rate"
  if [[ "$kind" == capacity ]]; then
    dur="${DURATION:-$(p capacity.duration_s)}"; mapfile -t A < <(p 'capacity.args[]'); A+=(--request-rate "$rate")
  else
    dur="${DURATION:-$(W="$w" yq -r '.production.workloads[strenv(W)].duration_s' "$SC")}"; mapfile -t A < <(W="$w" yq -r '.production.workloads[strenv(W)].args[]' "$SC")
  fi
  seed=$(( $(cksum <<<"$t/$w/$rep/$rate" | cut -d' ' -f1) % 1000000 ))
  mapfile -t SM < <(worker_metric_urls)
  cmd=(aiperf profile --model "$MODEL" --url "${URL[$t]}" "${COMMON[@]}" "${A[@]}"
       --warmup-duration "$WARM" --benchmark-duration "$dur" --benchmark-grace-period "$GRACE"
       --goodput "$GOODPUT" --random-seed "$seed" --artifact-dir "/out/$id" "${OTEL[@]}")
  if ((${#OTEL[@]})); then cmd+=(--otel-resource-attributes "bench.target=$t" "bench.workload=$w" "bench.rep=$rep" "bench.run=$RUN"); fi
  if ((${#SM[@]})); then cmd+=(--server-metrics "${SM[@]}"); fi
  q="$(printf '%q ' "${cmd[@]}")"
  echo "=== [$i/$N] $id  $(date -u +%H:%M:%SZ)"
  kubectl -n "$NS" exec "$POD" -- bash -c "mkdir -p /out/$id && (nohup $q > /out/$id/aiperf.log 2>&1; echo \$? > /out/$id/rc) >/dev/null 2>&1 &"
  # poll: a failed read is not a verdict (EKS can answer one 401); 10 failed reads in a row are
  limit=$(( dur + WARM + GRACE + 600 )); waited=0; miss=0; rc=""
  while (( waited < limit )); do
    sleep 15; waited=$((waited + 15))
    if out="$(kubectl -n "$NS" exec "$POD" -- cat "/out/$id/rc" 2>/dev/null)"; then rc="$out"; break; fi
    if ! kubectl -n "$NS" get pod "$POD" >/dev/null 2>&1; then miss=$((miss + 1)); (( miss >= 10 )) && break; else miss=0; fi
  done
  d="$OUT/cells/$id"; mkdir -p "$d"
  kubectl -n "$NS" cp "$POD:/out/$id" "$d" >/dev/null 2>&1 || true
  printf '%s\n' "${SM[@]}" > "$d/scrape_urls.txt"
  jq -n --arg k "$kind" --arg w "$w" --arg t "$t" --argjson rep "$rep" --arg rate "$rate" --arg url "${URL[$t]}" --argjson seed "$seed" \
    '{kind: $k, workload: $w, target: $t, rep: $rep, url: $url, seed: $seed} + (if $rate == "-" then {} else {rate: ($rate|tonumber)} end)' > "$d/cell.json"
  if [[ "$rc" != 0 ]]; then
    echo "  aiperf rc=${rc:-timeout}: $d/aiperf.log"; FAILED+=("$id"); tail -5 "$d/aiperf.log" 2>/dev/null || true
  elif ! python3 "$HERE/reconcile.py" "$d" --label "$id" > "$d/report.md"; then
    echo "  reconcile FAILED: $d/report.md"; FAILED+=("$id")
  else
    jq -r '"  ok  req/s \(.request_throughput_rps // 0 | . * 100 | round / 100)  TTFT p99 \(.ttft_p99_ms // 0 | round) ms  ITL p99 \(.itl_p99_ms // 0 | round) ms  prefix hits \(.prefix_cache_hit_rate // 0 | . * 1000 | round / 10)%"' "$d/verdict.json"
  fi
  sleep "$COOL"
done < "$OUT/plan.tsv"

python3 "$HERE/aggregate.py" "$OUT" --attainment "$ATTAIN" | tee "$OUT/summary.console" || FAILED+=("aggregate")
if ((${#FAILED[@]})); then echo "production benchmark FAILED: ${FAILED[*]}"; exit 1; fi
echo "production benchmark done: $OUT/summary.md"
