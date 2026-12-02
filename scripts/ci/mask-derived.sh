#!/usr/bin/env bash
# mask-derived.sh — mask what is derived from a secret, so a log line that holds only a part of it stays hidden.
#
# GitHub masks a secret's whole value, not the pieces of it: the project number inside a Workload Identity
# provider name (projects/<number>/...), the project id inside a service account (name@<project>.iam...) and each
# CIDR of a list would show unmasked when a tool prints just that part. For the values that came from SECRETS
# (the step's env sets each from a bare `secrets.X`, so it is empty when the value is a variable and this script
# does nothing), print `::add-mask::` for the project number of GCP_WIF_PROVIDER and DRIFT_WIF_PROVIDER, for the
# project id of GCP_DEPLOYER_SA and DRIFT_SA (only when GCP_PROJECT_ID is not itself a secret: it is masked then),
# and for every item of TRUSTED_PROXY_CIDRS (items split on commas and on every line), as written and in network
# form (a bare address gets its /32 or /128). An item that is not an IP network is skipped. Nothing shorter than
# 5 characters is masked, since a short mask would hide every occurrence of itself in the logs.
# It prints nothing but those lines, and never a value before it is masked.
set -Eeuo pipefail

emit() { (( ${#1} < 5 )) || echo "::add-mask::$1"; }

for v in GCP_WIF_PROVIDER DRIFT_WIF_PROVIDER; do
  if [[ "${!v:-}" =~ projects/([0-9]+)/ ]]; then
    emit "${BASH_REMATCH[1]}"
  fi
done
if [[ -z "${GCP_PROJECT_ID:-}" ]]; then
  for v in GCP_DEPLOYER_SA DRIFT_SA; do
    if [[ "${!v:-}" =~ @([a-z][-a-z0-9.:]*[a-z0-9])\.iam\.gserviceaccount\.com ]]; then
      emit "${BASH_REMATCH[1]}"
    fi
  done
fi
if [[ -n "${TRUSTED_PROXY_CIDRS:-}" ]]; then
  command -v python3 > /dev/null || {
    echo "::error::TRUSTED_PROXY_CIDRS cannot be masked: python3 is not installed here" >&2
    exit 1
  }
  while IFS= read -r item; do
    emit "$item"
  done < <(python3 -I -c '
import ipaddress, os, re
seen = set()
for raw in re.split(r"[,\r\n]+", os.environ["TRUSTED_PROXY_CIDRS"]):
    raw = raw.strip()
    try:
        net = ipaddress.ip_network(raw, strict=False)
    except ValueError:
        continue
    for item in (raw, str(net)):
        if item not in seen:
            seen.add(item)
            print(item)
')
fi
