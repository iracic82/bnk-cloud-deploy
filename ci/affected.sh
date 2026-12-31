#!/usr/bin/env bash
# Which cluster files does a change affect? One path per line.
#   ci/affected.sh <base> <head>   |   ci/affected.sh --all
# The engine (installer/, apps/, argocd/, lib/, bin/, releases/tools.yaml) affects every enabled cluster;
# platforms/<p>/ and releases/bnk/<v>.yaml the enabled clusters that use them. A cluster
# file with enabled: false is never deployed by a push (a lab built and destroyed only by e2e.yml).
# Written with if-statements only: under pipefail a false "[[ ]] && echo" at the end of a loop made the
# script exit 1 with nothing printed (deploy runs on 2026-12-28/29 failed in "targets").
set -euo pipefail
cd "$(dirname "$0")/.."
enabled() { [[ "$(yq -r '.enabled // false' "$1")" == "true" ]]; }
clusters() { local f; for f in clusters/*.yaml; do if enabled "$f"; then echo "$f"; fi; done; }
if [[ "${1:-}" == "--all" ]]; then clusters; exit 0; fi
base="${1:?base}"; head="${2:?head}"
if [[ "$base" =~ ^0+$ ]] || ! git cat-file -e "$base^{commit}" 2>/dev/null; then clusters; exit 0; fi
changed="$(git diff --name-only "$base" "$head")"
out=""
if grep -qE '^(installer/|apps/|argocd/|lib/|bin/|releases/tools\.yaml)' <<<"$changed"; then out+="$(clusters)"$'\n'; fi
for f in $(clusters); do
  p="$(yq -r .platform "$f")"; v="$(yq -r .bnk "$f")"
  if grep -qE "^platforms/$p/|^releases/bnk/$v\.yaml$" <<<"$changed"; then out+="$f"$'\n'; fi
done
while read -r c; do
  if [[ -n "$c" && -f "$c" ]] && enabled "$c"; then out+="$c"$'\n'; fi
done < <(grep -E '^clusters/[^/]+\.yaml$' <<<"$changed" || true)
printf '%s' "$out" | sed '/^$/d' | sort -u
