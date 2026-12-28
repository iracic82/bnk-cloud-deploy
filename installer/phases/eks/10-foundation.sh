# shellcheck shell=bash
# Namespaces, F5 registry secret, cert-manager + CA chain, Multus
for ns in cert-manager f5-cne-core f5-cne-system f5-utils bnk-system; do
  kubectl create namespace "$ns" --dry-run=client -o yaml | kapply
done
auth="$(printf '_json_key_base64:%s' "$(tr -d '[:space:]' < "$FAR_PULL_JSON")" | base64 -w0)"
dcj="$(printf '{"auths":{"repo.f5.com":{"auth":"%s"}}}' "$auth")"
for ns in f5-cne-core f5-cne-system f5-utils default; do
  kubectl -n "$ns" create secret generic far-secret --type=kubernetes.io/dockerconfigjson \
    --from-literal=.dockerconfigjson="$dcj" --dry-run=client -o yaml | kapply
done
ok "namespaces and far-secret"

CM_VER="$(rel .prerequisites.cert_manager)"
if kubectl -n cert-manager get deploy cert-manager -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null | grep -q ":$CM_VER$"; then
  ok "cert-manager $CM_VER present"
elif ! plan; then
  kubectl apply --server-side --force-conflicts -f "https://github.com/cert-manager/cert-manager/releases/download/$CM_VER/cert-manager.yaml" >/dev/null
  for d in cert-manager cert-manager-cainjector cert-manager-webhook; do wait_rollout cert-manager "deploy/$d"; done
  ok "cert-manager $CM_VER installed"
else ok "plan: would install cert-manager $CM_VER"; fi
plan || kapply_retry <<YAML
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: {name: $CLUSTER-selfsigned-cluster-issuer}
spec: {selfSigned: {}}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: $CLUSTER-ca, namespace: cert-manager}
spec:
  isCA: true
  commonName: $CLUSTER-root-ca          # must differ from every leaf CN, or CWC fails x509
  secretName: $CLUSTER-ca-secret
  privateKey: {algorithm: RSA, size: 4096}
  issuerRef: {name: $CLUSTER-selfsigned-cluster-issuer, kind: ClusterIssuer}
---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: {name: $CA_ISSUER}
spec: {ca: {secretName: $CLUSTER-ca-secret}}
YAML
plan || { kubectl -n cert-manager wait --for=condition=Ready "certificate/$CLUSTER-ca" --timeout=180s >/dev/null || die "CA certificate not Ready"; }
ok "CA chain: ClusterIssuer $CA_ISSUER"

MULTUS="$(rel .prerequisites.multus)"
if plan; then ok "plan: would install Multus $MULTUS (thin, token-watch)"; else
  curl -fsSL "https://raw.githubusercontent.com/k8snetworkplumbingwg/multus-cni/$MULTUS/deployments/multus-daemonset.yml" \
  | yq 'select(.kind == "DaemonSet").spec.template.spec.containers[0].args |= ((. // []) - ["--skip-config-watch"] | . + ["--cleanup-config-on-exit=true"] | unique)
        | select(.kind == "DaemonSet").spec.template.spec.containers[0].resources.limits.memory = "512Mi"' \
  | kubectl apply --server-side --force-conflicts -f - >/dev/null
  wait_crd network-attachment-definitions.k8s.cni.cncf.io
  wait_rollout kube-system ds/kube-multus-ds 300s
  ok "Multus $MULTUS (--cleanup-config-on-exit: kubeconfig token refresh; 512Mi: BNK floods it)"
fi
