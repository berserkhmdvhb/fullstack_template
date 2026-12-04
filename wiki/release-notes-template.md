# Release Notes — v4.1.1

> Fill this in at tag time. The category bodies are pre-filled from the `[4.1.1]` block of
> [`CHANGELOG.md`](../CHANGELOG.md) — copy them into the GitHub release, then set the tag, date, and
> image tag. Tag policy and the release pipeline are in [`versioning.md`](./versioning.md) and
> [`releasing.md`](./releasing.md).

**Tag:** `v4.1.1`
**Date:** YYYY-MM-DD *(set to the day the release pull request is merged)*
**Channel:** main (production)
**Image tag:** `4.1.1-prod-<short-sha>` — the same tag for every image of the release
  (`ghcr.io/<owner>/<repo>/backend`, `…/frontend` and `…/waf`: [`.github/container-images.yml`](../.github/container-images.yml))

---

## Changes

Every adopter action is in the Upgrading list of the [`[4.1.1]` block](../CHANGELOG.md#411--2026-12-04); read it before deploying.

### Bug Fixes
- The Checkov leg reports what Checkov finds: it renders each chart and scans the result, reports RED for failed checks, and fails on a tool error instead of passing as "0 resources, skipped" ([CI/CD](./ci-cd.md#advisory-vs-blocking))
- ZAP findings reach code scanning: each rule has one result that points at `infra/security/config.yaml`, with the tested addresses in the message
- A refused code scanning upload is reported as refused, not as "code scanning is not available"
- A label change on a merged pull request no longer cancels main's CI run

### Security
- The Checkov leg can fail the run, and it opens a code scanning alert per remaining failed check (20 on this template); a chart must render with its default values and without a download
- The first accepted runs open alerts for the existing Checkov and ZAP findings

### Release process
- The release pull request's CI fails until the changelog is cut: a test compares the manifest's version with the changelog's headings ([Releasing](./releasing.md#2-cut-the-changelog))
- **Before upgrading:** give `CHANGELOG.md` a `## [<version>]` heading for your `.release-please-manifest.json` version

### Documentation
- The README names the image scanners (Syft, Grype and Grant) and when they run; the release guide says which changes need a deploy and when to switch deploys on ([Releasing](./releasing.md#deploys-and-their-switches))
