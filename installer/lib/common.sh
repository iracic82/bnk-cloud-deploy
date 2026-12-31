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
# Plan mode asks the API server (schema, admission, RBAC). On a fresh cluster an object can depend on
# something this same plan creates first (its namespace, or a CRD from a Helm chart): only that case
# falls back to a client-side check, and says so. Any other server error fails the plan.
kapply() {
  if ! plan; then kubectl apply -f - >/dev/null; return; fi
  local y err; y="$(cat)"
  err="$(kubectl apply --dry-run=server -f - 2>&1 >/dev/null <<<"$y")" && return 0
  if grep -qE 'no matches for kind|ensure CRDs are installed' <<<"$err"; then
    # even a client dry run needs the CRD for the mapping: all that can be checked is the YAML itself
    yq -e '.kind and .apiVersion and .metadata.name' >/dev/null <<<"$y" || { echo "$err" >&2; return 1; }
    info "  (YAML only: $(yq -N '.kind' <<<"$y" | sort -u | tr '\n' ' ')comes from a CRD a chart installs later in this plan)"; return 0
  fi
  if grep -qE 'namespaces? "[^"]+" not found' <<<"$err"; then
    kubectl apply --dry-run=client -f - >/dev/null <<<"$y" || return 1
    info "  (checked offline: its namespace is created earlier in this plan)"; return 0
  fi
  echo "$err" >&2; return 1
}
# Each attempt gets the manifest again (a here-string on retry would feed only the first attempt).
# A plan never retries: the server's answer will not change while nothing is being installed.
_kapply_doc() { kapply <<<"$1"; }
kapply_retry() { local y; y="$(cat)"; if plan; then _kapply_doc "$y"; else retry 30 10 _kapply_doc "$y"; fi; }

# render <template> : substitute only ${UPPER_CASE} names that are exported, leave everything else
render() { envsubst "$(env | sed -n 's/^\([A-Z][A-Z0-9_]*\)=.*/${\1}/p' | tr '\n' ' ')" < "$1"; }

# In plan mode nothing is being installed, so waiting cannot help: check once, report, carry on.
wait_crd() {
  if plan; then kubectl get crd "$1" >/dev/null 2>&1 || info "  (would wait for CRD $1)"; return 0; fi
  retry "${2:-36}" 5 kubectl get crd "$1" >/dev/null 2>&1 || die "CRD $1 never appeared"
}
wait_rollout() {
  if plan; then kubectl -n "$1" get "$2" >/dev/null 2>&1 || info "  (would wait for $1/$2)"; return 0; fi
  kubectl -n "$1" rollout status "$2" --timeout="${3:-600s}" >/dev/null || die "$1/$2 did not become ready"
}
cond() { kubectl get "$@" -o jsonpath='{range .status.conditions[*]}{.type}={.status}{"\n"}{end}' 2>/dev/null; }
wait_cond() { # wait_cond <type> <timeout-s> <kubectl get args...>
  local t=$1 to=$2 i; shift 2
  if plan; then cond "$@" | grep -qx "$t=True" || info "  (would wait for $t on $*)"; return 0; fi
  for ((i=0; i<to; i+=10)); do cond "$@" | grep -qx "$t=True" && return 0; sleep 10; done; return 1
}

# bnk_ready <cluster>: the one definition of "BNK is ready", for the installer and every stage after it.
# Licence Active; CNEInstance Ready/Running, or TMM and controller available; dSSM available when it is
# reported (a dSSM restart left Available=False with TMM fine, e2e run 3); Infra Programmed.
# BNK_READY_SEEN holds what was read, for the caller's message.
bnk_ready() {
  local n="$1-bnk" lic st c inf
  lic="$(kubectl -n f5-cne-core get license bnk-license -o jsonpath='{.status.state}' 2>/dev/null || true)"
  st="$(kubectl -n f5-cne-system get cneinstance "$n" -o jsonpath='{.status.state}' 2>/dev/null || true)"
  c="$(cond -n f5-cne-system cneinstance "$n" || true)"
  inf="$(cond -n f5-cne-system infra infra || true)"
  # shellcheck disable=SC2034  # read by the caller
  BNK_READY_SEEN="licence=${lic:-?} state=${st:-?} cneinstance: $(tr '\n' ' ' <<<"$c")infra: $(tr '\n' ' ' <<<"$inf")"
  [[ "$lic" == Active ]] || return 1
  [[ "$st" =~ ^(Ready|Running)$ ]] || { grep -qx F5TmmAvailable=True <<<"$c" && grep -qx CNEControllerAvailable=True <<<"$c"; } || return 1
  ! grep -q '^DSSMAvailable=' <<<"$c" || grep -qx DSSMAvailable=True <<<"$c" || return 1
  grep -qx Programmed=True <<<"$inf"
}
# wait_bnk_ready <cluster> <timeout-s>: a later stage can land on a brief dip (a pod restarting
# while nodes join), so wait for it rather than read it once.
wait_bnk_ready() {
  local i
  for ((i=0; i<$2; i+=15)); do bnk_ready "$1" && return 0; sleep 15; done
  bnk_ready "$1"
}

fact() { jq -r "$1" <<<"$FACTS"; }
rel()  { yq -r "$1" "$RELEASE_FILE"; }
cl()   { yq -r "$1" "$CLUSTER_FILE"; }

# far-secret <namespace>: the F5 Artifact Registry pull secret, built from the key (never copied
# between namespaces, so any single phase can run on its own)
far_secret() {
  local auth; auth="$(printf '_json_key_base64:%s' "$(tr -d '[:space:]' < "$FAR_PULL_JSON")" | base64 -w0)"
  kubectl -n "$1" create secret generic far-secret --type=kubernetes.io/dockerconfigjson \
    --from-literal=.dockerconfigjson="$(printf '{"auths":{"repo.f5.com":{"auth":"%s"}}}' "$auth")" --dry-run=client -o yaml | kapply
}

# assert_cluster <name> <region>: the kubeconfig context must point at that EKS cluster, so a stale
# context can never install into (or delete from) some other cluster.
# In a pod (Argo CD mode) there is no kubeconfig: the proof is the cluster CA instead. The service
# account's ca.crt must be the CA EKS reports for <name>, so a Job applied with the wrong cluster file
# stops here too.
assert_cluster() {
  local want have sa="${SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}"
  if [[ -n "${KUBERNETES_SERVICE_HOST:-}" && -r "$sa/ca.crt" ]] && ! kubectl config current-context >/dev/null 2>&1; then
    want="$(aws eks describe-cluster --name "$1" --region "$2" --query cluster.certificateAuthority.data --output text)" || die "EKS cluster $1 not found in $2"
    [[ "$(base64 -d <<<"$want" | tr -d ' \r\n')" == "$(tr -d ' \r\n' <"$sa/ca.crt")" ]] || die "this pod runs in a cluster other than $1 ($2): wrong cluster file for this Job"
    return 0
  fi
  want="$(aws eks describe-cluster --name "$1" --region "$2" --query cluster.endpoint --output text)" || die "EKS cluster $1 not found in $2"
  have="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
  [[ "${want%/}" == "${have%/}" ]] || die "kubeconfig points at $have, not $1 ($want): run aws eks update-kubeconfig --name $1 --region $2"
}


# diagnose: what BNK's controllers report, after a failed install. Only on the cluster the cluster file
# names (assert_cluster, re-run here so a --phase run is covered too). Status fields only, never spec
# (the License spec holds the JWT), and everything passes through redact on its way to the log.
redact() {
  # Fail closed. 1) Literal secrets, derived exactly as the installer uses them (far_secret, the
  # licence). 2) Any sensitive key followed by ":" or "=": the rest of the line goes, whatever the
  # quoting or escaping. 3) Auth schemes, JWTs, and any base64 run of 40+ that is not plain hex
  # (key material; hex is left so image digests stay readable).
  local lits=() key v
  [[ -n "${BNK_LICENSE_JWT:-}" ]] && lits+=("$BNK_LICENSE_JWT")
  [[ -n "${BNK_LICENSE_FILE:-}" && -r "$BNK_LICENSE_FILE" ]] && lits+=("$(tr -d '[:space:]' <"$BNK_LICENSE_FILE")")
  if [[ -n "${FAR_PULL_JSON:-}" && -r "$FAR_PULL_JSON" ]]; then
    key="$(tr -d '[:space:]' <"$FAR_PULL_JSON")"
    v="$(printf '_json_key_base64:%s' "$key" | base64 -w0)"
    lits+=("$key" "$v" "$(printf '{"auths":{"repo.f5.com":{"auth":"%s"}}}' "$v" | base64 -w0)")
    while IFS= read -r v; do [[ ${#v} -ge 8 ]] && lits+=("$v"); done < <(
      base64 -d <<<"$key" 2>/dev/null | jq -r '.. | strings | ., (tojson | .[1:-1]), (split("\n")[] | select(length >= 16))' 2>/dev/null)
  fi
  local keys='(proxy-)?authorization|auth|password|passwd|token|access_?token|refresh_?token|id_?token|secret|client_?secret|jwt|api_?key|access_?key|secret_?access_?key|private_?key|_json_key(_base64)?|credentials?'
  { if ((${#lits[@]})); then printf '%s\0' "${lits[@]}"; fi; printf '\1'; cat; } |
  awk 'BEGIN { RS = "\1"; getline blob; n = split(blob, L, "\0"); RS = "\n" }
       { for (k = 1; k <= n; k++) if (length(L[k]) >= 8) while ((i = index($0, L[k])) > 0) $0 = substr($0, 1, i-1) "[REDACTED]" substr($0, i + length(L[k]))
         out = ""; while (match($0, /[A-Za-z0-9+\/_-]{40,}={0,2}/)) { t = substr($0, RSTART, RLENGTH)
           out = out substr($0, 1, RSTART-1) (t ~ /^[0-9a-f]+$/ ? t : "[REDACTED-B64]"); $0 = substr($0, RSTART+RLENGTH) }
         print out $0 }' |
  sed -E \
    -e 's/\b(basic|bearer|digest|negotiate)[[:space:]]+[A-Za-z0-9._~+/=-]{8,}/\1 [REDACTED]/Ig' \
    -e 's/eyJ[A-Za-z0-9_-]{8,}(\.[A-Za-z0-9_-]+)*/[REDACTED-JWT]/g' \
    -e 's/((^|[^A-Za-z0-9])('"$keys"')\\*"?[[:space:]]*[:=]).*/\1 [REDACTED to end of line]/I'
}

diagnose() {
  # timeout(1), not --request-timeout: any such override flag stops kubectl from falling back to its
  # in-cluster config, and in the install pod it then dials localhost:8080 (e2e run 12, tested in a pod).
  local k="timeout 20 kubectl"
  trap - ERR; set +e   # best effort: a failed read here is reported, not a second failure
  local err
  err="$($k get ns -o name 2>&1 >/dev/null)" || { echo "── no diagnostics: the Kubernetes API refused a read: $(head -c 300 <<<"$err" | redact)" >&2; return 0; }
  ( assert_cluster "$(cl .name)" "$(cl .aws.region)" ) >/dev/null 2>&1 || { echo "── no diagnostics: kubectl does not point at $(cl .name)" >&2; return 0; }
  echo "── diagnostics ──" >&2
  {
    echo "# GatewayClass / Infra / CNEInstance conditions, License state"
    $k get gatewayclass -o json 2>/dev/null | jq -c '.items[]? | {name: .metadata.name, controller: .spec.controllerName, conditions: [.status.conditions[]? | {type, status, reason, message}]}'
    $k get infra,cneinstance -A -o json 2>/dev/null | jq -c '.items[]? | {kind, name: .metadata.name, conditions: [.status.conditions[]? | {type, status, reason, message}]}'
    $k get licenses.k8s.f5net.com -A -o json 2>/dev/null | jq -c '.items[]? | {name: .metadata.name, state: .status.state, expiry: .status.licenseExpiryDate, conditions: [.status.conditions[]? | {type, status, reason}]}'
    echo "# f5-cne-system pods"
    $k -n f5-cne-system get pods -o wide 2>&1
    echo "# warning events (f5-cne-system, last 30)"
    $k -n f5-cne-system get events --field-selector type=Warning --sort-by=.lastTimestamp 2>&1 | tail -30
    local d
    for d in $($k -n f5-cne-system get deploy -o name 2>/dev/null); do
      echo "# $d: warnings/errors in the last 300 log lines"
      $k -n f5-cne-system logs "$d" --all-containers --tail=300 2>&1 | grep -iE 'error|fail|warn|denied|gatewayclass' | tail -25
    done
  } 2>&1 | redact >&2
}
