# shellcheck shell=bash
# Terraform for one cluster, after bnk_config. The only place that runs terraform init, plan or apply:
# bin/bnk, ci/e2e.sh and scripts/teardown.sh all come through here.
# Every function may run as an `if` condition, where bash ignores set -e: each command carries its own
# `|| return 1`.

# tf_init : the backend the config resolved (s3 bucket/key/region, or a local state file)
tf_init() {
  if [[ "$BNK_STATE_BACKEND" == local ]]; then
    [[ -f "$BNK_TF_DIR/backend_override.tf" ]] || printf 'terraform {\n  backend "local" {}\n}\n' > "$BNK_TF_DIR/backend_override.tf" || return 1
    terraform -chdir="$BNK_TF_DIR" init -input=false -reconfigure >/dev/null || return 1
  else
    rm -f "$BNK_TF_DIR/backend_override.tf"
    terraform -chdir="$BNK_TF_DIR" init -input=false -reconfigure -backend-config="bucket=$BNK_STATE_BUCKET" \
      -backend-config="key=$BNK_STATE_KEY" -backend-config="region=$BNK_STATE_REGION" >/dev/null || return 1
  fi
}

# tf_vars <gpu_override> : the -var arguments, into the array TF_VARS
tf_vars() {
  TF_VARS=(-var "cluster_file=$BNK_ROOT/$BNK_CLUSTER_FILE" -var "gpu_override=${1:-}")
  [[ "$BNK_CLUSTER_FILE" == /* ]] && TF_VARS[1]="cluster_file=$BNK_CLUSTER_FILE"
  [[ -n "$BNK_ADMIN_ROLE_ARNS" ]] && TF_VARS+=(-var "admin_role_arns=$BNK_ADMIN_ROLE_ARNS")
  [[ -n "$BNK_PERMISSIONS_BOUNDARY_ARN" ]] && TF_VARS+=(-var "permissions_boundary_arn=$BNK_PERMISSIONS_BOUNDARY_ARN")
  return 0
}

# tf_plan <planfile> [gpu_override] [lock] : plan into a file, then the TMM-NIC guard on it.
# Returns 0 no changes, 2 changes, 1 error or a guarded change (terraform's -detailed-exitcode).
tf_plan() {
  local out=$1 gpu=${2:-} lock=${3:-true} rc=0
  tf_vars "$gpu"
  rm -f "$out"
  terraform -chdir="$BNK_TF_DIR" plan -input=false -lock="$lock" -detailed-exitcode -out="$out" "${TF_VARS[@]}" || rc=$?
  (( rc == 1 )) && return 1
  "$BNK_ROOT/tests/tf-guard.sh" "$BNK_TF_DIR" "$out" || return 1   # never detach TMM's NIC by accident
  return "$rc"
}

# tf_apply [gpu_override] : one guarded plan and apply. Never applies a stale plan.
tf_apply() {
  local p="$BNK_TF_DIR/bnk-apply.tfplan" rc=0
  tf_plan "$p" "${1:-}" >/dev/null || rc=$?
  (( rc == 1 )) && { rm -f "$p"; echo "bnk: plan failed or was refused by the TMM guard (run: bnk plan --cluster $BNK_CLUSTER_FILE)" >&2; return 1; }
  if (( rc == 0 )); then rm -f "$p"; echo "  no changes"; return 0; fi
  terraform -chdir="$BNK_TF_DIR" apply -input=false "$p" | tail -3 || { rm -f "$p"; return 1; }
  rm -f "$p"
}

# tf_output_json : every output (facts parameter name, kubeconfig command, ...)
tf_output_json() { terraform -chdir="$BNK_TF_DIR" output -json; }

# kubeconfig : point kubectl at the cluster
kubeconfig() { aws eks update-kubeconfig --name "$BNK_NAME" --region "$BNK_REGION" >/dev/null || return 1; }
