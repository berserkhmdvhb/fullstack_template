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
# Scope note — Helm charts: the `helm` framework renders the chart's templates itself and
# needs a Helm 3 binary as `helm` (Checkov drops the framework silently for Helm 4, for a
# failing `helm version`, and for a chart whose `helm template` writes to stderr). The
# wrapper finds the repository's pinned helm3 (or one on PATH) and hands it to Checkov;
# with a chart and no Helm 3 the status is SKIPPED ("Helm 3 not available"), and with a
# Helm 3 but no helm result it is ERROR. Kubescape (the `kubescape` leg) also parses the
# chart, so a chart finding can appear in both scanners.
#
# SARIF (uploaded only for RED and GREEN, otherwise `runs` is empty: code scanning closes
# the alerts a run no longer lists): Checkov percent-encodes the uris and names Helm results
# by a rendered path (a temporary prefix) with the rendered manifest's line numbers. The
# merged SARIF keeps only results whose file is a repository file (tracked, when the root
# is a git work tree; the rest are dropped and counted in the log and the report), leaves
# out suppressed results, and gives chart results one result per rule and template file,
# line 1, the resources in the message.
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
Helm charts are rendered by Checkov's helm framework, which needs a Helm 3 binary (the
pinned one under .tools/bin, or one on PATH); without it a chart is SKIPPED, not scanned.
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
[[ "$DRY_RUN" == "true" ]] || echo '{"version":"2.1.0","runs":[]}' > "$merged_sarif"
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
# The patterns are regular expressions Checkov searches in the path of every entry it walks
# (`./deploy`, or an absolute path with an absolute -d), so a bare `.git` would also skip
# everything under a checkout such as /work/my-github-repo; anchor them to a whole name.
CK_SKIP=(--skip-path '/node_modules$' --skip-path '/\.git$')

# Exclusions: the one list to change. Each entry is "<path regex or check id>|<reason>". A
# skipped path is not scanned; a skipped check is reported by Checkov as suppressed and
# kept out of the SARIF (the JSON keeps it, and the log counts it). An adopter who wants
# a check back deletes its line.
CK_SKIP_PATHS=(
  '/deploy/policies/tests$|Kyverno policy test resources: minimal by design, never deployed'
)
CK_SKIP_CHECKS=(
  "CKV_K8S_11|ADR-0012: containers have a CPU request and no CPU limit (as the Kubescape C-0270 exception)"
  "CKV_K8S_43|ADR-0020: every deploy sets the image by digest; the rendered default is only a placeholder"
  "CKV_K8S_21|manifests take their namespace from the release (helm --namespace) or kubectl -n, not from the file"
)
for _e in "${CK_SKIP_PATHS[@]}"; do CK_SKIP+=(--skip-path "${_e%%|*}"); done
_ids=""
for _e in "${CK_SKIP_CHECKS[@]}"; do _ids+="${_ids:+,}${_e%%|*}"; done
CK_SKIP+=(--skip-check "$_ids")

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

# ---------- Helm 3 (the chart) -----------------------------------------------
# Checkov renders a chart with the `helm` binary and drops the helm framework, at INFO
# level, when `helm version` does not say v3 (so also with Helm 4) or fails; a chart whose
# `helm template` writes anything to stderr gives no result either. So when there is a
# chart the scan needs a Helm 3, found in this order: the repository's pinned one
# (.tools/bin/helm3, or $TOOLS_DIR/bin/helm3), `helm3` on PATH, `helm` on PATH when it
# reports v3. It reaches Checkov as `helm` through a private directory put first on PATH.
has_chart=0
if [[ -n "$(find "$ROOT" -type f -name Chart.yaml -not -path '*/node_modules/*' -not -path '*/.git/*' -print -quit 2>/dev/null)" ]]; then
  has_chart=1
fi
_helm_is_v3() { [[ "$("$1" version --short 2>/dev/null || true)" == v3.* ]]; }
helm3_bin=""
for _c in "${TOOLS_DIR:-$ROOT/.tools}/bin/helm3" "$(command -v helm3 2>/dev/null || true)" "$(command -v helm 2>/dev/null || true)"; do
  if [[ -n "$_c" && -x "$_c" ]] && _helm_is_v3 "$_c"; then helm3_bin="$_c"; break; fi
done
# A relative CHECKOV_BIN must survive the `cd` into the repository below.
if [[ "$CHECKOV_BIN" == */* && -x "$CHECKOV_BIN" ]]; then
  CHECKOV_BIN="$(cd "$(dirname "$CHECKOV_BIN")" && pwd)/$(basename "$CHECKOV_BIN")"
fi

# ---------- Scan (directory scan, multi-framework) ---------------------------
# One invocation writes both files: `-o sarif -o json` takes the comma-separated
# --output-file-path list, one entry per format in order (a second --output-file-path
# would replace the first, and ONE path is a directory for Checkov). Run from the repo
# root over `.` so the SARIF names files relative to it. A misconfiguration exits 1 —
# captured as the verdict, via an `if` so `set -e`/ERR does not abort first. Checkov can
# also ABORT (e.g. segfault) and leave no result: that is read below as a tool error.
out_abs="$(cd "$OUT_DIR" && pwd)"
[[ "$out_abs" != *,* ]] || die "the output dir path must not contain a comma (Checkov's --output-file-path is a comma-separated list): ${out_abs}"
sarif="${out_abs}/iac.sarif.json"
ck_json="${out_abs}/checkov.json"
report="${OUT_DIR}/report.json"
ck_args=(-d . --framework "${CK_FRAMEWORKS[@]}" "${CK_SKIP[@]}" -o sarif -o json --output-file-path "${sarif},${ck_json}")
_show_run "$CHECKOV_BIN" "${ck_args[@]}"
if [[ "$DRY_RUN" == "true" ]]; then
  run "$CHECKOV_BIN" "${ck_args[@]}"
  warn "dry-run: Checkov was not executed, no report written"
  exit 0
fi
# Earlier output goes first: a directory from an older invocation (a single
# --output-file-path made checkov.json a directory) would break the file below, and a
# stale report must not outlive a run that dies early.
rm -rf "$sarif" "$ck_json" "$report"
helm_dir="$(mktemp -d)"
lib_cleanup_register "$helm_dir"
[[ -z "$helm3_bin" ]] || ln -s "$helm3_bin" "$helm_dir/helm"
if (cd "$ROOT" && export PATH="$helm_dir:$PATH" && run "$CHECKOV_BIN" "${ck_args[@]}"); then
  ck_rc=0
else
  ck_rc=$?
fi
rm -rf "$helm_dir"

# ---------- Read the result --------------------------------------------------
# The JSON is a list (one entry per framework that ran) or one object, and a scan that
# found nothing writes a bare summary; each entry has .summary or is the summary itself,
# and must carry a numeric resource_count. Counts are summed. Anything else is "no result".
resource_count=0; failed_count=0; parse_count=0; helm_resources=0; readable=0
if [ -s "$ck_json" ] && counts="$(jq -r '[(if type == "array" then .[] else . end) | (.summary // .)] as $e
      | if ($e | length) > 0 and ($e | all(type == "object" and ((.resource_count | type) == "number"))) then
          [($e | map(.resource_count) | add), ($e | map(.failed // 0) | add), ($e | map(.parsing_errors // 0) | add),
           ([(if type == "array" then .[] else . end) | select(.check_type == "helm") | (.summary // .).resource_count] | add // 0)] | @tsv
        else error("unreadable") end' "$ck_json" 2>/dev/null)"; then
  read -r resource_count failed_count parse_count helm_resources <<< "$counts"
  readable=1
  [[ "$resource_count" =~ ^[0-9]+$ && "$failed_count" =~ ^[0-9]+$ && "$parse_count" =~ ^[0-9]+$ && "$helm_resources" =~ ^[0-9]+$ ]] || readable=0
fi
if [ "$readable" -eq 0 ]; then resource_count=0; failed_count=0; parse_count=0; helm_resources=0; fi
# One line per framework instead of the whole JSON on stdout.
if [ "$readable" -eq 1 ]; then
  jq -r '(if type == "array" then .[] else . end) | "checkov \(.check_type // "scan"): \((.summary // .).resource_count // 0) resource(s), \((.summary // .).failed // 0) failed, \((.summary // .).passed // 0) passed"' "$ck_json" >&2 || true
  [ "$parse_count" -eq 0 ] || warn "checkov: ${parse_count} parsing error(s): some files were not read"
fi

# ---------- Verdict (advisory) -----------------------------------------------
# SKIPPED only for nothing to scan or a tool that is not available; RED for failed
# checks; GREEN for none with at least one resource; ERROR (exit 1) when Checkov ran but
# left no readable result, exited with anything but 0 / 1 (1 = failed checks), exited 1
# with no failed check recorded, read nothing but failed to parse something, or (with a
# chart and a usable Helm 3) returned no helm result. The SARIF is merged below only for
# RED and GREEN: code scanning closes alerts that a run no longer lists, so an upload
# from a partial or empty result would close them all.
helm_state="none"
if [ "$has_chart" -eq 1 ]; then
  if [ -z "$helm3_bin" ]; then helm_state="unavailable"
  elif [ "$helm_resources" -gt 0 ]; then helm_state="scanned"
  else helm_state="no-result"; fi
fi
if [ "$readable" -eq 0 ] || [ "$ck_rc" -gt 1 ] || { [ "$ck_rc" -eq 1 ] && [ "$failed_count" -eq 0 ]; }; then
  status="ERROR"
  error "checkov tool error (exit ${ck_rc}, result $([ "$readable" -eq 1 ] && echo readable || echo "missing or unreadable"))"
elif [ "$helm_state" = "unavailable" ]; then
  status="SKIPPED"
  warn "SKIPPED: Helm 3 not available, the chart was not scanned (install it with scripts/tools.sh install helm3); the rest: ${resource_count} resource(s), ${failed_count} failed — not uploaded"
elif [ "$helm_state" = "no-result" ]; then
  status="ERROR"
  error "checkov tool error: a chart is present and Helm 3 is available, but Checkov returned no helm result (the chart did not render, or helm template wrote to stderr)"
elif [ "$failed_count" -gt 0 ]; then
  status="RED"
elif [ "$resource_count" -eq 0 ]; then
  if [ "$parse_count" -gt 0 ]; then
    status="ERROR"
    error "checkov tool error: 0 resources and ${parse_count} parsing error(s), nothing was read"
  else
    status="SKIPPED"
    warn "SKIPPED: Checkov ran over the manifests under ${ROOT} but found 0 resources — nothing to scan here"
  fi
else
  status="GREEN"
fi

# ---------- Merge SARIF into one SARIF report (grype/osv pattern) --------
# Overwrite the empty Merged SARIF (written up-front, so it also exists on every other
# path) with the scan's SARIF, see the SARIF note in the header.
dropped=0; suppressed=0
if [ "$status" = "RED" ] || [ "$status" = "GREEN" ]; then
  # Only files that git tracks count when the root is a work tree (else: files on disk);
  # a root below the top of the repository gets the repository-relative path.
  tracked=""; git_prefix=""
  if git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    tracked="${out_abs}/tracked.txt"
    git_prefix="$(git -C "$ROOT" rev-parse --show-prefix)"
    git -C "$ROOT" ls-files -z | tr '\0' '\n' > "$tracked"
  fi
  root_nolead="${ROOT#/}"
  ms_map="${out_abs}/uri-map.json"; mp_map="${out_abs}/path-map.json"
  # _map_path DECODED — print the repository path of a file Checkov named, or nothing. The
  # candidates are the path itself, without the scan root (the absolute form) and without a
  # temporary first directory (how a rendered chart is named); no suffix guessing.
  _map_path() {
    local p="${1#/}" c
    case "$p" in ''|*://*|../*|*/../*) return 0 ;; esac
    p="${p#./}"
    local cands=("$p")
    [[ "$p" == "$root_nolead"/* ]] && cands+=("${p#"$root_nolead"/}")
    [[ "$p" == tmp*/* ]] && cands+=("${p#*/}")
    for c in "${cands[@]}"; do
      if { [ -n "$tracked" ] && grep -qxF -- "$c" "$tracked"; } || { [ -z "$tracked" ] && [ -f "$ROOT/$c" ]; }; then
        printf '%s' "${git_prefix}${c}"
        return 0
      fi
    done
  }
  if jq -e '.runs | type == "array"' "$sarif" >/dev/null 2>&1; then
    # SARIF uris are percent-encoded (Python's quote): decode, map, and encode again below.
    jq -r '.runs[].results[]?.locations[0].physicalLocation.artifactLocation.uri // empty' "$sarif" 2>/dev/null | sort -u | while IFS= read -r u; do
      jq -nc --arg u "$u" --arg m "$(_map_path "$(printf '%b' "${u//%/\\x}")")" '{($u): (if $m == "" then null else $m end)}'
    done | jq -s 'add // {}' > "$ms_map"
    # the JSON's file_path is a plain path
    jq -r '(if type == "array" then .[] else . end) | .results.failed_checks[]?.file_path' "$ck_json" | sort -u | while IFS= read -r u; do
      jq -nc --arg u "$u" --arg m "$(_map_path "$u")" '{($u): (if $m == "" then null else $m end)}'
    done | jq -s 'add // {}' > "$mp_map"
    suppressed="$(jq '[.runs[].results[]? | select((.suppressions // []) | length > 0)] | length' "$sarif")"
    total="$(jq '[.runs[].results[]?] | length' "$sarif")"
    dropped="$(jq --slurpfile m "$ms_map" '$m[0] as $m | [.runs[].results[]? | select(((.suppressions // []) | length) == 0)
      | select($m[.locations[0].physicalLocation.artifactLocation.uri // ""] == null)] | length' "$sarif")"
    # Suppressed results (a skipped check) stay out of the upload, as scan-k8s.sh does for
    # an excepted one. Chart results: Checkov's lines are those of the rendered manifest
    # and several resources of one template share a rule, so there is one result per rule
    # and template file, line 1, with the resources in the message (sorted: stable). Raw
    # manifests keep their lines. No fingerprint: the upload action adds the line hash.
    # Code scanning shows 5000 results per run and takes 25000 per file; this repository is
    # far below, so nothing is cut here.
    jq --slurpfile ms "$ms_map" --slurpfile mp "$mp_map" --slurpfile j "$ck_json" '
      $ms[0] as $ms | $mp[0] as $mp
      | ([$j[0] | (if type == "array" then .[] else . end) | .check_type as $t | .results.failed_checks[]?
          | {key: "\(.check_id)|\($mp[.file_path] // "")|\(.file_line_range[0])|\(.file_line_range[1])", value: {resource: .resource, t: $t}}] | from_entries) as $lk
      | def enc: @uri | gsub("%2F"; "/");
      {version: "2.1.0", runs: [.runs[] | if .results then .results |= (
          [.[] | select(((.suppressions // []) | length) == 0)
           | .locations[0].physicalLocation as $loc | ($ms[$loc.artifactLocation.uri // ""]) as $mu
           | select($mu != null)
           | ($lk["\(.ruleId)|\($mu)|\($loc.region.startLine)|\($loc.region.endLine)"] // {}) as $e
           | .locations[0].physicalLocation.artifactLocation = {uri: ($mu | enc)}
           | . + {_helm: ($e.t == "helm"), _res: ($e.resource // ""), _mu: $mu}]
          | ([.[] | select(._helm | not) | del(._helm, ._res, ._mu)])
            + ([.[] | select(._helm)] | group_by([.ruleId, ._mu])
               | map(.[0] + {message: {text: (.[0].message.text + " Resources: " + (map(._res) | unique | join(", ")))}}
                     | .locations[0].physicalLocation.region = {startLine: 1}
                     | del(._helm, ._res, ._mu))))
        else . end]}' "$sarif" > "$merged_sarif" || status="ERROR"
  else
    status="ERROR"
  fi
  rm -f "$ms_map" "$mp_map" "${out_abs}/tracked.txt"
  if [ "$status" = "ERROR" ]; then
    echo '{"version":"2.1.0","runs":[]}' > "$merged_sarif"
    error "checkov tool error: the SARIF is missing or invalid although the JSON was readable"
  else
    [ "$dropped" -eq 0 ] || warn "checkov: dropped ${dropped} of ${total} SARIF result(s) whose file is not a repository file (kept in ${ck_json##*/})"
    [ "$suppressed" -eq 0 ] || warn "checkov: ${suppressed} suppressed result(s) left out of the SARIF (kept in ${ck_json##*/})"
    if [ "$status" = "RED" ]; then
      warn "checkov reported ${failed_count} misconfiguration(s) in ${resource_count} resource(s) (exit ${ck_rc}) — advisory, not blocking"
    else
      success "iac-scan clean: ${resource_count} resource(s) scanned (exit 0)"
    fi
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
