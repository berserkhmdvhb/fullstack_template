#!/usr/bin/env bash
# mask-derived.sh — mask what is derived from a secret, so a log line that holds only a part of it stays hidden.
#
# GitHub masks a secret's whole value, not the pieces of it: the project number inside a Workload Identity
# provider name (projects/<number>/...) and each CIDR of a list would show unmasked when a tool prints just that
# part. For the values that came from SECRETS (the step's env sets each from a bare `secrets.X`, so it is
# empty when the value is a variable and this script does nothing), print `::add-mask::` for the project number
# of GCP_WIF_PROVIDER and DRIFT_WIF_PROVIDER and for each single CIDR of TRUSTED_PROXY_CIDRS.
# It prints nothing but those lines, and never a value before it is masked.
set -Eeuo pipefail

for v in GCP_WIF_PROVIDER DRIFT_WIF_PROVIDER; do
  if [[ "${!v:-}" =~ projects/([0-9]+)/ ]]; then
    echo "::add-mask::${BASH_REMATCH[1]}"
  fi
done
IFS=, read -ra cidrs <<< "${TRUSTED_PROXY_CIDRS:-}"
for c in "${cidrs[@]}"; do
  c="${c//[[:space:]]/}"
  [[ -z "$c" ]] || echo "::add-mask::${c}"
done
