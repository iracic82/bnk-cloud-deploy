# shellcheck shell=bash
# TMM node: the one node Terraform labelled, with 2 MiB hugepages advertised
export TMM_NODE
TMM_NODE="$(kubectl get nodes -l bnk-cloud-deploy/role=tmm -o jsonpath='{.items[0].metadata.name}')"
[[ -n "$TMM_NODE" ]] || die "no node labelled bnk-cloud-deploy/role=tmm (the Terraform tmm node group)"
hp="$(kubectl get node "$TMM_NODE" -o jsonpath='{.status.allocatable.hugepages-2Mi}')"
need_mi=$(( $(numfmt --from=iec-i <<<"${TMM_HUGEPAGES}") / 1048576 ))
have_mi=$(( $(numfmt --from=iec-i <<<"${hp:-0}") / 1048576 ))
(( have_mi >= need_mi )) || die "TMM node $TMM_NODE advertises ${hp:-0} hugepages-2Mi, TMM needs $TMM_HUGEPAGES"
ok "TMM node $TMM_NODE: hugepages-2Mi $hp (needs $TMM_HUGEPAGES)"
