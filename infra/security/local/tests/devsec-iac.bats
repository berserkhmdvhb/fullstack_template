#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# devsec-iac.bats — unit tests for the IaC misconfiguration scan
# (infra/security/local/scan-iac.sh), the single source shared by the CI
# `checkov` advisory job and `devsec.sh iac`. A stub checkov goes on PATH (via the
# CHECKOV_BIN seam). It parses its arguments the way the real tool does: each `-o`
# format takes the next entry of the comma-separated --output-file-path list, the
# LAST --output-file-path wins, and nothing goes to stdout. CHECKOV_MODE picks the
# JSON the real tool writes: `list` (several frameworks), `object` (one framework),
# `flat` (a scan that found nothing), `none` (no file), `invalid` (not JSON).
# CHECKOV_URIS are the SARIF locations of the failed checks. So the scan logic —
# the single invocation, reading the files from where checkov writes them, counts
# from a list or an object, the SKIPPED / RED / GREEN / ERROR verdicts, the SARIF
# path mapping and fingerprints, and the advisory exit code — is tested without
# installing checkov. Each case runs in its own shell, so no state bleeds (which
# is why a test may export the stub's knobs: shellcheck's SC2030/SC2031 do not apply).
# -----------------------------------------------------------------------------
# shellcheck disable=SC2030,SC2031

setup() {
  SCRIPT="$(dirname "$BATS_TEST_DIRNAME")/scan-iac.sh"
  # Preserve the real PATH (it carries yq, which the script's cfg() reads the pin
  # from) and just prepend the stub dir, so the stub resolves first but
  # yq/jq/python3 are still found.
  BASE_PATH="$PATH"
}

# _stub_checkov EXIT — a stub checkov that behaves like the real one (see the header)
# and exits $1.
_stub_checkov() {
  local bindir="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bindir"
  cat > "$bindir/checkov" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CHECKOV_ARGV"
pwd >> "$CHECKOV_PWD"
fmts=(); paths=(); prev=""
for a in "$@"; do
  case "$prev" in
    -o) fmts+=("$a") ;;
    --output-file-path) IFS=, read -ra paths <<< "$a" ;;   # the last flag wins
  esac
  prev="$a"
done
mode="${CHECKOV_MODE:-list}"
# shellcheck disable=SC2086
sarif="$(jq -nc '$ARGS.positional | {version:"2.1.0",runs:[{tool:{driver:{name:"Checkov",rules:[]}},results:map({ruleId:"CKV_K8S_1",level:"error",message:{text:"m"},locations:[{physicalLocation:{artifactLocation:{uri:.},region:{startLine:3,endLine:9,snippet:{text:"x"}}}}]})}]}' --args ${CHECKOV_URIS:-})"
# shellcheck disable=SC2086
failed="$(jq -nc '$ARGS.positional | map({check_id:"CKV_K8S_1",file_path:("/" + sub("^tmp[^/]*/"; "")),file_line_range:[3,9],resource:("Pod.default." + .)})' --args ${CHECKOV_URIS:-})"
n="$(jq 'length' <<< "$failed")"
case "$mode" in
  list)    json="$(jq -nc --argjson f "$failed" --argjson n "$n" '[{check_type:"kubernetes",results:{failed_checks:$f},summary:{passed:4,failed:$n,skipped:0,parsing_errors:0,resource_count:2}},{check_type:"helm",results:{failed_checks:[]},summary:{passed:6,failed:0,skipped:0,parsing_errors:0,resource_count:3}}]')" ;;
  object)  json="$(jq -nc --argjson f "$failed" --argjson n "$n" '{check_type:"kubernetes",results:{failed_checks:$f},summary:{passed:4,failed:$n,skipped:0,parsing_errors:0,resource_count:2}}')" ;;
  flat)    json='{"passed":0,"failed":0,"skipped":0,"parsing_errors":0,"resource_count":0,"checkov_version":"0.0.0"}' ;;
  invalid) json='this is not json' ;;
  none)    exit "${CHECKOV_EXIT:-0}" ;;
esac
for i in "${!fmts[@]}"; do
  [ -n "${paths[$i]:-}" ] || continue
  case "${fmts[$i]}" in
    sarif) printf '%s' "$sarif" > "${paths[$i]}" ;;
    json)  printf '%s' "$json" > "${paths[$i]}" ;;
  esac
done
exit "${CHECKOV_EXIT:-0}"
EOF
  chmod +x "$bindir/checkov"
  export CHECKOV_BIN="$bindir/checkov"
  export CHECKOV_EXIT="${1:-0}"          # the finding path: _stub_checkov 1 makes the pass exit 1
  export CHECKOV_ARGV="$BATS_TEST_TMPDIR/checkov.argv"; : > "$CHECKOV_ARGV"
  export CHECKOV_PWD="$BATS_TEST_TMPDIR/checkov.pwd"; : > "$CHECKOV_PWD"
  export PATH="$bindir:$BASE_PATH"
}

# _stub_install_fail — simulate "checkov absent AND its pip install fails": point
# CHECKOV_BIN at a path that does not exist (so `command -v` misses even if a real
# checkov is on the host PATH) and put a stub `pip` that exits 1 on PATH. The
# advisory script must then degrade to an honest SKIPPED verdict — never hard-die
# (trap_err) and never falsely report a clean pass.
_stub_install_fail() {
  local bindir="$BATS_TEST_TMPDIR/noinstall"
  mkdir -p "$bindir"
  cat > "$bindir/pip" <<'EOF'
#!/usr/bin/env bash
echo "fake: cannot install checkov" >&2
exit 1
EOF
  chmod +x "$bindir/pip"
  export CHECKOV_BIN="$bindir/checkov-absent"
  # Prepend the stub bin so the script's `pip install` resolves the failing stub.
  export PATH="$bindir:$BASE_PATH"
}

# _stub_pip EXIT — a stub `pip` that records its argv (so a test can assert which
# install flags scan-iac.sh chose) and exits ${PIP_EXIT:-0}. CHECKOV_BIN is left
# pointing at a path that does not exist, so after the (stubbed) install the tool
# is still "absent" and the script degrades to SKIPPED — these cases exercise the
# install *branch* selection (wheels-only vs source build), not a successful scan.
_stub_pip() {
  local bindir="$BATS_TEST_TMPDIR/pipbin"
  mkdir -p "$bindir"
  cat > "$bindir/pip" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$PIP_ARGV"
exit "${PIP_EXIT:-0}"
EOF
  chmod +x "$bindir/pip"
  export CHECKOV_BIN="$bindir/checkov-absent"
  export PIP_ARGV="$BATS_TEST_TMPDIR/pip.argv"; : > "$PIP_ARGV"
  export PATH="$bindir:$BASE_PATH"
}

# _stub_rust — point the CARGO_BIN seam at a no-op stub (deterministic even on a
# host with a real cargo on PATH), prepended so it composes with a prior _stub_pip,
# so scan-iac.sh's "Rust toolchain present" check is true and it takes the
# source-build branch instead of the wheels-only one.
_stub_rust() {
  local bindir="$BATS_TEST_TMPDIR/rustbin"
  mkdir -p "$bindir"
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$bindir/cargo"
  chmod +x "$bindir/cargo"
  export CARGO_BIN="$bindir/cargo"
  export PATH="$bindir:$BASE_PATH"
}

# _repo — a fixture repo root WITH an IaC surface the stub Checkov reports one
# resource for (a Helm Chart.yaml, which the has_iac detection accepts).
_repo() {
  local root="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$root" "$BATS_TEST_TMPDIR/out"
  {
    printf '%s\n' "apiVersion: v2"
    printf '%s\n' "name: your-service-name"
    printf '%s\n' "version: 0.1.0"
  } > "$root/Chart.yaml"
  mkdir -p "$root/charts/c/templates" "$root/deploy"
  printf '%s\n' "kind: Pod" > "$root/charts/c/templates/a.yaml"
  printf '%s\n' "kind: Pod" > "$root/deploy/x.yaml"
  printf '%s' "$root"
}

# _repo_none — a fixture repo root with NO IaC/Helm/K8s manifest (the bare-template
# case): only a README, so input enumeration finds nothing.
_repo_none() {
  local root="$BATS_TEST_TMPDIR/repo-none"
  mkdir -p "$root" "$BATS_TEST_TMPDIR/out"
  printf '%s\n' "just a readme" > "$root/README.md"
  printf '%s' "$root"
}

# _status — the verdict in the report.
_status() { yq -r '.status' "$SEC_OUTPUT_DIR/iac/report.json"; }

@test "one invocation, all four frameworks, the files where checkov writes them, a short summary instead of the JSON, GREEN" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  # exactly one scan, run inside the repo root over its tree (relative paths in the SARIF).
  [ "$(grep -c . "$CHECKOV_ARGV")" -eq 1 ]
  [ "$(<"$CHECKOV_PWD")" = "$(cd "$root" && pwd)" ]
  grep -qF -- '-d .' "$CHECKOV_ARGV"
  for fw in terraform cloudformation kubernetes helm; do grep -qF "$fw" "$CHECKOV_ARGV"; done
  # one --output-file-path with the two files as a comma-separated list, one per -o format.
  [ "$(grep -o -- '--output-file-path' "$CHECKOV_ARGV" | wc -l)" -eq 1 ]
  grep -qF -- "-o sarif -o json --output-file-path $SEC_OUTPUT_DIR/iac/iac.sarif.json,$SEC_OUTPUT_DIR/iac/checkov.json" "$CHECKOV_ARGV"
  # the skip patterns are anchored: a bare `.git` also matches a checkout path such as /work/my-github-repo.
  grep -qF -- '--skip-path /node_modules$' "$CHECKOV_ARGV"
  grep -qF -- '--skip-path /\.git$' "$CHECKOV_ARGV"
  [ -s "$SEC_OUTPUT_DIR/iac/iac.sarif.json" ]
  [ -s "$SEC_OUTPUT_DIR/iac/checkov.json" ]
  [ "$(yq -r '.version' "$SEC_OUTPUT_DIR/iac/iac.sarif")" = "2.1.0" ]
  [ "$(_status)" = "GREEN" ]
  [ "$(yq -r '.resources_scanned' "$SEC_OUTPUT_DIR/iac/report.json")" -eq 5 ]   # 2 + 3, summed over the list
  [[ "$output" == *"iac-scan clean"* ]]
  [[ "$output" != *'"check_type"'* ]]                                           # not the whole JSON
}

@test "a finding (list JSON, checkov exits 1) is RED, written to the reports, exit 0 — advisory, not a gate" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 1
  export CHECKOV_URIS="deploy/x.yaml charts/c/templates/a.yaml"
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(_status)" = "RED" ]
  [ "$(yq -r '.resources_scanned' "$SEC_OUTPUT_DIR/iac/report.json")" -eq 5 ]
  [ "$(yq -r '.failed' "$SEC_OUTPUT_DIR/iac/report.json")" -eq 2 ]
  [ "$(jq '[.runs[].results[]] | length' "$SEC_OUTPUT_DIR/iac/iac.sarif")" -eq 2 ]
  [[ "$output" == *"advisory"* ]]
}

@test "a finding (object JSON, one framework) is RED too" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 1
  export CHECKOV_MODE=object CHECKOV_URIS="deploy/x.yaml"
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(_status)" = "RED" ]
  [ "$(yq -r '.resources_scanned' "$SEC_OUTPUT_DIR/iac/report.json")" -eq 2 ]
  [ "$(yq -r '.failed' "$SEC_OUTPUT_DIR/iac/report.json")" -eq 1 ]
}

@test "object JSON, nothing failed, exit 0 is GREEN" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  export CHECKOV_MODE=object
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(_status)" = "GREEN" ]
}

@test "no IaC present degrades to an honest SKIPPED verdict — exits 0, no hard-die, no false clean" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  root="$(_repo_none)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(_status)" = "SKIPPED" ]
  [[ "$output" == *"SKIPPED"* ]]
  # a skip still writes the empty Merged SARIF, so the code scanning upload has a file in CI
  [ -s "$SEC_OUTPUT_DIR/iac/iac.sarif" ]
  [ "$(yq -r '.version' "$SEC_OUTPUT_DIR/iac/iac.sarif")" = "2.1.0" ]
  # checkov was never invoked (nothing to scan) — the stub's argv log stays empty.
  [ ! -s "$CHECKOV_ARGV" ]
}

@test "checkov ran and found 0 resources (the empty flat JSON) is SKIPPED — nothing to scan, exit 0, not a false GREEN" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  export CHECKOV_MODE=flat
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(_status)" = "SKIPPED" ]
  [ "$(yq -r '.resources_scanned' "$SEC_OUTPUT_DIR/iac/report.json")" = "0" ]
  [[ "$output" == *"nothing to scan"* ]]
  [[ "$output" != *"ERROR @"* ]]
}

@test "checkov ran but left no result file is a tool error: status ERROR, exit 1 (the convention of the DAST wrapper and security.yml)" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  export CHECKOV_MODE=none
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 1 ]
  [ "$(_status)" = "ERROR" ]
  [[ "$output" == *"tool error"* ]]
}

@test "invalid JSON is a tool error: status ERROR, exit 1" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  export CHECKOV_MODE=invalid
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 1 ]
  [ "$(_status)" = "ERROR" ]
}

@test "a crash (exit 139, no files) is a tool error: status ERROR, exit 1" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 139
  export CHECKOV_MODE=none
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 1 ]
  [ "$(_status)" = "ERROR" ]
  [[ "$output" == *"exit 139"* ]]
}

@test "a crash that left a result behind (exit 139 with readable JSON) is still a tool error" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 139
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 1 ]
  [ "$(_status)" = "ERROR" ]
}

@test "SARIF locations are repository-relative file paths: absolute and temp-dir prefixes are mapped, the unmappable are dropped and counted" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 1
  root="$(_repo)"
  export CHECKOV_URIS="deploy/x.yaml tmpAb12/charts/c/templates/a.yaml /srv/build/r/deploy/x.yaml tmpZz/nowhere/gone.yaml file:///etc/passwd ../outside.yaml"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  sarif="$SEC_OUTPUT_DIR/iac/iac.sarif"
  [ "$(jq '[.runs[].results[]] | length' "$sarif")" -eq 3 ]
  # every uri: relative, no scheme, a real file in the repository
  while IFS= read -r u; do
    [[ "$u" != /* && "$u" != *://* && "$u" != *..* ]]
    [ -f "$root/$u" ]
  done < <(jq -r '.runs[].results[].locations[].physicalLocation.artifactLocation.uri' "$sarif")
  [ "$(yq -r '.dropped_results' "$SEC_OUTPUT_DIR/iac/report.json")" -eq 3 ]
  [[ "$output" == *"dropped 3"* ]]                                  # logged, never silent
}

@test "every kept result has a stable fingerprint: the same across runs, different per resource" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 1
  root="$(_repo)"
  export CHECKOV_URIS="deploy/x.yaml charts/c/templates/a.yaml"
  bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root" >/dev/null 2>&1
  first="$(jq -c '[.runs[].results[].partialFingerprints]' "$SEC_OUTPUT_DIR/iac/iac.sarif")"
  bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root" >/dev/null 2>&1
  [ "$first" = "$(jq -c '[.runs[].results[].partialFingerprints]' "$SEC_OUTPUT_DIR/iac/iac.sarif")" ]
  [ "$(jq '[.runs[].results[] | select(.partialFingerprints | length == 1)] | length' "$SEC_OUTPUT_DIR/iac/iac.sarif")" -eq 2 ]
  [ "$(jq '[.runs[].results[].partialFingerprints[]] | unique | length' "$SEC_OUTPUT_DIR/iac/iac.sarif")" -eq 2 ]
}

@test "tool unavailable (pip install fails) degrades to an honest SKIPPED verdict — exits 0, no hard-die, no false clean" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_install_fail
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]                                            # advisory: never gates
  [ "$(yq -r '.status' "$SEC_OUTPUT_DIR/iac/report.json")" = "SKIPPED" ]
  [[ "$output" == *"SKIPPED"* ]]
  [[ "$output" != *"ERROR @"* ]]                                 # did not hard-die via trap_err
}

@test "with a Rust toolchain present, installs checkov allowing a source build (pip WITHOUT --only-binary)" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_pip 0
  _stub_rust
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(yq -r '.status' "$SEC_OUTPUT_DIR/iac/report.json")" = "SKIPPED" ]
  [[ "$output" != *"ERROR @"* ]]
  # source-build branch: the recorded pip argv must NOT carry the wheels-only flag.
  [[ "$(<"$PIP_ARGV")" != *"--only-binary"* ]]
}

@test "without a Rust toolchain, installs checkov wheels-only (pip WITH --only-binary=:all:) — skips the doomed source compile" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_pip 0
  # Force the wheels-only branch deterministically, even on a host with a real
  # cargo/rustc on PATH: point the seams at paths that do not exist.
  export CARGO_BIN="$BATS_TEST_TMPDIR/no-cargo"
  export RUSTC_BIN="$BATS_TEST_TMPDIR/no-rustc"
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(yq -r '.status' "$SEC_OUTPUT_DIR/iac/report.json")" = "SKIPPED" ]
  [[ "$output" != *"ERROR @"* ]]
  # wheels-only branch: the recorded pip argv carries the flag that avoids building
  # rustworkx from source (needs Rust) when no wheel matches this Python.
  grep -qF -- '--only-binary=:all:' "$PIP_ARGV"
}
