#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# nested-actions-check.bats — scripts/ci/nested-actions-check.sh against fixture action.yml files
# (NESTED_ACTIONS_FIXTURES) in a small scanned tree (NESTED_ACTIONS_ROOT), and against a stub curl.
# No real network is used.
# -----------------------------------------------------------------------------

setup() {
  SCRIPT="$(dirname "$BATS_TEST_DIRNAME")/../scripts/ci/nested-actions-check.sh"
  T="$BATS_TEST_TMPDIR/tree"
  FX="$BATS_TEST_TMPDIR/fx"
  mkdir -p "$T/.github/workflows" "$FX"
  export NESTED_ACTIONS_ROOT="$T" NESTED_ACTIONS_FIXTURES="$FX"
  SHA_A=1111111111111111111111111111111111111111
  SHA_B=2222222222222222222222222222222222222222
}

# uses NAME@SHA: a workflow step that uses it. fixture OWNER/REPO[/SUB] BODY: its action.yml.
uses() { printf '    - uses: %s@%s # v1\n' "$1" "${2:-$SHA_A}" >> "$T/.github/workflows/w.yml"; }
fixture() { mkdir -p "$FX/$1"; printf '%s\n' "$2" > "$FX/$1/action.yml"; }

@test "a nested action that the allow-list covers passes" {
  uses actions/attest-sbom
  fixture actions/attest-sbom $'runs:\n  using: composite\n  steps:\n    - uses: actions/attest@'"$SHA_B"
  fixture actions/attest 'runs: {using: node24, main: index.js}'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"all 1 pinned actions"* ]]
}

@test "a nested action missing from the allow-list fails, naming the wrapper, the action and the fix" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  using: composite\n  steps:\n    - uses: evil/inner@'"$SHA_B"
  fixture evil/inner 'runs: {using: node24, main: index.js}'
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"acme/wrap calls evil/inner"* ]]
  [[ "$output" == *"NESTED_ACTIONS in scripts/github-settings.sh"* ]]
  [[ "$output" == *"--apply"* ]]
}

@test "the second level is followed" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  using: composite\n  steps:\n    - uses: actions/attest@'"$SHA_B"
  fixture actions/attest $'runs:\n  using: composite\n  steps:\n    - uses: deep/er@'"$SHA_B"
  fixture deep/er 'runs: {using: node24, main: index.js}'
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"actions/attest (called by acme/wrap) calls deep/er"* ]]
}

@test "a subpath action is read at its subpath" {
  uses github/codeql-action/init
  fixture github/codeql-action/init $'runs:\n  using: composite\n  steps:\n    - uses: evil/inner@'"$SHA_B"
  fixture evil/inner 'runs: {using: node24, main: index.js}'
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"github/codeql-action/init calls evil/inner"* ]]
}

@test "local and docker:// uses are skipped, and action.yaml is accepted" {
  uses acme/wrap
  mkdir -p "$FX/acme/wrap"
  printf '%s\n' 'runs:' '  steps:' '    - uses: ./.github/actions/local' '    - uses: docker://alpine:3' '    - uses: actions/attest@'"$SHA_B" > "$FX/acme/wrap/action.yaml"
  fixture actions/attest 'runs: {using: node24, main: index.js}'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
}

@test "a pin that cannot be fetched fails closed" {
  uses acme/gone
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no action.yml or action.yaml for acme/gone"* ]]
}

@test "a nested action that cannot be fetched fails closed" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - uses: actions/attest@'"$SHA_B"
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no action.yml or action.yaml for actions/attest"* ]]
}

@test "a tree with no pinned uses is an error, not a pass" {
  printf 'on: push\n' > "$T/.github/workflows/w.yml"
  run "$SCRIPT"
  [ "$status" -eq 1 ]
}

# A stub curl: answers per $CURL_CODE, records argv.
stub_curl() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "curl $*" >> "$CURL_LOG"
while (($#)); do case "$1" in -o) out="$2"; shift ;; -H) hdr="$2"; shift ;; esac; shift; done
[[ -z "${hdr-}" ]] || cat "${hdr#@}" >> "$CURL_LOG"
printf 'runs: {using: node24, main: index.js}\n' > "$out"
printf '%s' "${CURL_CODE:-200}"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH" CURL_LOG="$BATS_TEST_TMPDIR/curl.log"
  unset NESTED_ACTIONS_FIXTURES
}

@test "the token goes in a header file and never in the output or the command line" {
  stub_curl
  uses acme/wrap
  run env GITHUB_TOKEN=ghs_secrettoken123 "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" != *ghs_secrettoken123* ]]
  grep -q 'raw.githubusercontent.com/acme/wrap/1111' "$CURL_LOG"
  grep -q 'Authorization: Bearer ghs_secrettoken123' "$CURL_LOG"
  run grep -E '^curl .*ghs_secrettoken123' "$CURL_LOG"
  [ "$status" -eq 1 ]
}

@test "a server error after the retries fails closed and does not leak the token" {
  stub_curl
  uses acme/wrap
  run env GITHUB_TOKEN=ghs_secrettoken123 CURL_CODE=503 "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"failed (HTTP 503)"* ]]
  [[ "$output" != *ghs_secrettoken123* ]]
}

@test "the real tree is covered by the allow-list when its fetches are served" {
  stub_curl
  unset NESTED_ACTIONS_ROOT
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -c 'raw.githubusercontent.com' "$CURL_LOG"
}
