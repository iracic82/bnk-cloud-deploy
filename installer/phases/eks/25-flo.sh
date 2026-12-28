# shellcheck shell=bash
# F5 Lifecycle Operator, at the version the release manifest names
FLO="$(rel .bnk.flo_chart)"
export HELM_REGISTRY_CONFIG; HELM_REGISTRY_CONFIG="$(mktemp)"
helm registry login repo.f5.com -u _json_key_base64 --password-stdin < "$FAR_PULL_JSON" >/dev/null 2>&1 || die "FAR login failed"
cur="$(helm -n f5-cne-core list -f '^f5-lifecycle-operator$' -o json | jq -r '.[0].chart // ""')"
if [[ "$cur" == "f5-lifecycle-operator-$FLO" ]]; then ok "FLO $FLO present"
elif plan; then ok "plan: would install FLO $FLO (now: ${cur:-none})"
else
  vals="$(mktemp)"; chmod 600 "$vals"
  yq -n '.global.certmgr.clusterIssuer = strenv(CA_ISSUER) | .global.imagePullSecrets = [{"name":"far-secret"}]
    | .containerPlatform = "AWS" | .image = {"repository":"repo.f5.com/images","pullPolicy":"IfNotPresent"}
    | .fluentbit_sidecar.enabled = false
    | .["f5-spk-crds-common"].versionValidator.image.repository = "repo.f5.com/images"
    | .["f5-spk-crds-service-proxy"].versionValidator.image.repository = "repo.f5.com/images"
    | .["f5-ipam-operator"] = {"image":{"repository":"repo.f5.com/images","pullPolicy":"IfNotPresent"},"namespace":"default","nameOverride":"f5-ipam-operator","fullnameOverride":"f5-ipam-operator"}
    | .["f5-spk-cnf-flo"].certman.issuer = strenv(CA_ISSUER)
    | .license = {"operationMode":"connected","jwt":strenv(BNK_LICENSE_JWT),"friendlyName":"BNK " + strenv(CLUSTER),
        "teemCertUrl":"https://product.apis.f5.com/ee/v1","teemEntitlementUrl":"https://product-s.apis.f5.com/ee/v1",
        "teemInitialConfigUrl":"https://product-s.apis.f5.com/ee/v1","logLevel":"info","kid":"v1","alg":"RS512","kty":"RSA","use":"sig"}' > "$vals"
  helm upgrade --install f5-lifecycle-operator oci://repo.f5.com/charts/f5-lifecycle-operator --version "$FLO" \
    -n f5-cne-core -f "$vals" --wait --timeout 15m >/dev/null || { rm -f "$vals"; die "FLO install failed"; }
  rm -f "$vals"
  wait_crd cneinstances.k8s.f5.com 60
  ok "FLO $FLO installed"
fi
rm -f "$HELM_REGISTRY_CONFIG"
