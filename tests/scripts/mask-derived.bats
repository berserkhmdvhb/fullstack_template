#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# mask-derived.sh — masks what is derived from a secret (the project number inside a WIF provider, each
# CIDR). The inputs come only from `secrets.X` expressions, so they are empty when the value is a variable.
# -----------------------------------------------------------------------------

setup() {
  SCRIPT="$(dirname "$BATS_TEST_DIRNAME")/../scripts/ci/mask-derived.sh"
  unset GCP_WIF_PROVIDER DRIFT_WIF_PROVIDER TRUSTED_PROXY_CIDRS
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
