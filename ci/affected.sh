#!/usr/bin/env bash
# Which cluster files does a change affect? One path per line.
#   ci/affected.sh <base> <head>   |   ci/affected.sh --all
# installer/, platforms/<p>/, releases/bnk/<v>.yaml affect the enabled clusters that use them. A cluster
# file with enabled: false is never deployed by a push (a lab built and destroyed only by e2e.yml).
set -euo pipefail
cd "$(dirname "$0")/.."
clusters() { for f in clusters/*.yaml; do [[ "$(yq -r '.enabled // false' "$f")" == "true" ]] && echo "$f"; done; return 0; }
[[ "${1:-}" == "--all" ]] && { clusters; exit 0; }
base="${1:?base}"; head="${2:?head}"
if [[ "$base" =~ ^0+$ ]] || ! git cat-file -e "$base^{commit}" 2>/dev/null; then clusters; exit 0; fi
changed="$(git diff --name-only "$base" "$head")"
{
  grep -qE '^(installer/|releases/tools\.yaml)' <<<"$changed" && clusters
  for f in $(clusters); do
    p="$(yq -r .platform "$f")"; v="$(yq -r .bnk "$f")"
    grep -qE "^platforms/$p/|^releases/bnk/$v\.yaml$" <<<"$changed" && echo "$f"
  done
  # no changed cluster file is normal: under pipefail a grep with no match would fail the script
  { grep -E '^clusters/[^/]+\.yaml$' <<<"$changed" || true; } | while read -r c; do [[ -f "$c" && "$(yq -r '.enabled // false' "$c")" == "true" ]] && echo "$c"; done
  true
} | sort -u
