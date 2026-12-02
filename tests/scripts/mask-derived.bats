#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# mask-derived.sh — masks what is derived from a secret (the project number inside a WIF provider, each
# CIDR). The inputs come only from `secrets.X` expressions, so they are empty when the value is a variable.
# -----------------------------------------------------------------------------

setup() {
  SCRIPT="$(dirname "$BATS_TEST_DIRNAME")/../scripts/ci/mask-derived.sh"
  unset GCP_WIF_PROVIDER DRIFT_WIF_PROVIDER TRUSTED_PROXY_CIDRS GCP_DEPLOYER_SA DRIFT_SA GCP_PROJECT_ID
}

@test "nothing set: prints nothing" {
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "the project number of a WIF provider is masked, and only it" {
  GCP_WIF_PROVIDER="projects/123456789012/locations/global/workloadIdentityPools/pool/providers/prov" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = "::add-mask::123456789012" ]
}

@test "the full provider URL form and the drift provider are masked too" {
  GCP_WIF_PROVIDER="//iam.googleapis.com/projects/111111111111/locations/global/workloadIdentityPools/p/providers/q" \
    DRIFT_WIF_PROVIDER="projects/222222222222/locations/global/workloadIdentityPools/p/providers/q" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = $'::add-mask::111111111111\n::add-mask::222222222222' ]
}

@test "each CIDR of the list is masked on its own" {
  TRUSTED_PROXY_CIDRS="10.0.0.0/8, 192.0.2.0/24 ,fd00::/8,," run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = $'::add-mask::10.0.0.0/8\n::add-mask::192.0.2.0/24\n::add-mask::fd00::/8' ]
}

@test "a provider without a project number masks nothing and prints nothing else" {
  GCP_WIF_PROVIDER="not-a-provider-name" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "the script reads no other input and prints no value outside an add-mask line" {
  GCP_WIF_PROVIDER="projects/123456789012/locations/global/workloadIdentityPools/pool/providers/prov" \
    TRUSTED_PROXY_CIDRS=10.0.0.0/8 run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  while IFS= read -r line; do [[ "$line" == ::add-mask::* ]]; done <<<"$output"
  [[ "$output" != *"workloadIdentityPools"* ]]
}

@test "every line of a multi-line list is masked, not only the first" {
  TRUSTED_PROXY_CIDRS=$'10.0.0.0/8\n192.0.2.0/24,198.51.100.0/24\r\n  fd00::/8  ' run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = $'::add-mask::10.0.0.0/8\n::add-mask::192.0.2.0/24\n::add-mask::198.51.100.0/24\n::add-mask::fd00::/8' ]
}

@test "a bare address and a CIDR with host bits are masked raw and in network form" {
  TRUSTED_PROXY_CIDRS="10.0.0.1,10.1.2.3/8" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = $'::add-mask::10.0.0.1\n::add-mask::10.0.0.1/32\n::add-mask::10.1.2.3/8\n::add-mask::10.0.0.0/8' ]
}

@test "an item that is not a CIDR is not masked" {
  TRUSTED_PROXY_CIDRS="abc,10.0.0.0/8,not a cidr" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = "::add-mask::10.0.0.0/8" ]
}

@test "no mask is shorter than 5 characters" {
  TRUSTED_PROXY_CIDRS="::/0,1::/8,::1" GCP_WIF_PROVIDER="projects/1234/locations/global/x" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  while IFS= read -r line; do [ "${#line}" -ge 17 ]; done <<<"$output"
  [[ "$output" != *"::add-mask::::/0"$'\n'* && "$output" != *"::add-mask::1234" ]]
}

@test "without python3 a CIDR list is refused rather than left unmasked" {
  mkdir -p "$BATS_TEST_TMPDIR/nopy"
  ln -s "$(command -v bash)" "$BATS_TEST_TMPDIR/nopy/bash"
  TRUSTED_PROXY_CIDRS=10.0.0.0/8 PATH="$BATS_TEST_TMPDIR/nopy" run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"python3"* && "$output" != *"10.0.0.0"* ]]
}

@test "the project id of a secret service account is masked when the project id is no secret" {
  GCP_DEPLOYER_SA="gh-deployer-dev@my-project-1.iam.gserviceaccount.com" DRIFT_SA="gh-drift-dev@other-proj-2.iam.gserviceaccount.com" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = $'::add-mask::my-project-1\n::add-mask::other-proj-2' ]
}

@test "the project id is not masked a second time when the project id is itself a secret" {
  GCP_PROJECT_ID=my-project-1 GCP_DEPLOYER_SA="gh-deployer-dev@my-project-1.iam.gserviceaccount.com" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a python3 that fails fails the step instead of masking nothing" {
  mkdir -p "$BATS_TEST_TMPDIR/badpy"
  ln -s "$(command -v bash)" "$BATS_TEST_TMPDIR/badpy/bash"
  printf '#!/bin/sh\nexit 3\n' > "$BATS_TEST_TMPDIR/badpy/python3"
  chmod +x "$BATS_TEST_TMPDIR/badpy/python3"
  TRUSTED_PROXY_CIDRS=10.0.0.0/8 PATH="$BATS_TEST_TMPDIR/badpy" run bash "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" != *"10.0.0.0"* ]]
}

@test "the deployer account's project is skipped only when it equals the project id secret" {
  GCP_PROJECT_ID=another-project GCP_DEPLOYER_SA="gh-deployer-dev@my-project-1.iam.gserviceaccount.com" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = "::add-mask::my-project-1" ]
  GCP_PROJECT_ID=my-project-1 GCP_DEPLOYER_SA="gh-deployer-dev@my-project-1.iam.gserviceaccount.com" run bash "$SCRIPT"
  [ -z "$output" ]
}
