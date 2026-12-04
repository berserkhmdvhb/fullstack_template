#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# scan-iac.sh — Infrastructure-as-Code misconfiguration scan with Checkov.
#
# Checkov (bridgecrewio/checkov) is the IaC *policy* layer: it scans Terraform,
# CloudFormation, raw Kubernetes manifests and Helm charts against a catalog of security
# best-practice checks (the CIS benchmarks, and the NSA-CISA hardening guidance
# that Kubescape enforces at the workload level — see
# wiki/supply-chain-tooling-assessment.md for the Checkov<->Kubescape division).
# It is pip-only (integrity via the pinned wheel + PyPI's hash, NOT a release
# checksum), so it lives outside the checksum-verified .tools map — installed
# inline here, the pip_audit / GuardDog pattern.
#
# This is the SINGLE SOURCE OF TRUTH for the IaC scan: the CI `checkov` leg of security.yml and
# the local `devsec.sh iac` command both call it, so CI and a laptop never drift.
#
# Advisory: an IaC misconfiguration is reported (RED), not a hard gate (exit 0), and the
# reports are still written. A tool error is not advisory: when Checkov ran but left no
# readable result (or crashed) the status is ERROR and the exit code 1, as in scan-dast.sh,
# so the CI job fails instead of reading "nothing found". SKIPPED is only for "nothing to
# scan" and "tool not available".
#
# Helm charts: the wrapper renders each chart with `helm template` (default values, the
# repository's pinned Helm, else the one on PATH) into a private directory and gives
# Checkov the result as plain manifests; Checkov's own helm framework is not used (it needs
# a Helm 3 and drops a chart silently). Dependencies must be in the chart's charts/ folder:
# nothing is downloaded. A chart that does not render is ERROR; no Helm at all is SKIPPED.
# Kubescape (the `kubescape` leg) also parses the chart, so a chart finding can appear in
# both scanners.
#
# SARIF (uploaded only for RED and GREEN, otherwise `runs` is empty: code scanning closes
# the alerts a run no longer lists): one run with the results of both scans, only those
# whose file is a repository file (tracked, when the root is a git work tree; the rest are
# dropped and counted in the log and the report), without the suppressed ones. A chart
# result names the template file; there is one per rule and file, on line 1 (the rendered
# lines do not exist there), with the resources in the message.
#
# Usage: scan-iac.sh [SEC_OUTPUT_DIR] [PROJECT_ROOT]
#   SEC_OUTPUT_DIR  security output dir  (default: config.yaml output.base)
#   PROJECT_ROOT    repo root            (default: this script's ../..)
# -----------------------------------------------------------------------------
set -Eeuo pipefail

# ---------- Shared runtime ----------
# This script lives in infra/security/local/, so _helpers.sh is one level up.
# shellcheck source=/dev/null
source "$(dirname "$(dirname "${BASH_SOURCE[0]}")")/_helpers.sh"
trap 'trap_err' ERR

# --help short-circuit (usage() is defined above).
usage() {
  cat <<'USAGE'
Usage: scan-iac.sh [SEC_OUTPUT_DIR] [PROJECT_ROOT]

IaC misconfiguration scan (Checkov) over Terraform / CloudFormation / raw K8s / Helm.
Helm charts are rendered first (helm template, default values) with the pinned Helm under
.tools/bin or the one on PATH; with a chart and no Helm the status is SKIPPED.
Advisory: a misconfiguration is reported, not a hard gate (exit 0); a Checkov run that
leaves no readable result, or a chart that does not render, is a tool error (status ERROR,
exit 1).

  SEC_OUTPUT_DIR  security output dir  (default: config.yaml output.base)
  PROJECT_ROOT    repo root            (default: this script's ../..)
USAGE
  exit 0
}
case "${1:-}" in -h|--help) usage ;; esac

# ---------- Defaults ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEC_DIR="$(dirname "$SCRIPT_DIR")"                       # infra/security
# CONFIG_FILE defaults to a *relative* path in _helpers.sh; pin it to this repo's
# config.yaml absolutely so cfg() resolves from any cwd — the bats suite runs this
# script from a temp dir, where the relative default ("infra/security/config.yaml")
# would miss and the script would hard-die on an advisory scan. An explicit
# absolute CONFIG_FILE from the environment is still honoured.
case "$CONFIG_FILE" in /*) ;; *) CONFIG_FILE="$SEC_DIR/config.yaml" ;; esac
SEC_OUTPUT_DIR="${1:-${SEC_OUTPUT_DIR:-}}"
resolve_sec_output_dir                                   # env → config → output/security
OUT_DIR="${SEC_OUTPUT_DIR%/}/iac"
# Merged SARIF — written empty here so it exists on EVERY path, including the
# SKIPPED exits below (a skip writes no scan SARIF of its own). The scan overwrites
# it with real content when it runs, so the code scanning upload always has a file in CI.
mkdir -p "$OUT_DIR"
merged_sarif="${OUT_DIR}/iac.sarif"
[[ "$DRY_RUN" == "true" ]] || echo '{"version":"2.1.0","runs":[]}' > "$merged_sarif"
ROOT="${2:-$(cd "${SEC_DIR}/../.." && pwd)}"
[[ ! -d "$ROOT" ]] || ROOT="$(cd "$ROOT" && pwd -P)"         # absolute: the scan below changes directory
CHECKOV_BIN="${CHECKOV_BIN:-checkov}"                    # overridable: the test seam
CARGO_BIN="${CARGO_BIN:-cargo}"                          # overridable: the test seam
RUSTC_BIN="${RUSTC_BIN:-rustc}"                          # overridable: the test seam
# The IaC surfaces Checkov scans in the repository (array, so the words split into separate
# argv). `kubernetes` is Checkov's accepted framework token (the old `k8s` alias was dropped
# in Checkov 3.x — passing it aborts with "Invalid frameworks specified: k8s"). The rendered
# charts are a second scan, `kubernetes` only.
CK_FRAMEWORKS=(terraform cloudformation kubernetes)
# Never scan vendored third-party deps or VCS metadata: not the repo's IaC and only
# adds noise. Mirrors the node_modules/.git exclusion in the has_iac detection above.
# The patterns are regular expressions Checkov searches in the path of every entry it walks
# (`./deploy`, or an absolute path with an absolute -d), so a bare `.git` would also skip
# everything under a checkout such as /work/my-github-repo; anchor them to a whole name.
SKIP_RES=('/node_modules$' '/\.git$')

# Exclusions: the one list to change. Each entry is "<path regex or check id>|<reason>"; add a
# line to skip more, delete one to get it back (the tests read the lists, they do not pin
# them). A path is a Python regex searched, as Checkov does, in `./deploy/...`: anchor it on
# both sides. It leaves out a directory or file, a chart, and the rendered files of a chart
# template by the template's path. A check is left out of both scans (the SARIF carries no
# suppression for it). CKV_K8S_43 (image by digest) is NOT here: Checkov 3.2.341 ignores a
# path-scoped skip (`CKV_K8S_43:<regex>`) in its kubernetes runner, and a global skip would
# also hide a tag-only image anywhere else in a repository.
CK_SKIP_PATHS=(
  '^\./deploy/policies/tests$|Kyverno policy test resources: minimal by design, never deployed'
)
CK_SKIP_CHECKS=(
  "CKV_K8S_11|ADR-0012: containers have a CPU request and no CPU limit (as the Kubescape C-0270 exception)"
  "CKV_K8S_21|manifests take their namespace from the release (helm --namespace) or kubectl -n, not from the file"
)
for _e in "${CK_SKIP_PATHS[@]}"; do SKIP_RES+=("${_e%%|*}"); done
ck_skip_paths=(); ck_skip_checks=(); _ids=""
for _e in "${SKIP_RES[@]}"; do ck_skip_paths+=(--skip-path "$_e"); done
for _e in "${CK_SKIP_CHECKS[@]}"; do _ids+="${_ids:+,}${_e%%|*}"; done
[[ -z "$_ids" ]] || ck_skip_checks=(--skip-check "$_ids")

lib_banner "scan-iac" "IaC misconfiguration scan (Checkov)"

need_cmd jq
need_cmd python3

# ---------- Tool: pin + install if missing (the pip_audit / GuardDog pattern) --
# The pin is the single source of truth in config.yaml (.tools_pip.checkov).
# Checkov is pip-only (integrity via the pinned wheel + PyPI's hash), so it lives
# outside the checksum-verified .tools map — install it here if absent.
ck_version="$(cfg '.tools_pip.checkov')"
[[ -n "$ck_version" ]] || die "no pinned Checkov version (add .tools_pip.checkov to ${CONFIG_FILE##*/})"

if ! command -v "$CHECKOV_BIN" >/dev/null 2>&1; then
  warn "checkov missing — installing ${ck_version} via pip"
  # Install is best-effort, never a gate: a laptop with no pip / no network, or a CI
  # image that did not pre-seed the tool, must not hard-die an advisory scan. Catch the
  # failure so it cannot trip the ERR trap; the presence check below then degrades to an
  # honest SKIPPED verdict instead of a false clean or a crash.
  #
  # Checkov pulls in `rustworkx`, which has no source-free install: when no wheel matches
  # this Python it builds from source, which needs a Rust toolchain — the slow, doomed
  # compile seen on very new CPython (e.g. 3.14). Without a toolchain present, take only
  # prebuilt wheels (--only-binary=:all:): on a no-Rust host that is the SAME verdict as a
  # plain install (both succeed iff every dependency has a wheel) — the CI runner's Python
  # 3.12 has the wheel and installs cleanly — just fast instead of sitting through a build
  # that cannot succeed. With a toolchain present, allow the source build so a laptop that
  # installs Rust can still install from source.
  if command -v "$CARGO_BIN" >/dev/null 2>&1 || command -v "$RUSTC_BIN" >/dev/null 2>&1; then
    run pip install --no-cache-dir --disable-pip-version-check "checkov==${ck_version}" \
      || warn "checkov install failed — the scan degrades to SKIPPED if the tool is still absent"
  else
    run pip install --no-cache-dir --disable-pip-version-check --only-binary=:all: "checkov==${ck_version}" \
      || warn "checkov install failed (no Rust toolchain for the rustworkx dep, no matching wheel) — the scan degrades to SKIPPED"
  fi
fi
# A real run must have the tool now. If it is still absent, degrade to SKIPPED (advisory:
# never gate, never falsely report clean) rather than dying at need_cmd.
if [[ "$DRY_RUN" != "true" ]] && ! command -v "$CHECKOV_BIN" >/dev/null 2>&1; then
  _skipped_scan "$OUT_DIR" "Checkov" "checkov ${ck_version} unavailable (not present and install failed)"
  exit 0
fi

# ---------- Enumerate inputs (IaC present?) ----------------------------------
# Checkov is an IaC scanner; a repo with no IaC manifests has nothing for it to
# read. Detect that up front (cheap: a find + a grep) and degrade to an honest
# SKIPPED — the *current* template state — rather than running an empty scan or
# falsely reporting GREEN. Excludes node_modules + .git so a recursive scan of the
# repo tree does not pull in third-party noise. `Chart.yaml` counts as IaC so a
# Helm-only repo reaches the scan.
has_iac=0
# Each test reads a captured value, never a pipe: a reader that stops early could kill a still-
# writing find with SIGPIPE under pipefail. The first find stops at its first hit (-print -quit);
# the fallback greps the files in batches (-exec ... {} +) and its whole output is captured.
if [[ -n "$(find "$ROOT" -type f \( -name '*.tf' -o -name '*.tf.json' -o -name 'Chart.yaml' \) \
       -not -path '*/node_modules/*' -not -path '*/.git/*' -print -quit 2>/dev/null)" ]]; then
  has_iac=1
elif [[ -n "$(find "$ROOT" -type f -not -path '*/node_modules/*' -not -path '*/.git/*' \
       -exec grep -lE '^(kind:|AWSTemplateFormatVersion:|[[:space:]]+Resources:)' {} + 2>/dev/null)" ]]; then
  has_iac=1
fi
if [[ "$has_iac" -eq 0 ]]; then
  [[ "$DRY_RUN" != "true" ]] || { warn "dry-run: no manifests under ${ROOT}, nothing written"; exit 0; }
  _skipped_scan "$OUT_DIR" "Checkov" "no IaC/Helm/K8s manifests found under ${ROOT}"
  exit 0
fi

# ---------- Prepare ----------------------------------------------------------
out_abs="$(cd "$OUT_DIR" && pwd)"
[[ "$out_abs" != *,* ]] || die "the output dir path must not contain a comma (Checkov's --output-file-path is a comma-separated list): ${out_abs}"
report="${OUT_DIR}/report.json"
# A relative CHECKOV_BIN must survive the `cd` into the scanned directory below.
if [[ "$CHECKOV_BIN" == */* && -x "$CHECKOV_BIN" ]]; then
  CHECKOV_BIN="$(cd "$(dirname "$CHECKOV_BIN")" && pwd)/$(basename "$CHECKOV_BIN")"
fi
# _ck_args SUFFIX FRAMEWORK... — Checkov's arguments (in ck_args). One invocation writes both
# files: `-o sarif -o json` takes the comma-separated --output-file-path list, one entry per
# format in order (a second --output-file-path would replace the first, and ONE path is a
# directory for Checkov). It runs inside the scanned directory, over `.`, so the results
# name files relative to it.
_ck_args() {
  local suffix="$1"; shift
  ck_args=(-d . --framework "$@" ${ck_skip_checks[@]+"${ck_skip_checks[@]}"}
    -o sarif -o json --output-file-path "${out_abs}/iac${suffix}.sarif.json,${out_abs}/checkov${suffix}.json")
}
_ck_args "" "${CK_FRAMEWORKS[@]}" "${ck_skip_paths[@]}"
if [[ "$DRY_RUN" == "true" ]]; then
  run "$CHECKOV_BIN" "${ck_args[@]}"
  warn "dry-run: Checkov was not executed, no chart was rendered, no report written"
  exit 0
fi
# Earlier output goes first: a directory from an older invocation (a single
# --output-file-path made checkov.json a directory) would break the file below, and a
# stale report must not outlive a run that dies early.
for _f in iac.sarif.json iac-charts.sarif.json checkov.json checkov-charts.json report.json; do
  rm -rf "${out_abs:?}/${_f:?}"
done
tmp="$(mktemp -d)"
lib_cleanup_register "$tmp"

# ---------- Render the charts ------------------------------------------------
# The repository's files: the tracked ones in a git work tree, else a find. The charts are
# those with a Chart.yaml that is not below a hidden directory, not skipped (node_modules,
# the exclusion list), not `type: library` (it cannot be rendered) and not in another
# chart's charts/ folder (its parent renders it).
# _skipped PATH — is the repository path, or a directory above it, left out? Matched as
# Checkov matches --skip-path: a Python regex or a plain substring.
_skipped() {
  python3 -I -c '
import re, sys
parts = sys.argv[1].split("/")
paths = ["./" + "/".join(parts[: n + 1]) for n in range(len(parts))]
for pattern in sys.argv[2:]:
    try:
        found = any(map(re.compile(pattern.replace(".terraform", r"\.terraform")).search, paths))
    except re.error:
        found = False
    if found or any(pattern in p for p in paths):
        sys.exit(0)
sys.exit(1)' "$1" "${SKIP_RES[@]}"
}
git_prefix=""
if git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git_prefix="$(git -C "$ROOT" rev-parse --show-prefix)"
  git -C "$ROOT" ls-files -z > "$tmp/files"
else
  find "$ROOT" -type f -not -path '*/node_modules/*' -not -path '*/.git/*' -print0 | LC_ALL=C sort -z \
    | while IFS= read -r -d '' _f; do printf '%s\0' "${_f#"$ROOT"/}"; done > "$tmp/files"
fi
chart_files=(); charts=()
while IFS= read -r -d '' _f; do
  [[ "/$_f" != */Chart.yaml || ! -f "$ROOT/$_f" ]] || chart_files+=("$_f")
done < "$tmp/files"
for _f in ${chart_files[@]+"${chart_files[@]}"}; do
  [[ "/$_f" != */.* ]] || continue
  for _c in "${chart_files[@]}"; do [[ "$_f" != "${_c%Chart.yaml}charts/"* ]] || continue 2; done
  ! _skipped "$_f" || continue
  [[ "$(yq -r '.type // ""' "$ROOT/$_f" 2>/dev/null || true)" != library ]] || continue
  charts+=("${_f%Chart.yaml}")                             # "" or "dir/"
done
# The pinned Helm comes from the wrapper's own repository, never from the scanned tree.
# Helm's exit code decides, not what it prints. One numbered directory per chart.
helm_state="none"; not_rendered=""; helm_bin=""
if [ "${#charts[@]}" -gt 0 ]; then
  for _c in "${TOOLS_DIR:-$SEC_DIR/../../.tools}/bin/helm" "$(command -v helm || true)"; do
    if [[ -f "$_c" && -x "$_c" ]]; then helm_bin="$_c"; break; fi
  done
  helm_state="unavailable"
fi
if [ -n "$helm_bin" ]; then
  helm_state="scanned"
  for _i in "${!charts[@]}"; do
    _c="${charts[$_i]}"; _out="$tmp/charts/$_i"
    mkdir -p "$_out"
    if "$helm_bin" template "$ROOT/${_c%/}" --output-dir "$_out" >/dev/null; then
      # A skipped template is skipped by its repository path (see the mapping below).
      while IFS= read -r -d '' _f; do
        _f="${_f#./}"; ! _skipped "${_c}${_f#*/}" || rm -f "${_out:?}/${_f:?}"
      done < <(cd "$_out" && find . -type f -print0)
    else
      helm_state="render-failed"
      _c="${_c%/}"; not_rendered+="${not_rendered:+, }${_c:-.}"
    fi
  done
fi

# ---------- Scan the repository, then the rendered charts --------------------
# _scan SUFFIX DIR — run Checkov (ck_args) in DIR, read its counts. A misconfiguration exits
# 1; Checkov can also abort and leave no result. The JSON is a list (one entry per
# framework that ran) or one object, and a scan that found nothing writes a bare summary;
# each entry has .summary or is the summary itself, and must carry a numeric
# resource_count. Counts are summed. Anything else is "no result".
resource_count=0; failed_count=0; parse_count=0; ck_rc=0; tool_error=0
_scan() {
  local json="${out_abs}/checkov$1.json" rc=0 counts r=0 f=0 p=0
  _show_run "$CHECKOV_BIN" "${ck_args[@]}"
  (cd "$2" && run "$CHECKOV_BIN" "${ck_args[@]}") || rc=$?
  [ "$rc" -le "$ck_rc" ] || ck_rc="$rc"
  if [ -s "$json" ] && counts="$(jq -r '[(if type == "array" then .[] else . end) | (.summary // .)] as $e
        | if ($e | length) > 0 and ($e | all(type == "object" and ((.resource_count | type) == "number"))) then
            [($e | map(.resource_count) | add), ($e | map(.failed // 0) | add), ($e | map(.parsing_errors // 0) | add)] | @tsv
          else error("unreadable") end' "$json" 2>/dev/null)" && [[ "$counts" =~ ^[0-9]+$'\t'[0-9]+$'\t'[0-9]+$ ]]; then
    read -r r f p <<< "$counts"
    # One line per framework instead of the whole JSON on stdout.
    jq -r --arg s "${1:+ (rendered charts)}" '(if type == "array" then .[] else . end) | "checkov \(.check_type // "scan")\($s): \((.summary // .).resource_count // 0) resource(s), \((.summary // .).failed // 0) failed, \((.summary // .).passed // 0) passed"' "$json" >&2 || true
    [ "$p" -eq 0 ] || warn "checkov: ${p} parsing error(s): some files were not read"
    if [ "$rc" -gt 1 ] || { [ "$rc" -eq 1 ] && [ "$f" -eq 0 ]; }; then
      tool_error=1; error "checkov tool error (exit ${rc}, ${f} failed check(s) in ${json##*/})"
    elif [ "$r" -eq 0 ] && [ "$p" -gt 0 ]; then
      tool_error=1; error "checkov tool error: 0 resources and ${p} parsing error(s), nothing was read"
    fi
  else
    tool_error=1; error "checkov tool error (exit ${rc}, ${json##*/} missing or unreadable)"
  fi
  resource_count=$((resource_count + r)); failed_count=$((failed_count + f)); parse_count=$((parse_count + p))
}
_scan "" "$ROOT"
if [ "$helm_state" = "scanned" ]; then
  # No --skip-path here: the skipped files are already gone, and the patterns are about
  # repository paths.
  _ck_args -charts kubernetes
  _scan -charts "$tmp/charts"
else
  printf '%s\n' '{"runs":[]}' > "$tmp/iac-charts.sarif.json"
  printf '%s\n' '[]' > "$tmp/checkov-charts.json"
fi

# ---------- Verdict (advisory) -----------------------------------------------
# SKIPPED only for nothing to scan or a tool that is not available; RED for failed
# checks; GREEN for none with at least one resource; ERROR (exit 1) when a scan left no
# readable result, exited with anything but 0 / 1 (1 = failed checks), exited 1 with no
# failed check recorded, or read nothing but failed to parse something, and when a chart
# did not render. The SARIF is merged below only for RED and GREEN: code scanning closes
# alerts that a run no longer lists, so an upload from a partial or empty result would
# close them all.
if [ "$helm_state" = "render-failed" ]; then
  tool_error=1
  error "helm template failed (its message is above) for: ${not_rendered}. To leave a chart out, add a CK_SKIP_PATHS entry with a reason in scan-iac.sh"
fi
if [ "$tool_error" -eq 1 ]; then
  status="ERROR"
elif [ "$helm_state" = "unavailable" ]; then
  status="SKIPPED"
  warn "SKIPPED: Helm not available, the charts were not scanned (install it with scripts/tools.sh install helm4); the rest: ${resource_count} resource(s), ${failed_count} failed — not uploaded"
elif [ "$failed_count" -gt 0 ]; then
  status="RED"
elif [ "$resource_count" -eq 0 ]; then
  status="SKIPPED"
  warn "SKIPPED: Checkov ran over the manifests under ${ROOT} but found 0 resources — nothing to scan here"
else
  status="GREEN"
fi

# ---------- Merge the SARIF reports --------------------------------------
# Overwrite the empty Merged SARIF (written up-front, so it also exists on every other
# path), see the SARIF note in the header. Checkov percent-encodes the uris (Python's quote,
# jq's @uri with `/` kept): the known files are encoded the same way and looked up. A rendered
# file <n>/<chart name>/<path> is <directory of chart n>/<path>; nothing else is guessed. One
# run (code scanning takes one per category), so the rules are merged and the rule indexes
# dropped. No fingerprint: the upload action adds the line hash. Code scanning shows 5000
# results of a run and rejects a run above 25000; this repository is far below, so nothing
# is cut here.
dropped=0; suppressed=0
if [ "$status" = "RED" ] || [ "$status" = "GREEN" ]; then
  charts_dir="$out_abs"; [ "$helm_state" = "scanned" ] || charts_dir="$tmp"
  if jq -n --slurpfile rs "$out_abs/iac.sarif.json" --slurpfile rj "$out_abs/checkov.json" \
      --slurpfile cs "$charts_dir/iac-charts.sarif.json" --slurpfile cj "$charts_dir/checkov-charts.json" \
      --rawfile files "$tmp/files" --arg prefix "$git_prefix" '
      def enc: @uri | gsub("%2F"; "/");
      def entries: if type == "array" then .[] else . end;
      def failed: [entries | (.summary // .).failed // 0] | add // 0;
      def results: [.runs[].results[]?];
      def open: map(select((.suppressions // []) == []));
      def uri: .locations[0].physicalLocation.artifactLocation.uri;
      ($files | split("\u0000") | map({key: enc, value: true}) | from_entries | del(.[""])) as $known
      | ($ARGS.positional | map(enc)) as $charts
      | def chart_path: split("/") as $s | (try $charts[$s[0] | tonumber] catch null // "?/") + ($s[2:] | join("/"));
      def located(path): map((uri // "" | path) as $u | select($known[$u])
        | .locations[0].physicalLocation.artifactLocation = {uri: $u} | del(.ruleIndex));
      ($rs[0] | results) as $r | ($cs[0] | results) as $c
      | ($r | open | located(.)) as $rl | ($c | open | located(chart_path)) as $cl
      | [$cj[0] | entries | .results.failed_checks[]? | {check_id, resource, uri: (.file_path | ltrimstr("/") | enc | chart_path)}] as $cf
      | ($cl | group_by([.ruleId, uri]) | map(.[0] | . as $x | uri as $u
          | .message = {text: (.message.text + " Resources: " + ([$cf[] | select(.check_id == $x.ruleId and .uri == $u) | .resource] | unique | join(", ")))}
          | .locations[0].physicalLocation.region = {startLine: 1})) as $cg
      | {suppressed: (($r + $c | length) - ($r + $c | open | length)), total: ($r + $c | open | length), kept: ($rl + $cl | length),
         agree: (($r | open | length) >= ($rj[0] | failed) and ($c | open | length) >= ($cj[0] | failed)),
         sarif: {version: "2.1.0", runs: [($rs[0].runs[0] // $cs[0].runs[0] // {tool: {driver: {name: "Checkov"}}})
           | .tool.driver.rules = ([$rs[0], $cs[0] | .runs[].tool.driver.rules[]?] | unique_by(.id))
           | .results = ($rl + $cg | map(.locations[0].physicalLocation.artifactLocation.uri |= ($prefix | enc) + .))]}}' \
      --args ${charts[@]+"${charts[@]}"} > "$tmp/merged.json" 2> "$tmp/jq.err"; then
    read -r total kept suppressed agree <<< "$(jq -r '[.total, .kept, .suppressed, .agree] | @tsv' "$tmp/merged.json")"
    dropped=$((total - kept))
    if [ "$agree" != "true" ]; then
      status="ERROR"
      error "checkov tool error: the SARIF disagrees with the JSON (${failed_count} failed checks, ${total} SARIF result(s), ${suppressed} suppressed): nothing is uploaded"
    elif [ "$status" = "RED" ] && [ "$kept" -eq 0 ]; then
      status="ERROR"
      error "checkov tool error: all ${total} result(s) are outside the tracked files: nothing is uploaded"
    else
      jq '.sarif' "$tmp/merged.json" > "$merged_sarif"
    fi
  else
    status="ERROR"
    error "checkov tool error: the SARIF is missing or invalid although the JSON was readable ($(<"$tmp/jq.err"))"
  fi
  [ "$dropped" -eq 0 ] || warn "checkov: dropped ${dropped} of ${total} SARIF result(s) outside the tracked files (kept in the JSON reports)"
  [ "$suppressed" -eq 0 ] || warn "checkov: ${suppressed} suppressed result(s) left out of the SARIF (kept in the JSON reports)"
  if [ "$status" = "RED" ]; then
    warn "checkov reported ${failed_count} misconfiguration(s) in ${resource_count} resource(s) (exit ${ck_rc}) — advisory, not blocking"
  elif [ "$status" = "GREEN" ]; then
    success "iac-scan clean: ${resource_count} resource(s) scanned (exit 0)"
  fi
fi

jq -n \
  --arg tool "Checkov" \
  --arg frameworks "${CK_FRAMEWORKS[*]}" \
  --arg status "$status" \
  --arg helm "$helm_state" \
  --argjson rc "$ck_rc" \
  --argjson resources "$resource_count" \
  --argjson failed "$failed_count" \
  --argjson parsing "$parse_count" \
  --argjson dropped "$dropped" \
  --argjson suppressed "$suppressed" \
  '{tool:$tool, framework:$frameworks, exit_code:$rc, resources_scanned:$resources, failed:$failed, parsing_errors:$parsing, dropped_results:$dropped, suppressed_results:$suppressed, helm:$helm, status:$status}' \
  > "$report"
success "iac reports written: ${report}, ${merged_sarif}"

# Advisory: a misconfiguration is a red, never a gate (exit 0); only a tool error exits non-zero.
[ "$status" != "ERROR" ] || exit 1
exit 0
