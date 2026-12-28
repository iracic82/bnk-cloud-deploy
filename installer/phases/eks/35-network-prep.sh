# shellcheck shell=bash
# Cloud network mapping, TMM network attachment, storage class, inference CRDs
render "$ROOT/platforms/eks/manifests/network-prep.yaml" | kapply_retry
ok "cloud-network-mapping ($AZ: mgmt $MGMT_CIDR, ext $EXT_CIDR), NAD external-netdevice ($EXT_PCI), StorageClass bnk-gp3"
GIE="$(rel .prerequisites.gie)"
if kubectl get crd inferencepools.inference.networking.k8s.io >/dev/null 2>&1; then ok "Inference Extension CRDs present"
elif plan; then ok "plan: would install Gateway API Inference Extension $GIE"
else
  kubectl apply --server-side --force-conflicts \
    -f "https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/$GIE/manifests.yaml" >/dev/null
  wait_crd inferencepools.inference.networking.k8s.io
  ok "Gateway API Inference Extension $GIE (InferencePool), before the controller is told to watch it"
fi
for ns in $(cl '.inference.epp_namespaces // [] | .[]'); do
  kubectl create namespace "$ns" --dry-run=client -o yaml | kapply
  kubectl -n default get secret far-secret -o json | jq 'del(.metadata.namespace,.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.managedFields)' \
    | kubectl -n "$ns" apply -f - >/dev/null
  ok "endpoint-picker namespace $ns with far-secret (the F5 EPP image comes from F5's registry)"
done
