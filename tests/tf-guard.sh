#!/usr/bin/env bash
# Refuse a Terraform plan that would cut TMM off its data-path NIC: any delete or replace of the TMM
# ENI or its attachment. Takes a saved plan file (terraform plan -out). Override for a deliberate
# change (e.g. replacing the TMM node) with ALLOW_TMM_DETACH=1.
#   tests/tf-guard.sh <terraform-dir> <planfile>
set -euo pipefail
dir=$1; planfile=$2
hits="$(terraform -chdir="$dir" show -json "$planfile" | jq -r '
  .resource_changes[]? | select(.type=="aws_network_interface_attachment" or (.type=="aws_network_interface" and .name=="tmm"))
  | select(.change.actions | index("delete")) | "\(.address) \(.change.actions | join("+"))"')"
if [[ -n "$hits" ]]; then
  echo "This plan detaches or deletes TMM's data-path NIC (traffic through BNK stops until TMM restarts):"
  sed 's/^/  /' <<<"$hits"
  [[ "${ALLOW_TMM_DETACH:-0}" == 1 ]] && { echo "ALLOW_TMM_DETACH=1: allowed"; exit 0; }
  exit 1
fi
echo "tf-guard: TMM NIC untouched"
