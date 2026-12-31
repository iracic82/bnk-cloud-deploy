#!/usr/bin/env bash
# production.sh end to end without a cluster: fake kubectl, aws and sleep; every cell's `kubectl cp`
# hands back a real AIPerf 0.15 artifact set (fixtures/aiperf-cell, from the Puget Dynamo lab), so the
# cell loop, reconcile.py and aggregate.py all run on real data. e2e run 52983975293 reached this loop
# on a live cluster for the first time and exited silently before cell 1; this would have caught it.
set -Eeuo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
fail=0; ok() { echo "  ok   $1"; }; bad() { echo "  FAIL $1"; fail=1; }

B="$W/bin"; mkdir -p "$B"
export FIX="$HERE/fixtures/aiperf-cell" LOG="$W/kubectl.log" AIPERF_V
AIPERF_V="$(yq -r .aiperf "$ROOT/releases/tools.yaml" | sed 's/ *#.*//')"
cat > "$B/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$LOG"
a="$*"
case "$a" in
  *"create namespace"*) echo "apiVersion: v1"; echo "kind: Namespace";;
  *"apply -f -"*) cat >/dev/null;;
  *"get svc otel-collector"*) exit 0;;
  *"get pod aiperf-runner -o jsonpath"*) echo -n "$AIPERF_V";;
  *"get pods -l nvidia.com/dynamo-component-type=worker"*"-o json"*) echo '{"items":[{"metadata":{"name":"w-a"},"spec":{"nodeName":"n1"}},{"metadata":{"name":"w-b"},"spec":{"nodeName":"n2"}}]}';;
  *"get nodes -o json"*) echo '{"items":[{"metadata":{"name":"n1","labels":{"node.kubernetes.io/instance-type":"g6.2xlarge"}}},{"metadata":{"name":"n2","labels":{"node.kubernetes.io/instance-type":"g5.2xlarge"}}}]}';;
  *"get pods -l nvidia.com/dynamo-component-type=worker"*) printf 'http://10.244.0.61:8000/metrics\n';;
  *"exec aiperf-runner -- cat /out/"*) echo 0;;
  *"exec aiperf-runner"*) ;;
  *" cp aiperf-runner:"*) d="${@: -1}"; mkdir -p "$d"; cp "$FIX"/*.json "$d"/;;
esac
exit 0
EOF
printf '#!/usr/bin/env bash\necho "{\\"subnets\\":{\\"ext\\":{\\"cidr\\":\\"10.60.10.0/24\\"}}}"\n' > "$B/aws"
printf '#!/usr/bin/env bash\nexit 0\n' > "$B/sleep"
chmod +x "$B"/*
cat > "$W/cluster.yaml" <<'EOF'
name: bnk-eks-test
aws: {region: us-east-1}
inference: {model: Qwen/Qwen3-8B, vips: {epp: 110, frontend: 111, rr: 112}}
EOF

echo "production benchmark (replayed cells)"
out="$(PATH="$B:$PATH" bash "$HERE/production.sh" --cluster "$W/cluster.yaml" --reps 2 2>&1)" && rc=0 || rc=$?
run="$(sed -n 's/^production benchmark \([^:]*\): .*/\1/p' <<<"$out" | head -1)"; R="$HERE/results/$run"
n="$(sed -n 's/.*: \([0-9]*\) cells .*/\1/p' <<<"$out" | head -1)"
[[ "$rc" == 0 ]] && ok "exit 0" || { bad "exit $rc"; tail -20 <<<"$out"; }
[[ -n "$n" && "$(grep -c '^=== \[' <<<"$out")" == "$n" ]] && ok "all $n cells started" || bad "cells started: $(grep -c '^=== \[' <<<"$out") of ${n:-?}"
[[ "$(grep -c '^  ok  req/s' <<<"$out")" == "$n" ]] && ok "every cell reconciled" || bad "reconciled: $(grep -c '^  ok  req/s' <<<"$out") of $n"
[[ -s "$R/summary.md" && -s "$R/summary.json" ]] && ok "summary.md and summary.json written" || bad "no summary in $R"
grep -q -- '--otel-url http://otel-collector.monitoring.svc:4318' "$LOG" && ok "cells stream to the collector over OTLP" || bad "no --otel-url"
grep -q -- '--request-rate' "$LOG" && ok "capacity cells carry their offered rate" || bad "no capacity cell ran"
grep -q -- '--server-metrics' "$LOG" && ok "cells scrape the worker pods" || bad "no --server-metrics"
! grep -q '✗ failed' <<<"$out" && ok "no command failed along the way" || { bad "a command failed:"; grep '✗ failed' <<<"$out"; }
jq -e '.mixed_hardware and (.workers | length) == 2' "$R/summary.json" >/dev/null && grep -q 'Mixed hardware' "$R/summary.md" \
  && ok "worker hardware recorded, mixed GPU types flagged" || bad "no worker placement or no mixed-hardware note"
grep -q 'delete pod aiperf-runner' "$LOG" && ok "runner removed at the end" || bad "runner left behind"
[[ -n "${KEEP:-}" ]] && echo "  kept $R" || { [[ -n "$run" ]] && rm -rf "$R"; }
exit $fail
