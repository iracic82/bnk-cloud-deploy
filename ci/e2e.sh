#!/usr/bin/env bash
# End-to-end proof for one cluster file, the same path on a laptop and in CI (.github/workflows/e2e.yml):
#   infra (plan -> tf-guard -> apply) -> BNK (installer plan, install | Argo CD) -> smoke
#   -> GPU on -> Dynamo stage -> bench matrix -> GPU off (always, even on failure) [-> teardown]
#
#   ci/e2e.sh --cluster clusters/bnk-eks-lab.yaml (--state-bucket <b> | --local-state) [options]
#     --installer pipeline|argocd   default: pipeline. argocd also needs IMAGE, REPO and REV in the env
#     --bench "smoke prefix"        workloads for tests/bench/matrix.sh ("" skips the bench)
#     --sweep "bnk-rr bnk-epp"      targets that also get the concurrency sweep ("" skips it)
#     --no-gpu                      stop after smoke (no Dynamo, no bench, no GPU cost)
#     --teardown                    destroy everything at the end, pass or fail (scripts/teardown.sh)
# Env: FAR_PULL_JSON, BNK_LICENSE_FILE (always); ADMINS, BOUNDARY (CI: HCL list / ARN for terraform).
# Every phase prints "E2E <phase> ok|FAIL"; the last line is E2E_RC=<rc>.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
INSTALLER=pipeline; BENCH="smoke prefix"; SWEEP="bnk-rr bnk-epp"; GPU=1; TEARDOWN=0; BUCKET=""; LOCAL=0
while [[ $# -gt 0 ]]; do case "$1" in
  --cluster) F=$2; shift 2;; --state-bucket) BUCKET=$2; shift 2;; --local-state) LOCAL=1; shift;;
  --installer) INSTALLER=$2; shift 2;; --bench) BENCH=$2; shift 2;; --sweep) SWEEP=$2; shift 2;;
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
    [[ -f "$TF/backend_override.tf" ]] || printf 'terraform {\n  backend "local" {}\n}\n' > "$TF/backend_override.tf"
    terraform -chdir="$TF" init -input=false >/dev/null
  else
    terraform -chdir="$TF" init -input=false -reconfigure -backend-config="bucket=$BUCKET" \
      -backend-config="key=$P/$N.tfstate" -backend-config="region=$R" >/dev/null
  fi
}
# One guarded apply. $1 = gpu_override ("" follows git, on, off).
tf_apply() {
  local extra=(-var "cluster_file=$ROOT/$F" -var "gpu_override=$1")
  [[ -n "${ADMINS:-}" ]] && extra+=(-var "admin_role_arns=$ADMINS")
  [[ -n "${BOUNDARY:-}" ]] && extra+=(-var "permissions_boundary_arn=$BOUNDARY")
  terraform -chdir="$TF" plan -input=false -out=e2e.tfplan "${extra[@]}" >/dev/null
  tests/tf-guard.sh "$TF" e2e.tfplan
  terraform -chdir="$TF" apply -input=false e2e.tfplan | tail -3
}
kubeconfig() { aws eks update-kubeconfig --name "$N" --region "$R" >/dev/null; }

install_bnk() {
  if [[ "$INSTALLER" == pipeline ]]; then
    installer/install.sh --cluster "$F" --plan && installer/install.sh --cluster "$F"
  else
    argocd/applications.sh --cluster "$F" --image "$IMAGE" --repo "$REPO" --revision "$REV" --wait
  fi
}

GPU_ON=0
gpu_on() { GPU_ON=1; tf_apply on; }
gpu_off() {   # runs from the EXIT trap too: never leave GPUs billing because a later step failed
  [[ "$GPU_ON" == 1 ]] || return 0
  phase gpu-off
  apps/dynamo/install.sh --cluster "$F" --uninstall || true   # frees the nodes before the group goes
  if tf_apply ""; then GPU_ON=0; echo "E2E gpu-off ok"; else echo "E2E gpu-off FAIL: GPU nodes may still run"; return 1; fi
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

step infra        eval 'tf_init && tf_apply "" && kubeconfig'
step bnk-install  install_bnk
step bnk-smoke    tests/smoke.sh --cluster "$F"
[[ "$GPU" == 1 ]] || exit 0
step gpu-on       gpu_on
step dynamo       apps/dynamo/install.sh --cluster "$F"
if [[ -n "$BENCH$SWEEP" ]]; then
  step bench tests/bench/matrix.sh --cluster "$F" --workloads "$BENCH" --sweep "$SWEEP"
fi
