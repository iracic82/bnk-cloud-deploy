#!/usr/bin/env bash
# The standard comparison on a cluster with the Dynamo stage installed: same two workers, four paths.
#   tests/bench/matrix.sh --cluster clusters/bnk-eks-lab.yaml [--workloads "smoke prefix"] [--sweep "bnk-rr bnk-epp"]
#                         [--targets "direct bnk-rr bnk-epp dynamo-frontend"]   (one cell: --targets bnk-epp --workloads smoke --sweep "")
# One results directory per run under tests/bench/results/. Exits 1 if any run failed (after running them all).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WL="smoke prefix"; SWEEP="bnk-rr bnk-epp"; TARGETS="direct bnk-rr bnk-epp dynamo-frontend"
while [[ $# -gt 0 ]]; do case "$1" in --cluster) F=$2; shift 2;; --workloads) WL=$2; shift 2;; --sweep) SWEEP=$2; shift 2;; --targets) TARGETS=$2; shift 2;;
  *) echo "unknown $1"; exit 2;; esac; done
for t in $TARGETS $SWEEP; do [[ "$t" =~ ^(direct|bnk-rr|bnk-epp|dynamo-frontend)$ ]] || { echo "unknown target $t"; exit 2; }; done
MODEL="$(yq -r .inference.model "$F")"
# shellcheck source=lib.sh
source "$HERE/lib.sh"
declare -A URL; bench_urls "$F"
SCRAPE=(--scrape "dynamo:nvidia.com/dynamo-component-type=worker:8000")
FAILED=()
run() { echo "=== $1 $2"; "$HERE/run.sh" --target "$1" --workload "$2" --url "${URL[$1]}" --model "$MODEL" "${SCRAPE[@]}" || FAILED+=("$1/$2"); }
for w in $WL; do for t in $TARGETS; do run "$t" "$w"; done; done
for t in $SWEEP; do run "$t" sweep; done
if ((${#FAILED[@]})); then echo "matrix FAILED: ${FAILED[*]}"; exit 1; fi
echo "matrix done: all runs passed"
