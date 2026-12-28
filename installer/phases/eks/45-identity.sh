# shellcheck shell=bash
# cne-controller AWS identity (IRSA) and the EndpointSlice read FLO 2.30 leaves out
plan && { ok "plan: would annotate the controller ServiceAccount and grant EndpointSlice get"; return 0; }
retry 60 10 kubectl -n f5-cne-system get deploy f5-cne-controller >/dev/null 2>&1 || die "f5-cne-controller never appeared"
sa="$(kubectl -n f5-cne-system get deploy f5-cne-controller -o jsonpath='{.spec.template.spec.serviceAccountName}')"
[[ "$sa" == "f5-cne-controller" ]] || die "controller runs as '$sa', the IRSA trust (Terraform) expects f5-cne-controller"
# FLO can create the Deployment before its ServiceAccount (first install on a new cluster, e2e run 8)
retry 30 10 kubectl -n f5-cne-system get sa "$sa" >/dev/null 2>&1 || die "ServiceAccount $sa never appeared"
kubectl -n f5-cne-system annotate sa "$sa" --overwrite eks.amazonaws.com/role-arn="$(fact .controller_role_arn)" >/dev/null
kapply <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: $CLUSTER-cne-controller-endpointslices}
rules: [{apiGroups: [discovery.k8s.io], resources: [endpointslices], verbs: [get, list, watch]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: $CLUSTER-cne-controller-endpointslices}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: $CLUSTER-cne-controller-endpointslices}
subjects: [{kind: ServiceAccount, name: $sa, namespace: f5-cne-system}]
YAML
pod="$(kubectl -n f5-cne-system get pods -l app=f5-cne-controller -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
if [[ -z "$pod" ]] || ! kubectl -n f5-cne-system get pod "$pod" -o json | jq -e '[.spec.containers[].env[]?.name] | index("AWS_ROLE_ARN")' >/dev/null; then
  kubectl -n f5-cne-system rollout restart deploy/f5-cne-controller >/dev/null
  wait_rollout f5-cne-system deploy/f5-cne-controller
  ok "controller restarted to pick up its IRSA credentials"
fi
ok "controller identity: $sa -> $(fact .controller_role_arn)"
