# shellcheck shell=bash
# Known-failure repairs (awsbnkctl heal registry): detect, fix only when detected
plan && { ok "plan: heals run only on install"; return 0; }
healed=0
# cwc: started during a network blip, Ready but never processes the License
if kubectl -n f5-cne-core get pods -l app=cwc -o json | jq -e '.items[] | select((.status.containerStatuses // [] | map(.restartCount) | add // 0) >= 3 and ([.status.conditions[]? | select(.type=="Ready" and .status!="True")] | length > 0))' >/dev/null; then
  kubectl -n f5-cne-core delete pod -l app=cwc --wait=false >/dev/null; healed=1; ok "heal cwc: restarted"; fi
# dssm probes: strict TLS probe fails against the self-signed chain. Detect the failure, not the config:
# the lifecycle operator rewrites cm f5-dssm to the strict form on every reconcile, and on a healthy
# cluster the strict probe passes, so "cm looks strict" fired on every install and restarted all six
# dSSM pods at once (e2e runs 1-3, 2026-12-28). Act only when dSSM is down and a pod older than
# 3 min (past normal startup) is still unready.
dssm_failing() {
  cond -n f5-cne-system cneinstance "$CLUSTER-bnk" | grep -qx 'DSSMAvailable=True' && return 1
  kubectl -n f5-cne-system get pods -l 'app in (f5-dssm-db,f5-dssm-sentinel)' -o json | jq -e '[.items[]
    | select((now - (.metadata.creationTimestamp | fromdate)) > 180)
    | select([.status.conditions[]? | select(.type=="Ready" and .status!="True")] | length > 0)] | length > 0' >/dev/null
}
if dssm_failing && kubectl -n f5-cne-system get cm f5-dssm -o json 2>/dev/null | jq -e '.data | to_entries[] | select(.value | test(" --tls ") and (test("--tls --insecure") | not))' >/dev/null; then
  kubectl -n f5-cne-system get cm f5-dssm -o json | jq '.data |= with_entries(.value |= gsub(" --tls "; " --tls --insecure "))' | kubectl apply -f - >/dev/null
  kubectl -n f5-cne-system delete pod -l 'app in (f5-dssm-db,f5-dssm-sentinel)' --wait=false >/dev/null; healed=1; ok "heal dssm-probe: --insecure on probes"; fi
# pod-manager: missing gRPC client cert mount
if kubectl -n f5-cne-system get deploy f5-cne-controller -o json | jq -e '.spec.template.spec.containers[] | select(.name=="f5-tmm-pod-manager") | (.volumeMounts // []) | map(.mountPath) | index("/tls/f5ingress/grpc/clt") | not' >/dev/null 2>&1; then
  s=tls-f5ingress-grpc-clt-secret
  kubectl -n f5-cne-system get secret "$s" -o json | jq '.data["f5ingress-grpc-clt.pem"] = .data["tls.crt"] | .data["f5ingress-grpc-clt-key.pem"] = .data["tls.key"]' | kubectl apply -f - >/dev/null
  idx="$(kubectl -n f5-cne-system get deploy f5-cne-controller -o json | jq '[.spec.template.spec.containers[].name] | index("f5-tmm-pod-manager")')"
  kubectl -n f5-cne-system patch deploy f5-cne-controller --type=json -p "[
    {\"op\":\"add\",\"path\":\"/spec/template/spec/volumes/-\",\"value\":{\"name\":\"tls-f5ingress-grpc-clt-volume\",\"secret\":{\"secretName\":\"$s\"}}},
    {\"op\":\"add\",\"path\":\"/spec/template/spec/containers/$idx/volumeMounts/-\",\"value\":{\"name\":\"tls-f5ingress-grpc-clt-volume\",\"mountPath\":\"/tls/f5ingress/grpc/clt\",\"readOnly\":true}}]" >/dev/null
  healed=1; ok "heal pod-manager: gRPC client cert mounted"; fi
# tmm-log-stream: TMM logs only reach collectors once fluentd has a stdout store
if kubectl -n f5-cne-core get cm f5-toda-fluentd-custom >/dev/null 2>&1 && \
   ! kubectl -n f5-cne-core get cm f5-toda-fluentd-custom -o jsonpath='{.data.stdout\.conf}' | grep -qE '^\s*@type stdout'; then
  kubectl -n f5-cne-core patch cm f5-toda-fluentd-custom --type=merge -p '{"data":{"stdout.conf":"<store>\n  @type stdout\n</store>\n"}}' >/dev/null
  kubectl -n f5-cne-core delete pod -l app=toda-fluentd --wait=false >/dev/null; healed=1; ok "heal tmm-log-stream"; fi
# tmm-nic-lost (seen on EKS 2026-12-28): the ENI was detached and re-attached while TMM ran. TMM stays
# 7/7 Running and every status stays True, but no traffic passes: its NIC is gone from the pod and
# the re-attached one sits on the host. A fresh TMM pod gets it back through the host-device CNI.
att="$(aws ec2 describe-network-interfaces --region "$AWS_REGION" --network-interface-ids "$EXT_ENI" --query 'NetworkInterfaces[0].Attachment.AttachTime' --output text 2>/dev/null || true)"
start="$(kubectl -n f5-cne-system get pods -l app=f5-tmm -o jsonpath='{.items[0].status.startTime}' 2>/dev/null || true)"
if [[ "$att" != None && -n "$att" && -n "$start" ]] && (( $(date -d "$att" +%s) > $(date -d "$start" +%s) )); then
  kubectl -n f5-cne-system delete pod -l app=f5-tmm --wait=false >/dev/null; healed=1
  ok "heal tmm-nic-lost: ENI re-attached at $att after TMM started at $start, TMM restarted"; fi
# controller IRSA lost (e.g. FLO re-rendered the Deployment)
if ! kubectl -n f5-cne-system get sa f5-cne-controller -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}' | grep -q arn:; then
  # shellcheck disable=SC1091
  source "$ROOT/installer/phases/eks/45-identity.sh"; healed=1; fi
if [[ "$healed" == "0" ]]; then ok "no known failure detected"; fi
