# shellcheck shell=bash
# TMM NIC discovery: Linux name and PCI address of the data-path ENI, matched by MAC
export EXT_IFNAME EXT_PCI EXT_IFNAME_UPPER
saved="$(kubectl -n bnk-system get cm bnk-iface -o json 2>/dev/null | jq -r '.data // {}' || true)"  # absent on first run
if [[ "$(jq -r .mac <<<"${saved:-{\}}")" == "${EXT_MAC,,}" ]]; then
  EXT_IFNAME="$(jq -r .ifname <<<"$saved")"; EXT_PCI="$(jq -r .pci <<<"$saved")"
  ok "ENI $EXT_ENI is $EXT_IFNAME at $EXT_PCI (recorded)"
else
  # Read-only, so it runs in kube-system (exists before this installer creates anything, plan mode too).
  # Must run before TMM takes the NIC out of the host namespace; result is recorded for re-runs.
  pod="iface-discovery-$RANDOM"
  kubectl -n kube-system run "$pod" --restart=Never --image=alpine:3.20 \
    --overrides="$(jq -nc --arg n "$TMM_NODE" '{spec:{nodeName:$n,hostNetwork:true,tolerations:[{operator:"Exists"}],
      containers:[{name:"p",image:"alpine:3.20",command:["sh","-c","for i in /sys/class/net/*; do n=${i##*/}; [ -e $i/device ] && echo $(cat $i/address) $n $(basename $(readlink -f $i/device)); done; true"],
      securityContext:{privileged:true}}]}}')" >/dev/null
  kubectl -n kube-system wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$pod" --timeout=180s >/dev/null || die "iface discovery pod failed"
  line="$(kubectl -n kube-system logs "$pod" | awk -v m="${EXT_MAC,,}" 'tolower($1)==m')"
  kubectl -n kube-system delete pod "$pod" --wait=false >/dev/null
  [[ -n "$line" ]] || die "ENI $EXT_ENI (MAC $EXT_MAC) is not visible on $TMM_NODE: is it attached (terraform apply)?"
  read -r _ EXT_IFNAME EXT_PCI <<<"$line"
  plan || kubectl -n bnk-system create cm bnk-iface --from-literal=mac="${EXT_MAC,,}" --from-literal=ifname="$EXT_IFNAME" \
    --from-literal=pci="$EXT_PCI" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  ok "ENI $EXT_ENI is $EXT_IFNAME at $EXT_PCI on $TMM_NODE"
fi
EXT_IFNAME_UPPER="$(tr '[:lower:]-' '[:upper:]_' <<<"$EXT_IFNAME")"
