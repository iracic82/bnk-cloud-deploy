# shellcheck shell=bash
# Preflight: tools, cluster access, Kubernetes minor, release, secrets
for t in kubectl helm yq jq aws envsubst; do command -v "$t" >/dev/null || die "missing tool: $t"; done
kubectl version -o json >/dev/null 2>&1 || die "cannot reach the Kubernetes API (kubeconfig/context)"
assert_cluster "$(cl .name)" "$(cl .aws.region)"   # the context must be this cluster, not whatever was current
minor="$(kubectl version -o json | jq -r '.serverVersion.major + "." + (.serverVersion.minor | sub("[^0-9]";""))')"
if rel '.prerequisites.kubernetes_minors[]' | grep -qx "$minor"; then ok "Kubernetes $minor is qualified for BNK $BNK_VERSION"
else info "Kubernetes $minor is not in BNK $BNK_VERSION's qualified list ($(rel '.prerequisites.kubernetes_minors | join(",")'))"; fi
[[ -n "${FAR_PULL_JSON:-}" && -s "$FAR_PULL_JSON" ]] || die "FAR_PULL_JSON must point to the F5 Artifact Registry key"
if [[ -z "${BNK_LICENSE_JWT:-}" ]]; then
  [[ -n "${BNK_LICENSE_FILE:-}" && -s "$BNK_LICENSE_FILE" ]] || die "set BNK_LICENSE_JWT or BNK_LICENSE_FILE"
  BNK_LICENSE_JWT="$(tr -d '[:space:]' < "$BNK_LICENSE_FILE")"
fi
export BNK_LICENSE_JWT
aws sts get-caller-identity >/dev/null 2>&1 || die "no AWS credentials in the environment"
ok "tools, API, secrets and AWS identity present; release $BNK_VERSION (manifest $(rel .manifest.digest | cut -c1-19)…)"
