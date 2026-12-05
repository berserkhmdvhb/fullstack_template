#!/usr/bin/env bash
# cut-release-pr.sh — cut CHANGELOG.md on the release pull request's own branch (.github/workflows/release-please.yml).
#
# Reads the version from the branch's .release-please-manifest.json, runs scripts/release/cut_changelog.py on the
# branch's CHANGELOG.md, and commits the result to that branch through the contents API. Already cut: a notice, no
# commit. Nothing under [Unreleased]: an error, no commit; add entries on main and the next push re-runs the cut.
#
# Env: GH_TOKEN (the release App's token), GH_REPO (owner/repo), RELEASE_PR (release-please-action's `pr` output,
# a JSON string), CUT_DATE (optional, YYYY-MM-DD; default today, UTC).
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

summary() { [[ -z "${GITHUB_STEP_SUMMARY:-}" ]] || printf '%s\n' "$1" >> "$GITHUB_STEP_SUMMARY"; }

branch="$(jq -r '.headBranchName // empty' <<<"${RELEASE_PR:-}")"
if [[ -z "$branch" ]]; then
  echo "::error::RELEASE_PR has no headBranchName" >&2
  exit 2
fi

version="$(gh api "repos/${GH_REPO}/contents/.release-please-manifest.json?ref=${branch}" --jq .content \
  | base64 -d | jq -er '.["."]')"

gh api "repos/${GH_REPO}/contents/CHANGELOG.md?ref=${branch}" > "$tmp/file.json"
blob="$(jq -er .sha "$tmp/file.json")"
jq -er .content "$tmp/file.json" | base64 -d > "$tmp/CHANGELOG.md"

rc=0
python3 "$here/cut_changelog.py" --version "$version" --date "${CUT_DATE:-$(date -u +%F)}" "$tmp/CHANGELOG.md" \
  > "$tmp/out" 2> "$tmp/err" || rc=$?
case "$rc" in
  0) ;;
  3)
    echo "::notice::the changelog of ${branch} is already cut for ${version}"
    summary "- The changelog on \`${branch}\` is already cut for ${version}."
    exit 0
    ;;
  *)
    msg="$(cat "$tmp/err")"
    echo "::error::${msg%%$'\n'*}"
    summary "- The changelog was not cut for ${version}: ${msg}. Add entries under \`[Unreleased]\` on \`main\`; the next push re-runs the cut."
    exit 1
    ;;
esac

# The body goes through a file: the base64 of the real changelog is over one argument's size limit.
base64 -w0 < "$tmp/CHANGELOG.md" > "$tmp/b64"
jq -n --arg message "docs: cut the changelog for ${version}" --arg sha "$blob" --arg branch "$branch" \
  --rawfile content "$tmp/b64" '{message: $message, content: ($content | rtrimstr("\n")), sha: $sha, branch: $branch}' \
  > "$tmp/body.json"
gh api -X PUT "repos/${GH_REPO}/contents/CHANGELOG.md" --input "$tmp/body.json" > /dev/null
echo "::notice::cut the changelog for ${version} on ${branch}"
summary "- Cut the changelog for ${version} on \`${branch}\`."
