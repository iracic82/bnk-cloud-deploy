# shellcheck shell=bash
# Shared helpers. Every phase is sourced into the same shell, with these and the context below set.
C_OK=$'\e[32m'; C_ERR=$'\e[31m'; C_DIM=$'\e[2m'; C_OFF=$'\e[0m'
[[ -t 1 ]] || { C_OK=""; C_ERR=""; C_DIM=""; C_OFF=""; }
ok()   { printf '  %s✓%s %s\n' "$C_OK" "$C_OFF" "$*"; }
info() { printf '  %s·%s %s\n' "$C_DIM" "$C_OFF" "$*"; }
die()  { printf '  %s✗ %s%s\n' "$C_ERR" "$*" "$C_OFF" >&2; exit 1; }
plan() { [[ "$DRY_RUN" == "1" ]]; }

# retry <attempts> <sleep> cmd...   (webhooks come up after the CRDs; applies race them)
retry() { local n=$1 s=$2 i; shift 2; for ((i=1; i<=n; i++)); do "$@" && return 0; sleep "$s"; done; return 1; }

# apply YAML from stdin; server-side dry run in plan mode
kapply() {
  if plan; then kubectl apply --dry-run=server -f - >/dev/null; else kubectl apply -f - >/dev/null; fi
}
kapply_retry() { local y; y="$(cat)"; retry 30 10 kapply <<<"$y"; }

# render <template> : substitute only ${UPPER_CASE} names that are exported, leave everything else
render() { envsubst "$(env | sed -n 's/^\([A-Z][A-Z0-9_]*\)=.*/${\1}/p' | tr '\n' ' ')" < "$1"; }

wait_crd() { retry "${2:-36}" 5 kubectl get crd "$1" >/dev/null 2>&1 || die "CRD $1 never appeared"; }
wait_rollout() { kubectl -n "$1" rollout status "$2" --timeout="${3:-600s}" >/dev/null || die "$1/$2 did not become ready"; }
cond() { kubectl get "$@" -o jsonpath='{range .status.conditions[*]}{.type}={.status}{"\n"}{end}' 2>/dev/null; }
wait_cond() { # wait_cond <type> <timeout-s> <kubectl get args...>
  local t=$1 to=$2 i; shift 2
  for ((i=0; i<to; i+=10)); do cond "$@" | grep -qx "$t=True" && return 0; sleep 10; done; return 1
}

fact() { jq -r "$1" <<<"$FACTS"; }
rel()  { yq -r "$1" "$RELEASE_FILE"; }
cl()   { yq -r "$1" "$CLUSTER_FILE"; }
