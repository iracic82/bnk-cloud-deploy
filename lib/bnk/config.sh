# shellcheck shell=bash
# Where every pipeline setting comes from, in one place. For each setting the first of these wins:
#   1. a command-line flag (bin/bnk sets the BNK_* variable from it)
#   2. a BNK_* environment variable (what a CI system sets: GitHub, GitLab, Jenkins, a laptop)
#   3. the cluster file's pipeline: block (per cluster, so clusters can live in different accounts)
#   4. a BNK_DEFAULT_* environment variable: an organisation-wide default that a cluster file may
#      override (GitHub: repository variables). The older names BUCKET, ADMINS and BOUNDARY count here too
#   5. the built-in default
# Nothing here reads a secret. `bnk config` prints the result, which is the first thing to check when
# a pipeline does something unexpected.

# _cf <yq expr> : a value from the cluster file, "" when absent or null
_cf() { local v; v="$(yq -r "$1 // \"\"" "$BNK_CLUSTER_FILE")"; [[ "$v" == null ]] && v=""; printf '%s' "$v"; }
# _cf_json <yq expr> : a list from the cluster file as a compact JSON array ("" when absent)
_cf_json() { local v; v="$(yq -o=json -I=0 "$1 // \"\"" "$BNK_CLUSTER_FILE")"; [[ "$v" == '""' || "$v" == null ]] && v=""; printf '%s' "$v"; }

# bnk_config <clusters/name.yaml> : resolve and export every setting for that cluster
bnk_config() {
  local f=$1
  [[ -f "$f" ]] || { echo "bnk: cluster file not found: $f" >&2; return 2; }
  export BNK_CLUSTER_FILE="$f"
  BNK_NAME="$(_cf .name)"; BNK_PLATFORM="$(_cf .platform)"; BNK_REGION="$(_cf .aws.region)"
  [[ "$BNK_NAME" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "bnk: $f: .name must be lowercase letters, digits and dashes" >&2; return 2; }
  [[ -n "$BNK_PLATFORM" && -d "$BNK_ROOT/platforms/$BNK_PLATFORM" ]] || { echo "bnk: $f: unknown .platform '$BNK_PLATFORM'" >&2; return 2; }
  [[ -n "$BNK_REGION" ]] || { echo "bnk: $f: .aws.region is required" >&2; return 2; }
  BNK_TF_DIR="$BNK_ROOT/platforms/$BNK_PLATFORM/terraform"

  # Terraform state
  BNK_STATE_BACKEND="${BNK_STATE_BACKEND:-$(_cf .pipeline.state.backend)}"
  BNK_STATE_BUCKET="${BNK_STATE_BUCKET:-$(_cf .pipeline.state.bucket)}"; BNK_STATE_BUCKET="${BNK_STATE_BUCKET:-${BNK_DEFAULT_STATE_BUCKET:-${BUCKET:-}}}"
  [[ -n "$BNK_STATE_BACKEND" ]] || { [[ -n "$BNK_STATE_BUCKET" ]] && BNK_STATE_BACKEND=s3 || BNK_STATE_BACKEND=local; }
  case "$BNK_STATE_BACKEND" in
    s3) [[ -n "$BNK_STATE_BUCKET" ]] || { echo "bnk: state backend s3 needs a bucket (--state-bucket, BNK_STATE_BUCKET or pipeline.state.bucket)" >&2; return 2; } ;;
    local) BNK_STATE_BUCKET="" ;;
    *) echo "bnk: state backend must be s3 or local, got '$BNK_STATE_BACKEND'" >&2; return 2 ;;
  esac
  BNK_STATE_KEY="${BNK_STATE_KEY:-$(_cf .pipeline.state.key)}"; BNK_STATE_KEY="${BNK_STATE_KEY:-$BNK_PLATFORM/$BNK_NAME.tfstate}"
  # The bucket's region, which need not be the cluster's (one state bucket for clusters in many regions).
  BNK_STATE_REGION="${BNK_STATE_REGION:-$(_cf .pipeline.state.region)}"; BNK_STATE_REGION="${BNK_STATE_REGION:-${BNK_DEFAULT_STATE_REGION:-$BNK_REGION}}"

  # IAM inputs to Terraform
  BNK_ADMIN_ROLE_ARNS="${BNK_ADMIN_ROLE_ARNS:-$(_cf_json .pipeline.admin_role_arns)}"; BNK_ADMIN_ROLE_ARNS="${BNK_ADMIN_ROLE_ARNS:-${BNK_DEFAULT_ADMIN_ROLE_ARNS:-${ADMINS:-}}}"
  BNK_PERMISSIONS_BOUNDARY_ARN="${BNK_PERMISSIONS_BOUNDARY_ARN:-$(_cf .pipeline.permissions_boundary_arn)}"
  BNK_PERMISSIONS_BOUNDARY_ARN="${BNK_PERMISSIONS_BOUNDARY_ARN:-${BNK_DEFAULT_PERMISSIONS_BOUNDARY_ARN:-${BOUNDARY:-}}}"

  # Who installs BNK: the pipeline itself, or Argo CD (needs BNK_IMAGE, BNK_REPO, BNK_REVISION)
  BNK_INSTALLER="${BNK_INSTALLER:-$(_cf .pipeline.installer)}"; BNK_INSTALLER="${BNK_INSTALLER:-${BNK_DEFAULT_INSTALLER:-pipeline}}"
  case "$BNK_INSTALLER" in pipeline|argocd) ;; *) echo "bnk: installer must be pipeline or argocd, got '$BNK_INSTALLER'" >&2; return 2;; esac
  BNK_IMAGE="${BNK_IMAGE:-${IMAGE:-}}"; BNK_REPO="${BNK_REPO:-${REPO:-}}"; BNK_REVISION="${BNK_REVISION:-${REV:-}}"

  export BNK_NAME BNK_PLATFORM BNK_REGION BNK_TF_DIR BNK_STATE_BACKEND BNK_STATE_BUCKET BNK_STATE_KEY BNK_STATE_REGION \
    BNK_ADMIN_ROLE_ARNS BNK_PERMISSIONS_BOUNDARY_ARN BNK_INSTALLER BNK_IMAGE BNK_REPO BNK_REVISION
}

# bnk_config_print : the resolved settings, one per line (no secrets exist here to leak)
bnk_config_print() {
  local v
  for v in BNK_CLUSTER_FILE BNK_NAME BNK_PLATFORM BNK_REGION BNK_STATE_BACKEND BNK_STATE_BUCKET BNK_STATE_KEY BNK_STATE_REGION \
           BNK_ADMIN_ROLE_ARNS BNK_PERMISSIONS_BOUNDARY_ARN BNK_INSTALLER BNK_IMAGE BNK_REPO BNK_REVISION; do
    printf '%-30s %s\n' "$v" "${!v:-}"
  done
  printf '%-30s %s\n' "secrets: FAR_PULL_JSON" "$([[ -n "${FAR_PULL_JSON:-}" ]] && echo "set (${FAR_PULL_JSON})" || echo unset)"
  printf '%-30s %s\n' "secrets: BNK_LICENSE_FILE" "$([[ -n "${BNK_LICENSE_FILE:-}${BNK_LICENSE_JWT:-}" ]] && echo set || echo unset)"
}

# bnk_ci_targets <file>... : one JSON object per cluster with what a CI system needs to schedule its
# job (runner, approval environment, AWS roles). Values not in the cluster file are left empty, and
# the CI wrapper fills them from its own defaults (GitHub: repository variables).
bnk_ci_targets() {   # [--from-ref <git ref>] <file>...
  # --from-ref: who runs the jobs and as whom (runner, environments, roles, installer) comes from each
  # file as it is at <ref>, not from the working tree. A pull request's own edit therefore cannot
  # choose its runner or role: a cluster that is new in the PR gets the repository defaults ("").
  local f ref="" sched
  if [[ "${1:-}" == --from-ref ]]; then ref=$2; shift 2; fi
  for f in "$@"; do
    if [[ -n "$ref" ]]; then sched="$(git show "$ref:$f" 2>/dev/null | yq -o=json -I=0 '.pipeline // {}' 2>/dev/null || true)"
    else sched="$(yq -o=json -I=0 '.pipeline // {}' "$f")"; fi
    [[ -n "$sched" && "$sched" != null ]] || sched='{}'
    yq -o=json -I=0 '{"cluster": "'"$f"'", "name": .name, "region": .aws.region}' "$f" | jq -c --argjson p "$sched" '. + {
      runner: ($p.ci.runner // ""), environment: ($p.ci.environment // ""),
      destroy_environment: ($p.ci.destroy_environment // ""),
      plan_role_arn: ($p.ci.plan_role_arn // ""), apply_role_arn: ($p.ci.apply_role_arn // ""),
      installer: ($p.installer // "")}'
  done | jq -sc .
}
