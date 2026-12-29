# shellcheck shell=bash
# Licence
wait_crd licenses.k8s.f5net.com
kapply_retry <<YAML || die "License CR rejected"
apiVersion: k8s.f5net.com/v1
kind: License
metadata: {name: bnk-license, namespace: f5-cne-core, labels: {app.kubernetes.io/managed-by: bnk-cloud-deploy}}
spec: {operationMode: connected, jwt: "$BNK_LICENSE_JWT"}
YAML
plan && { ok "plan: License CR validates"; return 0; }
# F5 answers registration within a minute or two. A refusal (an expired or revoked licence: "CAT is
# invalid", e2e run 12) otherwise surfaces 3 min later as "GatewayClass not Accepted": the controller
# owns nothing until the licence is active. Say what F5 said, now.
for ((i = 0; i < 300; i += 10)); do
  lic="$(kubectl -n f5-cne-core get license bnk-license -o json 2>/dev/null || true)"; [[ -n "$lic" ]] || lic='{}'
  st="$(jq -r '.status.state // ""' <<<"$lic")"
  case "$st" in
    Active) ok "License Active ($(jq -r '.status.entitlementType // "?"' <<<"$lic"), expires $(jq -r '.status.licenseExpiryDate // "?"' <<<"$lic"))"; return 0;;
    *Fail*|*Invalid*|*Expired*|*Revoked*)
      die "licence refused by F5: $st: $(jq -r '[.status.conditions[]? | select(.status == "False") | .message] | join("; ")' <<<"$lic" | redact). Issue a new trial and update the BNK_LICENSE_JWT secret";;
  esac
  sleep 10
done
ok "License CR applied, state '${st:-none}' after 5 min (activation is checked again in 65-ready)"
