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
# This is the SINGLE SOURCE OF TRUTH for the IaC scan: the CI `iac_scan` job and
# the local `devsec.sh iac` command both call it, so CI and a laptop never drift.
#
# Advisory: an IaC misconfiguration is reported (RED), not a hard gate (exit 0), and the
# reports are still written. A tool error is not advisory: when Checkov ran but left no
# readable result (or crashed) the status is ERROR and the exit code 1, as in scan-dast.sh,
# so the CI job fails instead of reading "nothing found". SKIPPED is only for "nothing to
# scan" and "tool not available".
#
# Scope note — Helm charts: the `helm` framework renders the chart's templates itself,
# with the `helm` binary (it must be on PATH, any 3.x). Without the binary the framework
# silently yields no results: the scan then covers the other frameworks only, and a
# chart-only repository reads as 0 resources (SKIPPED). Kubescape (the k8s_scan job)
# also parses the chart, so a chart finding can appear in both scanners.
#
# SARIF: Checkov names Helm results by a rendered path (with a temporary prefix, or the
# absolute scan path) and its line numbers are the rendered manifest's, not the
# template's. The merged SARIF keeps only results whose file is in the repository (the
# location is mapped to the repository-relative path; the rest are dropped and counted
# in the log and the report), gives Helm results line 1 (the rendered lines do not match
# the template), adds a fingerprint (rule, file, resource) and keeps at most 5000 results
# (code scanning shows no more per run; the cap is logged).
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
Helm charts are rendered by Checkov's helm framework, which needs the helm binary.
Advisory: a misconfiguration is reported, not a hard gate (exit 0); a Checkov run that
leaves no readable result is a tool error (status ERROR, exit 1).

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
echo '{"version":"2.1.0","runs":[]}' > "$merged_sarif"
ROOT="${2:-$(cd "${SEC_DIR}/../.." && pwd)}"
CHECKOV_BIN="${CHECKOV_BIN:-checkov}"                    # overridable: the test seam
CARGO_BIN="${CARGO_BIN:-cargo}"                          # overridable: the test seam
RUSTC_BIN="${RUSTC_BIN:-rustc}"                          # overridable: the test seam
# The IaC surfaces Checkov scans (array, so the words split into separate argv —
# not a bare string, which would trip SC2086). `kubernetes` is Checkov's accepted
# framework token (the old `k8s` alias was dropped in Checkov 3.x — passing it
# aborts with "Invalid frameworks specified: k8s").
CK_FRAMEWORKS=(terraform cloudformation kubernetes helm)
# Never scan vendored third-party deps or VCS metadata: not the repo's IaC and only
# adds noise. Mirrors the node_modules/.git exclusion in the has_iac detection above.
# The patterns are regular expressions matched against the absolute path of every entry, so
# a bare `.git` would also skip everything under a checkout such as /work/my-github-repo;
# anchor them to a whole directory name.
CK_SKIP=(--skip-path '/node_modules$' --skip-path '/\.git$')

lib_banner "scan-iac" "IaC misconfiguration scan (Checkov)"

need_cmd jq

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
# Helm-only repo reaches the scan (and is reported SKIPPED if it yields 0 resources,
# not silently — see the verdict).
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
  _skipped_scan "$OUT_DIR" "Checkov" "no IaC/Helm/K8s manifests found under ${ROOT}"
  exit 0
fi

# ---------- Scan (directory scan, multi-framework) ---------------------------
# One invocation writes both files: `-o sarif -o json` takes the comma-separated
# --output-file-path list, one entry per format in order (a second --output-file-path
# would replace the first). Run from the repo root over `.` so the SARIF names files
# relative to it. A misconfiguration exits 1 — captured as the verdict, via an `if` so
# `set -e`/ERR does not abort first. Checkov can also ABORT (e.g. segfault) and leave no
# result: a non-zero exit with no readable JSON is read below as a tool error.
out_abs="$(cd "$OUT_DIR" && pwd)"
[[ "$out_abs" != *,* ]] || die "the output dir path must not contain a comma (Checkov's --output-file-path is a comma-separated list): ${out_abs}"
sarif="${out_abs}/iac.sarif.json"
ck_json="${out_abs}/checkov.json"
report="${OUT_DIR}/report.json"
rm -f "$sarif" "$ck_json"
ck_args=(-d . --framework "${CK_FRAMEWORKS[@]}" "${CK_SKIP[@]}" -o sarif -o json --output-file-path "${sarif},${ck_json}")
_show_run "$CHECKOV_BIN" "${ck_args[@]}"
if (cd "$ROOT" && run "$CHECKOV_BIN" "${ck_args[@]}"); then
  ck_rc=0
else
  ck_rc=$?
fi

# ---------- Read the result --------------------------------------------------
# The JSON is a list (one entry per framework that ran) or one object, and a scan that
# found nothing writes a bare summary; each entry has .summary or is the summary itself.
# Counts are summed. Anything unreadable is "no result" (status ERROR below).
resource_count=0; failed_count=0; parse_count=0; readable=0
if [ -s "$ck_json" ] && counts="$(jq -r '[(if type == "array" then .[] else . end) | (.summary // .)]
      | [(map(.resource_count // 0) | add // 0), (map(.failed // 0) | add // 0), (map(.parsing_errors // 0) | add // 0)] | @tsv' "$ck_json" 2>/dev/null)"; then
  read -r resource_count failed_count parse_count <<< "$counts"
  readable=1
  [[ "$resource_count" =~ ^[0-9]+$ && "$failed_count" =~ ^[0-9]+$ && "$parse_count" =~ ^[0-9]+$ ]] || readable=0
fi
# One line per framework instead of the whole JSON on stdout.
if [ "$readable" -eq 1 ]; then
  jq -r '(if type == "array" then .[] else . end) | "checkov \(.check_type // "scan"): \((.summary // .).resource_count // 0) resource(s), \((.summary // .).failed // 0) failed, \((.summary // .).passed // 0) passed"' "$ck_json" >&2 || true
fi

# ---------- Merge SARIF into one SARIF report (grype/osv pattern) --------
# Overwrite the empty Merged SARIF (written up-front, so it also exists on the
# SKIPPED paths) with the scan's SARIF, see the SARIF note in the header.
dropped=0
if [ "$readable" -eq 1 ] && [ -s "$sarif" ] && jq -e '.runs | type == "array"' "$sarif" >/dev/null 2>&1; then
  uri_map="${out_abs}/uri-map.json"
  {
    jq -r '.runs[].results[]?.locations[0].physicalLocation.artifactLocation.uri // empty' "$sarif"
    jq -r '(if type == "array" then .[] else . end) | .results.failed_checks[]?.file_path' "$ck_json"
  } | sort -u | while IFS= read -r u; do
    # Map to the longest trailing path that is a file in the repository: drops the scan
    # root, a temporary prefix or a leading slash. No scheme, no `..` segment.
    m=""
    case "$u" in
      *://*|../*|*/../*) ;;
      *) c="${u#/}"
         while [ -n "$c" ]; do
           if [ -f "$ROOT/$c" ]; then m="$c"; break; fi
           case "$c" in */*) c="${c#*/}" ;; *) break ;; esac
         done ;;
    esac
    jq -nc --arg u "$u" --arg m "$m" '{($u): (if $m == "" then null else $m end)}'
  done | jq -s 'add // {}' > "$uri_map"
  total="$(jq '[.runs[].results[]?] | length' "$sarif")"
  unmapped="$(jq --slurpfile m "$uri_map" '$m[0] as $m | [.runs[].results[]? | select($m[.locations[0].physicalLocation.artifactLocation.uri // ""] == null)] | length' "$sarif")"
  jq --slurpfile m "$uri_map" --slurpfile j "$ck_json" --argjson cap 5000 '
    $m[0] as $m
    | ([$j[0] | (if type == "array" then .[] else . end) | .check_type as $t | .results.failed_checks[]?
        | {key: "\(.check_id)|\($m[.file_path] // "")|\(.file_line_range[0])|\(.file_line_range[1])", value: {resource: .resource, t: $t}}] | from_entries) as $lk
    | {version: "2.1.0", runs: [.runs[] | if .results then .results |= (map(
        .locations[0].physicalLocation as $loc | ($m[$loc.artifactLocation.uri // ""]) as $mu
        | if $mu == null then empty else
            $lk["\(.ruleId)|\($mu)|\($loc.region.startLine)|\($loc.region.endLine)"] as $e
            | .locations[0].physicalLocation.artifactLocation = {uri: $mu}
            | .partialFingerprints = {"checkovResource/v1": "\(.ruleId)|\($mu)|\($e.resource // $loc.region.startLine)"}
            | if $e.t == "helm" then .locations[0].physicalLocation.region = {startLine: 1} else . end
          end) | .[:$cap]) else . end]}' "$sarif" > "$merged_sarif"
  dropped="$unmapped"
  kept="$(jq '[.runs[].results[]?] | length' "$merged_sarif")"
  capped=$(( total - unmapped - kept ))
  if [ "$dropped" -gt 0 ]; then
    warn "checkov: dropped ${dropped} of ${total} SARIF result(s) whose file is not in the repository (kept in ${ck_json##*/})"
  fi
  if [ "$capped" -gt 0 ]; then
    warn "checkov: kept the first 5000 SARIF results (code scanning's per-run display limit); ${capped} more are in ${ck_json##*/}"
  fi
  rm -f "$uri_map"
fi

# ---------- Verdict (advisory) -----------------------------------------------
# SKIPPED only for nothing to scan; RED for failed checks; GREEN for none with at least
# one resource; ERROR (exit 1) when Checkov ran but left no readable result, or exited
# with anything but 0 / 1 (1 = failed checks), or 1 with no failed check recorded.
if [[ "$DRY_RUN" == "true" ]]; then
  status="SKIPPED"
  warn "SKIPPED: dry-run, Checkov was not executed"
elif [ "$readable" -eq 0 ] || [ "$ck_rc" -gt 1 ] || { [ "$ck_rc" -eq 1 ] && [ "$failed_count" -eq 0 ]; }; then
  status="ERROR"
  error "checkov tool error (exit ${ck_rc}, result $([ "$readable" -eq 1 ] && echo readable || echo "missing or unreadable"))"
elif [ "$resource_count" -eq 0 ]; then
  status="SKIPPED"
  warn "SKIPPED: Checkov ran over the manifests under ${ROOT} but found 0 resources — nothing to scan here (a chart needs the helm binary on PATH to be rendered)"
elif [ "$failed_count" -gt 0 ]; then
  status="RED"
  warn "checkov reported ${failed_count} misconfiguration(s) in ${resource_count} resource(s) (exit ${ck_rc}) — advisory, not blocking"
else
  status="GREEN"
  success "iac-scan clean: ${resource_count} resource(s) scanned (exit 0)"
fi

jq -n \
  --arg tool "Checkov" \
  --arg frameworks "${CK_FRAMEWORKS[*]}" \
  --arg status "$status" \
  --argjson rc "$ck_rc" \
  --argjson resources "$resource_count" \
  --argjson failed "$failed_count" \
  --argjson parsing "$parse_count" \
  --argjson dropped "$dropped" \
  '{tool:$tool, framework:$frameworks, exit_code:$rc, resources_scanned:$resources, failed:$failed, parsing_errors:$parsing, dropped_results:$dropped, status:$status}' \
  > "$report"
success "iac reports written: ${report}, ${merged_sarif}"

# Advisory: a misconfiguration is a red, never a gate (exit 0); only a tool error exits non-zero.
[ "$status" != "ERROR" ] || exit 1
exit 0
