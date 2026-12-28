# shellcheck shell=bash
# TMM network: GatewayClass, Infra (self IP, VIP pool, routes), self IP onto the ENI
wait_crd infras.gateway.k8s.f5.com; wait_crd gatewayclasses.gateway.networking.k8s.io
plan || wait_rollout f5-cne-system deploy/f5-cne-controller   # its pod serves the validating webhook
doc="$(render "$ROOT/platforms/eks/manifests/infra.yaml")"
yq 'select(.kind == "GatewayClass")' <<<"$doc" | kapply_retry || die "GatewayClass rejected"
plan && { yq 'select(.kind == "Infra")' <<<"$doc" | kapply_retry; ok "plan: GatewayClass and Infra validate"; return 0; }
wait_cond Accepted 180 gatewayclass "$CLUSTER-gatewayclass" || die "GatewayClass not Accepted (the controller reconciles Infra only after this)"
yq 'select(.kind == "Infra")' <<<"$doc" | kapply_retry || die "Infra rejected"
wait_cond Programmed 300 -n f5-cne-system infra infra || die "Infra not Programmed: kubectl -n f5-cne-system describe infra infra"
selfip="$(kubectl get ipams.fic.f5.com -A -o json 2>/dev/null | jq -r '[.items[] | select(.metadata.name | test("ext-vlan-infra")) | .status.IPStatus[]?.ip | select(. != null and . != "")][0] // ""' || true)"
[[ -n "$selfip" ]] || die "F5 IPAM allocated no self IP for ext-vlan-infra"
if aws ec2 describe-network-interfaces --region "$AWS_REGION" --network-interface-ids "$EXT_ENI" \
     --query 'NetworkInterfaces[0].PrivateIpAddresses[].PrivateIpAddress' --output text | tr '\t' '\n' | grep -qx "$selfip"; then
  ok "self IP $selfip already on $EXT_ENI"
else
  aws ec2 assign-private-ip-addresses --region "$AWS_REGION" --network-interface-id "$EXT_ENI" --private-ip-addresses "$selfip" >/dev/null
  ok "self IP $selfip put on $EXT_ENI (AWS only delivers traffic for addresses the ENI owns)"
fi
