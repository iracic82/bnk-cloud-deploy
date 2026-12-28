# shellcheck shell=bash
# Ready: licence active, controller, TMM and dSSM available, Infra programmed
plan && { ok "plan: readiness is checked on install"; return 0; }
for ((i=0; i<60; i++)); do
  lic="$(kubectl -n f5-cne-core get license bnk-license -o jsonpath='{.status.state}' 2>/dev/null || true)"
  c="$(cond -n f5-cne-system cneinstance "$CLUSTER-bnk")"
  st="$(kubectl -n f5-cne-system get cneinstance "$CLUSTER-bnk" -o jsonpath='{.status.state}' 2>/dev/null || true)"
  # dSSM too: the Dynamo stage gates on the CNEInstance, and a dSSM restart left it Available=False
  # while TMM and the controller were fine (e2e run 3).
  if [[ "$lic" == "Active" ]] && { [[ "$st" =~ ^(Ready|Running)$ ]] || { grep -qx F5TmmAvailable=True <<<"$c" && grep -qx CNEControllerAvailable=True <<<"$c"; }; } \
     && { ! grep -q '^DSSMAvailable=' <<<"$c" || grep -qx DSSMAvailable=True <<<"$c"; } \
     && cond -n f5-cne-system infra infra | grep -qx Programmed=True; then
    ok "licence Active, CNEInstance ${st:-available}, Infra Programmed"; return 0; fi
  (( i == 12 )) && source "$ROOT/installer/phases/eks/60-heals.sh"   # one heal pass if it stalls
  sleep 15
done
die "not ready after 15 min: licence=${lic:-?} state=${st:-?} conditions: $(tr '\n' ' ' <<<"$c")"
