#!/usr/bin/env bash
# Install or converge BNK on a cloud cluster described by clusters/<name>.yaml.
#
#   installer/install.sh --cluster clusters/bnk-eks-lab.yaml            install / converge
#   installer/install.sh --cluster clusters/bnk-eks-lab.yaml --plan     server-side dry run
#   installer/install.sh --cluster clusters/bnk-eks-lab.yaml --phase 60 one phase (e.g. the heals)
#   installer/install.sh --list-phases --cluster ...
#
# Versions: the cluster file names a release (bnk: 2.4.3) and releases/bnk/2.4.3.yaml holds every
# component version, generated from F5's manifest. Nothing is pinned in this code.
# Secrets come from the environment only: FAR_PULL_JSON (path), BNK_LICENSE_JWT or BNK_LICENSE_FILE.
# AWS: ambient credentials (GitHub OIDC, IRSA in the Argo CD hook Job, or an exported SSO session).
set -Eeuo pipefail
# No phase may die silently: name the file, line and command that failed.
trap 'printf "  ✗ failed: %s:%s: %s\n" "${BASH_SOURCE[0]#"$ROOT"/}" "$LINENO" "$BASH_COMMAND" >&2' ERR
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLUSTER_FILE=""; ONLY=""; DRY_RUN=0; LIST=0
while [[ $# -gt 0 ]]; do case "$1" in
  --cluster) CLUSTER_FILE=$2; shift 2;; --phase) ONLY=$2; shift 2;;
  --plan|--dry-run) DRY_RUN=1; shift;; --list-phases) LIST=1; shift;;
  -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0;; *) echo "unknown flag $1"; exit 2;; esac; done
[[ -f "$CLUSTER_FILE" ]] || { echo "--cluster <clusters/name.yaml> is required"; exit 2; }
export DRY_RUN CLUSTER_FILE ROOT
# shellcheck source=lib/common.sh
source "$ROOT/installer/lib/common.sh"
# A failed install leaves its evidence in the log: in CI the cluster (and its control-plane logs) is
# destroyed minutes later, so this is the only record of why (e2e run 10: GatewayClass not Accepted).
trap 'rc=$?; if (( rc != 0 )) && ! plan && [[ "$LIST" != 1 ]]; then diagnose || true; fi' EXIT

PLATFORM="$(cl .platform)"; CLUSTER="$(cl .name)"; BNK_VERSION="$(cl .bnk)"
RELEASE_FILE="$ROOT/releases/bnk/$BNK_VERSION.yaml"
[[ -f "$RELEASE_FILE" ]] || die "no release file for BNK $BNK_VERSION (run scripts/release-scan.sh $BNK_VERSION)"
PHASE_DIR="$ROOT/installer/phases/$PLATFORM"
[[ -d "$PHASE_DIR" ]] || die "platform '$PLATFORM' is not supported (no $PHASE_DIR)"
export CLUSTER PLATFORM BNK_VERSION RELEASE_FILE MANIFEST_VERSION
MANIFEST_VERSION="$(rel .manifest.manifestVersion)"

mapfile -t PHASES < <(find "$PHASE_DIR" -maxdepth 1 -name '[0-9][0-9]-*.sh' -printf '%f\n' | sort)
if [[ "$LIST" == "1" ]]; then for p in "${PHASES[@]}"; do printf '%-20s %s\n' "${p%.sh}" "$(sed -n '2s/^# //p' "$PHASE_DIR/$p")"; done; exit 0; fi

echo "BNK $BNK_VERSION on $PLATFORM cluster $CLUSTER  ($([[ $DRY_RUN == 1 ]] && echo plan || echo install))"
for p in "${PHASES[@]}"; do
  id="${p%%-*}"
  [[ -n "$ONLY" && "$ONLY" != "$id" && "$ONLY" != "${p%.sh}" ]] && continue
  echo "▸ ${p%.sh}: $(sed -n '2s/^# //p' "$PHASE_DIR/$p")"
  # shellcheck disable=SC1090
  source "$PHASE_DIR/$p"
done
echo "done"
