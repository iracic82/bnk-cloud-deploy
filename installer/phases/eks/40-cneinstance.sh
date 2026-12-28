# shellcheck shell=bash
# CNEInstance in AWS cloud mode
render "$ROOT/platforms/eks/manifests/cneinstance.yaml" | kapply_retry || die "CNEInstance rejected"
plan || { retry 24 5 bash -c "kubectl -n f5-cne-system get cneinstance $CLUSTER-bnk -o jsonpath='{.status.conditions}' | grep -q type" \
  || die "CNEInstance never reconciled (FLO logs: kubectl -n f5-cne-core logs deploy/f5-lifecycle-operator)"; }
ok "CNEInstance $CLUSTER-bnk (manifest $MANIFEST_VERSION, TMM ${TMM_CPU} CPU / ${TMM_MEMORY} / ${TMM_HUGEPAGES} hugepages, routes keep $SERVICE_CIDR)"
