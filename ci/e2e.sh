#!/usr/bin/env bash
# End-to-end proof for one cluster file, the same path on a laptop and in CI (.github/workflows/e2e.yml):
#   infra (plan -> tf-guard -> apply) -> BNK (installer plan, install | Argo CD) -> smoke
#   -> observability (when the cluster file turns it on) [-> bench runner, with --production] -> GPU on -> Dynamo stage -> bench
#   -> GPU off (always, even on failure) [-> teardown]
#
#   ci/e2e.sh --cluster clusters/bnk-eks-lab.yaml (--state-bucket <b> | --local-state) [options]
#     --installer pipeline|argocd   default: pipeline. argocd also needs IMAGE, REPO and REV in the env
#     --bench "smoke prefix"        workloads for tests/bench/matrix.sh ("" skips the bench)
#     --sweep "bnk-rr bnk-epp"      targets that also get the concurrency sweep ("" skips it)
#     --production <reps>           also run tests/bench/production.sh with that many reps (about 30 min
#                                   per rep plus the capacity sweep; the numbers to quote, see its header)
#     --no-gpu                      stop after smoke (no Dynamo, no bench, no GPU cost)
#     --teardown                    destroy everything at the end, pass or fail (scripts/teardown.sh)
# Env: FAR_PULL_JSON, BNK_LICENSE_FILE (always); ADMINS, BOUNDARY (CI: HCL list / ARN for terraform).
# Every phase prints "E2E <phase> ok|FAIL"; the last line is E2E_RC=<rc>.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
INSTALLER=pipeline; BENCH="smoke prefix"; SWEEP="bnk-rr bnk-epp"; PROD=""; GPU=1; TEARDOWN=0; BUCKET=""; LOCAL=0
while [[ $# -gt 0 ]]; do case "$1" in
  --cluster) F=$2; shift 2;; --state-bucket) BUCKET=$2; shift 2;; --local-state) LOCAL=1; shift;;
  --installer) INSTALLER=$2; shift 2;; --bench) BENCH=$2; shift 2;; --sweep) SWEEP=$2; shift 2;; --production) PROD=$2; shift 2;;
  --no-gpu) GPU=0; shift;; --teardown) TEARDOWN=1; shift;; *) echo "unknown $1"; exit 2;; esac; done
[[ -f "${F:-}" ]] || { echo "need --cluster <file>"; exit 2; }
[[ -n "$BUCKET" || "$LOCAL" == 1 ]] && [[ -z "$BUCKET" || "$LOCAL" == 0 ]] || { echo "need exactly one of --state-bucket, --local-state"; exit 2; }
case "$INSTALLER" in pipeline) ;; argocd) : "${IMAGE:?argocd needs IMAGE}" "${REPO:?}" "${REV:?}";; *) echo "bad --installer"; exit 2;; esac
: "${FAR_PULL_JSON:?}" "${BNK_LICENSE_FILE:?}"
N="$(yq -r .name "$F")"; P="$(yq -r .platform "$F")"; R="$(yq -r .aws.region "$F")"; TF="platforms/$P/terraform"
[[ "$GPU" == 0 || "$(yq -r '.dynamo // ""' "$F")" != "" ]] || { echo "$F has no dynamo release: use --no-gpu"; exit 2; }

phase() { echo; echo "=== E2E $1  $(date -u +%H:%M:%SZ)"; }
step() { local name=$1; shift; phase "$name"; if "$@"; then echo "E2E $name ok"; else echo "E2E $name FAIL"; return 1; fi; }

tf_init() {
  if [[ "$LOCAL" == 1 ]]; then
    [[ -f "$TF/backend_override.tf" ]] || printf 'terraform {\n  backend "local" {}\n}\n' > "$TF/backend_override.tf" || return 1
    terraform -chdir="$TF" init -input=false >/dev/null || return 1
  else
    terraform -chdir="$TF" init -input=false -reconfigure -backend-config="bucket=$BUCKET" \
      -backend-config="key=$P/$N.tfstate" -backend-config="region=$R" >/dev/null || return 1
  fi
}
# One guarded apply. $1 = gpu_override ("" follows git, on, off).
# Every function here may run as an `if` condition (step, gpu_off), where bash ignores set -e:
# each command therefore carries its own `|| return 1`. Never rely on errexit inside them.
tf_apply() {
  local extra=(-var "cluster_file=$ROOT/$F" -var "gpu_override=$1")
  [[ -n "${ADMINS:-}" ]] && extra+=(-var "admin_role_arns=$ADMINS")
  [[ -n "${BOUNDARY:-}" ]] && extra+=(-var "permissions_boundary_arn=$BOUNDARY")
  rm -f "$TF/e2e.tfplan"                                   # never apply a stale plan
  terraform -chdir="$TF" plan -input=false -out=e2e.tfplan "${extra[@]}" >/dev/null || return 1
  tests/tf-guard.sh "$TF" e2e.tfplan || return 1            # never detach TMM's NIC
  terraform -chdir="$TF" apply -input=false e2e.tfplan | tail -3 || return 1
  rm -f "$TF/e2e.tfplan"
}
kubeconfig() { aws eks update-kubeconfig --name "$N" --region "$R" >/dev/null || return 1; }

install_bnk() {
  if [[ "$INSTALLER" == pipeline ]]; then
    installer/install.sh --cluster "$F" --plan || return 1
    installer/install.sh --cluster "$F" || return 1
  else
    argocd/applications.sh --cluster "$F" --image "$IMAGE" --repo "$REPO" --revision "$REV" --wait || return 1
  fi
}

GPU_ON=0
# GPU_MARK (CI): a file the workflow's backstop step reads to know this run switched the GPUs on.
gpu_on() { GPU_ON=1; [[ -z "${GPU_MARK:-}" ]] || touch "$GPU_MARK"; tf_apply on || return 1; }
gpu_off() {   # runs from the EXIT trap too: never leave GPUs billing because a later step failed
  [[ "$GPU_ON" == 1 ]] || return 0
  phase gpu-off
  apps/dynamo/install.sh --cluster "$F" --uninstall || true   # frees the nodes before the group goes
  kubectl -n bnk-bench delete pod aiperf-runner --ignore-not-found --wait=false >/dev/null 2>&1 || true   # a preflight runner a failed stage left
  if tf_apply ""; then GPU_ON=0; [[ -z "${GPU_MARK:-}" ]] || rm -f "$GPU_MARK"; echo "E2E gpu-off ok"; else echo "E2E gpu-off FAIL: GPU nodes may still run"; return 1; fi
}
teardown() {
  phase teardown
  if [[ "$LOCAL" == 1 ]]; then scripts/teardown.sh --cluster "$F" --local-state --yes
  else scripts/teardown.sh --cluster "$F" --state-bucket "$BUCKET" --yes; fi
}
finish() {
  local rc=$?; trap - EXIT
  [[ "$TEARDOWN" == 1 ]] || gpu_off || rc=1          # teardown removes the GPU group with everything else
  if [[ "$TEARDOWN" == 1 ]]; then
    if teardown; then echo "E2E teardown ok"; else echo "E2E teardown FAIL"; rc=1; fi
  fi
  echo "E2E_RC=$rc"; exit "$rc"
}
trap finish EXIT

infra() { tf_init || return 1; tf_apply "" || return 1; kubeconfig || return 1; }
step infra        infra
step bnk-install  install_bnk
step bnk-smoke    tests/smoke.sh --cluster "$F"
# before the GPUs: the collector must be up before Dynamo points its traces at it, and it costs no GPU time
observability() { apps/observability/install.sh --cluster "$F" --plan || return 1; apps/observability/install.sh --cluster "$F" || return 1; }
step observability observability
[[ "$GPU" == 1 ]] || exit 0
if [[ -n "$PROD" ]]; then
  [[ "$PROD" =~ ^[1-9][0-9]?$ ]] || { echo "--production: reps, 1 to 99"; exit 2; }
  # before the GPUs: a benchmark runner the system nodes cannot place fails here, not after Dynamo
  step bench-runner tests/bench/production.sh --cluster "$F" --preflight
fi
step gpu-on       gpu_on
step dynamo       apps/dynamo/install.sh --cluster "$F"
if [[ -n "$BENCH$SWEEP" ]]; then
  step bench tests/bench/matrix.sh --cluster "$F" --workloads "$BENCH" --sweep "$SWEEP"
fi
if [[ -n "$PROD" ]]; then
  step production tests/bench/production.sh --cluster "$F" --reps "$PROD"
fi
