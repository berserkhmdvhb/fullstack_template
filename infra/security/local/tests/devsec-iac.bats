#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# devsec-iac.bats — unit tests for the IaC misconfiguration scan
# (infra/security/local/scan-iac.sh), the single source shared by the CI `checkov`
# advisory leg and `devsec.sh iac`. A stub checkov goes on PATH (via the CHECKOV_BIN
# seam). It parses its arguments the way the real tool does: each `-o` format takes
# the next entry of the comma-separated --output-file-path list, the LAST
# --output-file-path wins, ONE path is a directory (results_<format>.<ext> inside it),
# and nothing goes to stdout. CHECKOV_MODE picks the JSON the real tool writes: `list`
# (several frameworks), `object` (one framework), `flat` (a scan that found nothing),
# `none` (no file), `invalid`, `empty` ({}), `newline`. CHECKOV_URIS / CHECKOV_HELM_URIS /
# CHECKOV_SUPPRESSED are the SARIF locations of the failed, chart and suppressed
# results ("uri" or "uri|resource"). A stub helm answers `version --short`. So the scan
# logic — the single invocation, the files where checkov writes them, counts from a list
# or an object, the verdicts (SKIPPED / RED / GREEN / ERROR), which SARIF is uploaded,
# the path mapping, the chart grouping, the Helm 3 selection, the exclusions and the
# advisory exit code — is tested without installing checkov. Each case runs in its own
# shell, so no state bleeds (which is why a test may export the stub's knobs:
# the SC2030 and SC2031 warnings do not apply).
# -----------------------------------------------------------------------------
# shellcheck disable=SC2030,SC2031

setup() {
  SCRIPT="$(dirname "$BATS_TEST_DIRNAME")/scan-iac.sh"
  # Preserve the real PATH (it carries yq, which the script's cfg() reads the pin
  # from) and just prepend the stub dir, so the stub resolves first but
  # yq/jq/python3 are still found.
  BASE_PATH="$PATH"
}

# _stub_helm VERSION [NAME] — a stub helm that answers `version --short` with VERSION
# (an empty VERSION: a helm that fails). NAME is helm (default) or helm3.
_stub_helm() {
  local bindir="$BATS_TEST_TMPDIR/helmbin" name="${2:-helm}"
  mkdir -p "$bindir"
  if [ -n "$1" ]; then
    # shellcheck disable=SC2016
    printf '#!/usr/bin/env bash\n[ "$1" = version ] && echo "%s+gabcdef" && exit 0\nexit 1\n' "$1" > "$bindir/$name"
  else
    printf '#!/usr/bin/env bash\nexit 1\n' > "$bindir/$name"
  fi
  chmod +x "$bindir/$name"
  export PATH="$bindir:$PATH"
}

# _stub_checkov EXIT — a stub checkov that behaves like the real one (see the header)
# and exits $1. It also leaves a v3 `helm` (and a failing `helm3`) on PATH; a test that
# needs another helm calls _stub_helm after it.
_stub_checkov() {
  local bindir="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bindir"
  cat > "$bindir/checkov" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CHECKOV_ARGV"
pwd >> "$CHECKOV_PWD"
{ command -v helm; helm version --short; } >> "$CHECKOV_HELM_SEEN" 2>&1 || true
fmts=(); paths=(); prev=""
for a in "$@"; do
  case "$prev" in
    -o) fmts+=("$a") ;;
    --output-file-path) IFS=, read -ra paths <<< "$a" ;;   # the last flag wins
  esac
  prev="$a"
done
mode="${CHECKOV_MODE:-list}"
# Entries are "uri" or "uri|resource"; k = kubernetes failures, h = helm failures, s = suppressed.
entries="$(jq -nc --arg k "${CHECKOV_URIS:-}" --arg h "${CHECKOV_HELM_URIS:-}" --arg s "${CHECKOV_SUPPRESSED:-}" '
  def parse($str; $kind): ($str | split(" ") | map(select(length > 0)) | to_entries
    | map(.key as $i | (.value | split("|")) as $p | {uri: $p[0], res: ($p[1] // ("Pod.default." + $p[0])), kind: $kind, start: (3 + $i * 10)}));
  parse($k; "k") + parse($h; "h") + parse($s; "s")')"
sarif="$(jq -nc --argjson e "$entries" '{version:"2.1.0",runs:[{tool:{driver:{name:"Checkov",rules:[]}},results:($e | map(
  {ruleId:"CKV_K8S_1",level:"error",message:{text:"m"},locations:[{physicalLocation:{artifactLocation:{uri:.uri},region:{startLine:.start,endLine:(.start + 6),snippet:{text:"x"}}}}]}
  + (if .kind == "s" then {suppressions:[{kind:"inSource",justification:"skipped"}]} else {} end)))}]}')"
failed="$(jq -nc --argjson e "$entries" '$e | map(select(.kind != "s") | {kind, check_id:"CKV_K8S_1",file_path:("/" + (.uri | sub("^tmp[^/]*/"; "") | gsub("%20"; " "))),file_line_range:[.start,(.start + 6)],resource:.res})')"
parse="${CHECKOV_PARSE:-0}"
# CHECKOV_HELM_DIRS: the chart directories the helm framework left records for ("." = any record)
passed="$(jq -nc --arg d "${CHECKOV_HELM_DIRS:-.}" '$d | split(" ") | map(select(length > 0) | {check_id:"CKV_K8S_2",file_path:(if . == "." then "/templates/p.yaml" else "/" + . + "/templates/p.yaml" end)})')"
entry() { # kind check_type resources
  jq -nc --argjson f "$failed" --argjson ps "$passed" --arg k "$1" --arg t "$2" --argjson r "$3" --argjson p "$parse" \
    '($f | map(select(.kind == $k))) as $x | {check_type:$t,results:{passed_checks:(if $k == "h" then $ps else [] end),failed_checks:$x},summary:{passed:4,failed:($x | length),skipped:0,parsing_errors:$p,resource_count:$r}}'
}
case "$mode" in
  list)    json="$( { entry k kubernetes 2; [ -n "${CHECKOV_NO_HELM:-}" ] || entry h helm 3; } | jq -sc .)" ;;
  object)  json="$(entry k kubernetes 2)" ;;
  flat)    json="{\"passed\":0,\"failed\":0,\"skipped\":0,\"parsing_errors\":$parse,\"resource_count\":0,\"checkov_version\":\"0.0.0\"}" ;;
  empty)   json='{}' ;;
  newline) json='' ;;
  invalid) json='this is not json' ;;
  none)    exit "${CHECKOV_EXIT:-0}" ;;
esac
write() { # format content path
  case "$CHECKOV_SARIF:$1" in
    missing:sarif) return 0 ;;
    invalid:sarif) set -- "$1" 'garbage' "$3" ;;
    empty:sarif) set -- "$1" '{"version":"2.1.0","runs":[{"results":[]}]}' "$3" ;;
    noruns:sarif) set -- "$1" '{"version":"2.1.0","runs":[]}' "$3" ;;
  esac
  printf '%s\n' "$2" > "$3"
}
if [ "${#paths[@]}" -eq 1 ]; then
  # one path is a DIRECTORY for the real tool: it writes results_<format>.<ext> inside it
  mkdir -p "${paths[0]}"
  for f in "${fmts[@]}"; do
    case "$f" in sarif) write sarif "$sarif" "${paths[0]}/results_sarif.sarif" ;; json) write json "$json" "${paths[0]}/results_json.json" ;; esac
  done
else
  for i in "${!fmts[@]}"; do
    [ -n "${paths[$i]:-}" ] || continue
    case "${fmts[$i]}" in sarif) write sarif "$sarif" "${paths[$i]}" ;; json) write json "$json" "${paths[$i]}" ;; esac
  done
fi
exit "${CHECKOV_EXIT:-0}"
EOF
  chmod +x "$bindir/checkov"
  export CHECKOV_BIN="$bindir/checkov"
  export CHECKOV_SARIF=ok
  export TOOLS_DIR="$BATS_TEST_TMPDIR/tools"    # no pinned helm3 of the host sneaks in
  export CHECKOV_EXIT="${1:-0}"          # the finding path: _stub_checkov 1 makes the pass exit 1
  export CHECKOV_ARGV="$BATS_TEST_TMPDIR/checkov.argv"; : > "$CHECKOV_ARGV"
  export CHECKOV_PWD="$BATS_TEST_TMPDIR/checkov.pwd"; : > "$CHECKOV_PWD"
  export CHECKOV_HELM_SEEN="$BATS_TEST_TMPDIR/checkov.helm"; : > "$CHECKOV_HELM_SEEN"
  export PATH="$bindir:$BASE_PATH"
  _stub_helm ""  helm3
  _stub_helm v3.22.1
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

# _repo — a fixture repo root WITH an IaC surface (a Helm Chart.yaml, chart templates and
# raw manifests, among them names with a space, symbols and a non-ASCII letter).
_repo() {
  local root="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$root" "$BATS_TEST_TMPDIR/out"
  printf '%s\n' "apiVersion: v2" "name: your-service-name" "version: 0.1.0" > "$root/Chart.yaml"
  mkdir -p "$root/charts/c/templates" "$root/deploy"
  printf '%s\n' "kind: Pod" > "$root/charts/c/templates/a.yaml"
  printf '%s\n' "kind: Pod" > "$root/charts/c/templates/b.yaml"
  local f
  for f in x.yaml "my pod.yaml" "a@b+c(1)[2].yaml" "é.yaml"; do printf '%s\n' "kind: Pod" > "$root/deploy/$f"; done
  printf '%s' "$root"
}

# _repo_raw — the same without a chart (no Helm needed).
_repo_raw() {
  local root
  root="$(_repo)"
  rm -f "$root/Chart.yaml"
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

# _nomatch PATTERN — stdin has no line matching the extended regex (a bare `!` never fails a bats test).
_nomatch() { ! grep -Eq -- "$1"; }

# _status — the verdict in the report; _runs — how many SARIF runs the upload would carry.
_status() { yq -r '.status' "$SEC_OUTPUT_DIR/iac/report.json"; }
_runs() { jq '.runs | length' "$SEC_OUTPUT_DIR/iac/iac.sarif"; }
_results() { jq '[.runs[].results[]] | length' "$SEC_OUTPUT_DIR/iac/iac.sarif"; }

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
  [ -f "$SEC_OUTPUT_DIR/iac/iac.sarif.json" ]
  [ -f "$SEC_OUTPUT_DIR/iac/checkov.json" ]
  [ "$(yq -r '.version' "$SEC_OUTPUT_DIR/iac/iac.sarif")" = "2.1.0" ]
  [ "$(_status)" = "GREEN" ]
  [ "$(yq -r '.resources_scanned' "$SEC_OUTPUT_DIR/iac/report.json")" -eq 5 ]   # 2 + 3, summed over the list
  [ "$(yq -r '.helm' "$SEC_OUTPUT_DIR/iac/report.json")" = "scanned" ]
  [[ "$output" == *"iac-scan clean"* ]]
  [[ "$output" != *'"check_type"'* ]]                                           # not the whole JSON
}

@test "the always-on skip patterns match whole directory names only: a checkout path containing git or node_modules is not skipped" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  # Checkov applies each pattern with re.search to the path of every entry it walks.
  patterns=()
  read -ra words < "$CHECKOV_ARGV"
  for i in "${!words[@]}"; do [ "${words[$i]}" = "--skip-path" ] && patterns+=("${words[$((i + 1))]}"); done
  n=0
  for pat in "${patterns[@]}"; do
    [[ "$pat" == *node_modules* || "$pat" == *git* ]] || continue     # the exclusion list has its own tests
    n=$((n + 1))
    printf '%s\n' ./.git ./node_modules ./sub/node_modules | grep -Eq -- "$pat"
    printf '%s\n' /work/my-github-repo/deploy ./.github ./.gitignore ./deploy ./node_modules_x /srv/git/charts | _nomatch "$pat"
  done
  [ "$n" -eq 2 ]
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
  [ "$(_results)" -eq 2 ]
  [[ "$output" == *"advisory"* ]]
  # no fingerprint of our own: the upload action computes primaryLocationLineHash
  [ "$(jq '[.. | objects | select(has("partialFingerprints"))] | length' "$SEC_OUTPUT_DIR/iac/iac.sarif")" -eq 0 ]
}

@test "a finding (object JSON, one framework) is RED too" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 1
  export CHECKOV_MODE=object CHECKOV_URIS="deploy/x.yaml"
  root="$(_repo_raw)"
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
  root="$(_repo_raw)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(_status)" = "GREEN" ]
  [ "$(yq -r '.helm' "$SEC_OUTPUT_DIR/iac/report.json")" = "none" ]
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
  [ "$(_runs)" -eq 0 ]
  [ "$(yq -r '.version' "$SEC_OUTPUT_DIR/iac/iac.sarif")" = "2.1.0" ]
  # checkov was never invoked (nothing to scan) — the stub's argv log stays empty.
  [ ! -s "$CHECKOV_ARGV" ]
}

@test "checkov ran and found 0 resources (the empty flat JSON) is SKIPPED, exit 0, and uploads no run (an empty run would close every alert)" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  export CHECKOV_MODE=flat
  root="$(_repo_raw)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(_status)" = "SKIPPED" ]
  [ "$(yq -r '.resources_scanned' "$SEC_OUTPUT_DIR/iac/report.json")" = "0" ]
  [[ "$output" == *"nothing to scan"* ]]
  [[ "$output" != *"ERROR @"* ]]
  [ "$(_runs)" -eq 0 ]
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
  [ "$(_runs)" -eq 0 ]
}

@test "unreadable JSON is a tool error: invalid, {} and a bare newline each give status ERROR, exit 1, and a valid report" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  root="$(_repo)"
  for mode in invalid empty newline; do
    _stub_checkov 0
    export CHECKOV_MODE="$mode"
    run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
    [ "$status" -eq 1 ]
    [ "$(_status)" = "ERROR" ]
    [ "$(yq -r '.resources_scanned' "$SEC_OUTPUT_DIR/iac/report.json")" = "0" ]
    [ "$(_runs)" -eq 0 ]
  done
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

@test "a crash that left a readable result (exit 139, JSON and SARIF with findings) is ERROR and uploads no run" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 139
  export CHECKOV_URIS="deploy/x.yaml"
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 1 ]
  [ "$(_status)" = "ERROR" ]
  [ "$(_runs)" -eq 0 ]
}

@test "exit 1 with no failed check recorded is ERROR and uploads no run" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 1
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 1 ]
  [ "$(_status)" = "ERROR" ]
  [ "$(_runs)" -eq 0 ]
}

@test "readable JSON but a missing or invalid SARIF is ERROR, never a silent empty upload" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  root="$(_repo)"
  for sarif in missing invalid; do
    _stub_checkov 1
    export CHECKOV_URIS="deploy/x.yaml" CHECKOV_SARIF="$sarif"
    run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
    [ "$status" -eq 1 ]
    [ "$(_status)" = "ERROR" ]
    [ "$(_runs)" -eq 0 ]
  done
}

@test "parse errors: 0 resources with parsing errors is ERROR; otherwise the count is printed" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  root="$(_repo_raw)"
  _stub_checkov 0
  export CHECKOV_MODE=flat CHECKOV_PARSE=1
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 1 ]
  [ "$(_status)" = "ERROR" ]
  [ "$(yq -r '.parsing_errors' "$SEC_OUTPUT_DIR/iac/report.json")" -eq 1 ]
  [[ "$output" == *"1 parsing error"* ]]
  _stub_checkov 0
  export CHECKOV_MODE=object CHECKOV_PARSE=2
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(_status)" = "GREEN" ]
  [[ "$output" == *"2 parsing error"* ]]
}

@test "suppressed results (a skipped check) are left out of the upload and counted" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 1
  export CHECKOV_URIS="deploy/x.yaml" CHECKOV_SUPPRESSED="deploy/x.yaml charts/c/templates/a.yaml"
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(_status)" = "RED" ]
  [ "$(_results)" -eq 1 ]
  [ "$(yq -r '.suppressed_results' "$SEC_OUTPUT_DIR/iac/report.json")" -eq 2 ]
  [[ "$output" == *"2 suppressed"* ]]
}

@test "SARIF locations are repository files, relative, percent-encoded as Checkov writes them: names with a space or symbols survive, the rest are dropped and counted" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 1
  root="$(_repo)"
  export CHECKOV_URIS="deploy/x.yaml deploy/my%20pod.yaml deploy/a%40b%2Bc%281%29%5B2%5D.yaml deploy/%C3%A9.yaml tmpAb12/charts/c/templates/a.yaml ${root#/}/deploy/x.yaml tmpZz/nowhere/gone.yaml file:///etc/passwd ../outside.yaml gone.yaml"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(_results)" -eq 6 ]
  while IFS= read -r u; do
    [[ "$u" != /* && "$u" != *://* && "$u" != *..* ]]
    dec="$(printf '%b' "${u//%/\\x}")"
    [ -f "$root/$dec" ]
  done < <(jq -r '.runs[].results[].locations[].physicalLocation.artifactLocation.uri' "$SEC_OUTPUT_DIR/iac/iac.sarif")
  jq -e '[.runs[].results[].locations[].physicalLocation.artifactLocation.uri] | index("deploy/my%20pod.yaml")' "$SEC_OUTPUT_DIR/iac/iac.sarif" >/dev/null
  [ "$(yq -r '.dropped_results' "$SEC_OUTPUT_DIR/iac/report.json")" -eq 4 ]
  [[ "$output" == *"dropped 4"* ]]                                  # logged, never silent
}

@test "in a git work tree only tracked files count, a dependency chart that is not on disk is not matched to another chart, and a root below the repository gets repository-relative paths" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 1
  top="$BATS_TEST_TMPDIR/top"
  mkdir -p "$top/sub/charts/redis/templates" "$top/sub/deploy" "$top/sub/charts/app/templates"
  for f in sub/charts/redis/templates/configmap.yaml sub/deploy/x.yaml sub/charts/app/templates/a.yaml; do printf '%s\n' "kind: Pod" > "$top/$f"; done
  git -C "$top" init -q
  git -C "$top" add sub
  printf '%s\n' "kind: Pod" > "$top/sub/deploy/untracked.yaml"
  export CHECKOV_URIS="charts/app/charts/redis/templates/configmap.yaml configmap.yaml deploy/untracked.yaml deploy/x.yaml tmpQ1/charts/app/templates/a.yaml"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$top/sub"
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.runs[].results[].locations[0].physicalLocation.artifactLocation.uri] | sort | join(" ")' "$SEC_OUTPUT_DIR/iac/iac.sarif")" = "sub/charts/app/templates/a.yaml sub/deploy/x.yaml" ]
  [ "$(yq -r '.dropped_results' "$SEC_OUTPUT_DIR/iac/report.json")" -eq 3 ]
}

@test "chart results: one result per rule and template file with the resources listed, line 1, no snippet; raw manifests keep their lines" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 1
  export CHECKOV_URIS="deploy/x.yaml|Pod.default.raw"
  export CHECKOV_HELM_URIS="tmpAb12/charts/c/templates/a.yaml|Service.default.zeta tmpAb12/charts/c/templates/a.yaml|Service.default.alpha tmpAb12/charts/c/templates/b.yaml|Service.default.other"
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  sarif="$SEC_OUTPUT_DIR/iac/iac.sarif"
  [ "$(_results)" -eq 3 ]                                           # raw + a.yaml (2 resources, grouped) + b.yaml
  [ "$(jq -r '[.runs[].results[] | select(.locations[0].physicalLocation.artifactLocation.uri == "charts/c/templates/a.yaml")] | .[0].message.text' "$sarif")" = "m Resources: Service.default.alpha, Service.default.zeta" ]
  [ "$(jq -c '[.runs[].results[] | select(.locations[0].physicalLocation.artifactLocation.uri | startswith("charts/")) | .locations[0].physicalLocation.region]' "$sarif")" = '[{"startLine":1},{"startLine":1}]' ]
  [ "$(jq -c '[.runs[].results[] | select(.locations[0].physicalLocation.artifactLocation.uri == "deploy/x.yaml") | .locations[0].physicalLocation.region | [.startLine, .endLine, .snippet.text]][0]' "$sarif")" = '[3,9,"x"]' ]
}

@test "Helm 3: the wrapper's own pinned helm3 (TOOLS_DIR) wins over a helm 4 on PATH, and checkov sees it as helm" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  _stub_helm v4.3.2
  root="$(_repo)"
  mkdir -p "$TOOLS_DIR/bin"
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\n[ "$1" = version ] && echo "v3.99.0+gpinned" && exit 0\nexit 1\n' > "$TOOLS_DIR/bin/helm3"
  chmod +x "$TOOLS_DIR/bin/helm3"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  grep -qF 'v3.99.0' "$CHECKOV_HELM_SEEN"
  [ "$(_status)" = "GREEN" ]
}

@test "a .tools/bin/helm3 inside the scanned tree is never executed" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  root="$(_repo)"
  unset TOOLS_DIR
  mkdir -p "$root/.tools/bin"
  printf '#!/usr/bin/env bash\ntouch "%s/pwned"\necho v3.0.0\n' "$BATS_TEST_TMPDIR" > "$root/.tools/bin/helm3"
  chmod +x "$root/.tools/bin/helm3"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/pwned" ]
}

@test "a relative root and a relative TOOLS_DIR still hand checkov the pinned helm" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  _stub_helm v4.3.2
  root="$(_repo)"
  mkdir -p "$BATS_TEST_TMPDIR/rel/tools/bin"
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\n[ "$1" = version ] && echo "v3.88.0+grel" && exit 0\nexit 1\n' > "$BATS_TEST_TMPDIR/rel/tools/bin/helm3"
  chmod +x "$BATS_TEST_TMPDIR/rel/tools/bin/helm3"
  cd "$BATS_TEST_TMPDIR/rel"
  ln -s "$root" repo
  export TOOLS_DIR=./tools
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" ./repo
  [ "$status" -eq 0 ]
  grep -qF "v3.88.0" "$CHECKOV_HELM_SEEN"
}

@test "Helm 3: a helm on PATH that reports v3 is used" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  _stub_helm v3.7.1
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  grep -qF 'v3.7.1' "$CHECKOV_HELM_SEEN"
}

@test "Helm 3 missing or only helm 4, and a chart present: SKIPPED 'Helm 3 not available', no run uploaded, the rest counted in the log, exit 0" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  root="$(_repo)"
  for v in "" v4.3.2; do
    _stub_checkov 1
    _stub_helm "$v"
    export CHECKOV_NO_HELM=1 CHECKOV_URIS="deploy/x.yaml"
    run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
    [ "$status" -eq 0 ]
    [ "$(_status)" = "SKIPPED" ]
    [ "$(yq -r '.helm' "$SEC_OUTPUT_DIR/iac/report.json")" = "unavailable" ]
    [[ "$output" == *"Helm 3 not available, the chart was not scanned"* ]]
    [[ "$output" == *"1 failed"* ]]
    [ "$(_runs)" -eq 0 ]
  done
}

@test "a usable Helm 3 and a chart but no helm result is ERROR (a chart that did not render must not close its alerts)" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  export CHECKOV_NO_HELM=1
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 1 ]
  [ "$(_status)" = "ERROR" ]
  [ "$(yq -r '.helm' "$SEC_OUTPUT_DIR/iac/report.json")" = "no-result" ]
  [ "$(_runs)" -eq 0 ]
}

@test "files left by an older run (checkov.json as a directory, a stale report) do not break the next run" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  root="$(_repo)"
  mkdir -p "$SEC_OUTPUT_DIR/iac/checkov.json" "$SEC_OUTPUT_DIR/iac/iac.sarif.json"
  : > "$SEC_OUTPUT_DIR/iac/checkov.json/results_json.json"
  printf '%s\n' '{"status":"STALE"}' > "$SEC_OUTPUT_DIR/iac/report.json"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ -f "$SEC_OUTPUT_DIR/iac/checkov.json" ]
  [ "$(_status)" = "GREEN" ]
}

@test "a dry run runs nothing and touches no earlier output" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  root="$(_repo)"
  mkdir -p "$SEC_OUTPUT_DIR/iac"
  for f in report.json iac.sarif iac.sarif.json checkov.json; do printf '%s\n' "keep" > "$SEC_OUTPUT_DIR/iac/$f"; done
  DRY_RUN=true run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ ! -s "$CHECKOV_ARGV" ]
  for f in report.json iac.sarif iac.sarif.json checkov.json; do [ "$(<"$SEC_OUTPUT_DIR/iac/$f")" = "keep" ]; done
}

@test "an output directory with a comma is refused (Checkov's file list is comma-separated)" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/o,ut"
  _stub_checkov 0
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -ne 0 ]
  [[ "$output" == *"comma"* ]]
}

@test "a relative CHECKOV_BIN still runs (the scan changes into the repository first)" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  root="$(_repo)"
  cd "$BATS_TEST_TMPDIR"
  export CHECKOV_BIN="bin/checkov"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(_status)" = "GREEN" ]
}

# _exclusions KIND — the ids or path regexes of CK_SKIP_PATHS / CK_SKIP_CHECKS in the script, one per line
# (so an adopter who deletes or adds an entry keeps a green suite).
_exclusions() {
  awk -v k="$1" '$0 ~ "^CK_SKIP_" k "=\\(" {on=1; next} on && /^\)/ {on=0} on' "$SCRIPT" | sed -E "s/^[[:space:]]*['\"]//; s/\|.*//"
}

@test "every entry of the exclusion lists is passed to checkov, and carries a reason; the lists can change without breaking the suite" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  while IFS= read -r re; do
    [ -n "$re" ] || continue
    grep -qF -- "--skip-path $re" "$CHECKOV_ARGV"
    [[ "$re" == ^*\$ ]]                                   # anchored on both sides
  done < <(_exclusions PATHS)
  ids="$(_exclusions CHECKS | paste -sd, -)"
  if [ -n "$ids" ]; then grep -qF -- "--skip-check $ids " "$CHECKOV_ARGV"; else _nomatch -- '--skip-check' < "$CHECKOV_ARGV"; fi
  # every entry of both lists is "<path regex or check id>|<reason>" with a real reason
  entries="$(awk '/^CK_SKIP_(PATHS|CHECKS)=\(/{on=1;next} on&&/^\)/{on=0} on' "$SCRIPT")"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    [[ "$line" =~ ^[[:space:]]+[\"\']([^|]+)\|(.{20,})[\"\']$ ]]
  done <<< "$entries"
}

@test "the fixtures path entry matches only the repository's own directory, and CKV_K8S_43 is not skipped (a tag-only image elsewhere stays reported)" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  while IFS= read -r re; do
    [[ "$re" == *deploy/policies/tests* ]] || continue
    printf '%s\n' ./deploy/policies/tests | grep -Eq -- "$re"
    printf '%s\n' ./services/a/deploy/policies/tests ./deploy/policies ./deploy/policies/tests-extra ./deploy/cloudflared | _nomatch "$re"
  done < <(_exclusions PATHS)
  # Checkov 3.2.341 ignores a path-scoped check skip (CKV_K8S_43:<regex>) in both the kubernetes and
  # the helm runner, so the check cannot be limited to the repository's own images: it is not skipped.
  _nomatch CKV_K8S_43 < "$CHECKOV_ARGV"
}

# _repo_two — two charts, neither at the root: charts/main (directory = chart name) and infra/boot
# (chart name k8s-boot: Checkov names its files infra/boot/k8s-boot/templates/...).
_repo_two() {
  local root="$BATS_TEST_TMPDIR/repo-two"
  mkdir -p "$root/charts/main/templates" "$root/infra/boot/templates" "$BATS_TEST_TMPDIR/out"
  printf '%s\n' "apiVersion: v2" "name: main" "version: 0.1.0" > "$root/charts/main/Chart.yaml"
  printf '%s\n' "apiVersion: v2" "name: k8s-boot" "version: 0.1.0" > "$root/infra/boot/Chart.yaml"
  printf '%s\n' "kind: Pod" > "$root/charts/main/templates/a.yaml"
  printf '%s\n' "kind: Pod" > "$root/infra/boot/templates/a.yaml"
  printf '%s' "$root"
}

@test "two charts: a chart without helm records is ERROR and named, even when the other chart rendered" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 1
  export CHECKOV_HELM_DIRS="infra/boot/k8s-boot" CHECKOV_URIS="charts/main/templates/a.yaml"
  root="$(_repo_two)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 1 ]
  [ "$(_status)" = "ERROR" ]
  [ "$(yq -r '.helm' "$SEC_OUTPUT_DIR/iac/report.json")" = "no-result" ]
  [[ "$output" == *"charts/main"* ]]
  [ "$(_runs)" -eq 0 ]
}

@test "two charts: records under both (Checkov's name form infra/boot/k8s-boot/templates included) are scanned, and the name form maps to the template file" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 1
  export CHECKOV_HELM_DIRS="charts/main infra/boot/k8s-boot"
  export CHECKOV_HELM_URIS="tmpQ/infra/boot/k8s-boot/templates/a.yaml|Role.default.r"
  root="$(_repo_two)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(yq -r '.helm' "$SEC_OUTPUT_DIR/iac/report.json")" = "scanned" ]
  [ "$(_status)" = "RED" ]
  [ "$(jq -r '[.runs[].results[].locations[0].physicalLocation.artifactLocation.uri] | join(" ")' "$SEC_OUTPUT_DIR/iac/iac.sarif")" = "infra/boot/templates/a.yaml" ]
}

@test "charts Checkov never walks or renders are not required: hidden, skipped, library, and nested in another chart" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  root="$(_repo_raw)"
  mkdir -p "$root/.tools/opt/k/templates" "$root/charts/lib" "$root/deploy/policies/tests/chart" "$root/node_modules/x"
  printf '%s\n' "name: hidden" > "$root/.tools/opt/k/Chart.yaml"
  printf '%s\n' "name: lib" "type: library" > "$root/charts/lib/Chart.yaml"
  printf '%s\n' "name: skipped" > "$root/deploy/policies/tests/chart/Chart.yaml"
  printf '%s\n' "name: vendored" > "$root/node_modules/x/Chart.yaml"
  for hv in "" v4.3.2; do
    _stub_checkov 0
    _stub_helm "$hv"                                       # no Helm 3 at all: nothing needs it
    export CHECKOV_MODE=object
    run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
    [ "$status" -eq 0 ]
    [ "$(_status)" = "GREEN" ]
    [ "$(yq -r '.helm' "$SEC_OUTPUT_DIR/iac/report.json")" = "none" ]
  done
}

@test "a chart nested in another chart's charts/ folder is rendered by its parent: only the parent needs records" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  export CHECKOV_HELM_DIRS="charts/main"
  root="$(_repo_two)"
  rm -rf "$root/infra"
  mkdir -p "$root/charts/main/charts/sub/templates"
  printf '%s\n' "name: sub" > "$root/charts/main/charts/sub/Chart.yaml"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(yq -r '.helm' "$SEC_OUTPUT_DIR/iac/report.json")" = "scanned" ]
}

@test "in a git work tree only tracked charts count" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  export CHECKOV_HELM_DIRS="charts/main"
  root="$(_repo_two)"
  git -C "$root" init -q
  git -C "$root" add charts
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]                                      # infra/boot is untracked: not required
  [ "$(yq -r '.helm' "$SEC_OUTPUT_DIR/iac/report.json")" = "scanned" ]
}

@test "RED needs a SARIF that agrees with the JSON: no results, no runs, or everything dropped is ERROR and uploads no run" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  root="$(_repo)"
  for kind in empty noruns ok; do
    _stub_checkov 1
    export CHECKOV_URIS="deploy/x.yaml deploy/x.yaml deploy/x.yaml deploy/x.yaml deploy/x.yaml" CHECKOV_SARIF="$kind"
    [ "$kind" != ok ] || export CHECKOV_URIS="nowhere/a.yaml nowhere/b.yaml nowhere/c.yaml nowhere/d.yaml nowhere/e.yaml"
    run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
    [ "$status" -eq 1 ]
    [ "$(_status)" = "ERROR" ]
    [ "$(_runs)" -eq 0 ]
    [[ "$output" == *"disagrees"* ]]
  done
}

@test "a dry run on a root without manifests touches no report" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_checkov 0
  root="$(_repo_none)"
  mkdir -p "$SEC_OUTPUT_DIR/iac"
  printf '%s\n' keep > "$SEC_OUTPUT_DIR/iac/report.json"
  DRY_RUN=true run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(<"$SEC_OUTPUT_DIR/iac/report.json")" = "keep" ]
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
