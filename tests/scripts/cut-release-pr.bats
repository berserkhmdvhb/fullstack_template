#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# cut-release-pr.bats — scripts/release/cut-release-pr.sh against a stub gh.
# -----------------------------------------------------------------------------

setup() {
  SCRIPT="$(dirname "$BATS_TEST_DIRNAME")/../scripts/release/cut-release-pr.sh"
  B="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$B"
  export LOG="$BATS_TEST_TMPDIR/calls.log"
  : > "$LOG"
  cat > "$B/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh $*" >> "$LOG"
case "$*" in
  *"-X PUT"*) exit 0 ;;
  *manifest*)
    [[ -z "${STUB_MANIFEST_ERR-}" ]] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
    printf '%s' '{".":"4.3.0"}' | base64 -w0 ;;
  *CHANGELOG.md*)
    printf '{"sha":"blob123","content":"%s"}' "$(base64 -w0 < "$STUB_CHANGELOG")" ;;
esac
STUB
  chmod +x "$B/gh"
  export PATH="$B:$PATH"
  export GH_TOKEN=t GH_REPO=o/r CUT_DATE=2026-12-05
  export RELEASE_PR='{"number":7,"headBranchName":"release-please--branches--main"}'
  export STUB_CHANGELOG="$BATS_TEST_TMPDIR/CHANGELOG.md"
  unset STUB_MANIFEST_ERR
  export GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary"
  printf '%s\n' '## [Unreleased]' '' '<!-- notes -->' '' '### Added' '' '- thing' '' '## [4.2.0] — 2026-12-04' '' '- old' \
    > "$STUB_CHANGELOG"
}

puts() { grep -c -e "-X PUT" "$LOG" || true; }

@test "a cut PUTs the changelog to the release branch with the message and the blob sha" {
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(puts)" -eq 1 ]
  put="$(grep -e "-X PUT" "$LOG")"
  [[ "$put" == *"repos/o/r/contents/CHANGELOG.md"* ]]
  [[ "$put" == *"message=docs: cut the changelog for 4.3.0"* ]]
  [[ "$put" == *"sha=blob123"* ]]
  [[ "$put" == *"branch=release-please--branches--main"* ]]
  [[ "$put" == *"content="* ]]
  [[ "$output" == *"::notice::"* ]]
  grep -q "Cut the changelog for 4.3.0" "$GITHUB_STEP_SUMMARY"
}

@test "the PUT content is the cut changelog" {
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  content="$(grep -e "-X PUT" "$LOG" | sed -E 's/.* content=([^ ]*) .*/\1/')"
  base64 -d <<<"$content" | grep -qx "## \[4.3.0\] — 2026-12-05"
}

@test "an already cut changelog makes no PUT and succeeds" {
  printf '%s\n' '## [Unreleased]' '' '<!-- notes -->' '' '## [4.3.0] — 2026-12-05' '' '- x' > "$STUB_CHANGELOG"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(puts)" -eq 0 ]
  [[ "$output" == *"::notice::"*"already cut"* ]]
}

@test "an empty [Unreleased] fails with an error and makes no PUT" {
  printf '%s\n' '## [Unreleased]' '' '<!-- notes -->' '' '## [4.2.0] — 2026-12-04' '' '- old' > "$STUB_CHANGELOG"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [ "$(puts)" -eq 0 ]
  [[ "$output" == *"::error::"*"nothing under [Unreleased]"* ]]
  grep -q "Add entries under" "$GITHUB_STEP_SUMMARY"
}

@test "a release PR without headBranchName exits 2" {
  RELEASE_PR='{"number":7}' run bash "$SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"::error::"* ]]
  [ ! -s "$LOG" ]
}

@test "an unreadable manifest fails with no PUT" {
  STUB_MANIFEST_ERR=1 run bash "$SCRIPT"
  [ "$status" -ne 0 ]
  [ "$(puts)" -eq 0 ]
}
