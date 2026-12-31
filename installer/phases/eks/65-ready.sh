# shellcheck shell=bash
# Ready: bnk_ready in common.sh (licence, controller, TMM, dSSM, Infra), the same test later stages use
plan && { ok "plan: readiness is checked on install"; return 0; }
for ((i=0; i<60; i++)); do
  if bnk_ready "$CLUSTER"; then ok "BNK ready: $BNK_READY_SEEN"; return 0; fi
  (( i == 12 )) && source "$ROOT/installer/phases/eks/60-heals.sh"   # one heal pass if it stalls
  sleep 15
done
die "not ready after 15 min: $BNK_READY_SEEN"
