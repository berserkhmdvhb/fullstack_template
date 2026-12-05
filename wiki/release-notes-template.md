# Release Notes — v4.2.1

> Fill this in at tag time. The category bodies are pre-filled from the `[4.2.1]` and `[4.2.0]` blocks of
> [`CHANGELOG.md`](../CHANGELOG.md) — copy them into the GitHub release, then set the tag, date, and
> image tag. Tag policy and the release pipeline are in [`versioning.md`](./versioning.md) and
> [`releasing.md`](./releasing.md).

**Tag:** `v4.2.1`
**Date:** YYYY-MM-DD *(set to the day the release pull request is merged)*
**Channel:** main (production)
**Image tag:** `4.2.1-prod-<short-sha>` — the same tag for every image of the release
  (`ghcr.io/<owner>/<repo>/backend`, `…/frontend` and `…/waf`: [`.github/container-images.yml`](../.github/container-images.yml))

---

## Changes

4.2.1 is the first published release with 4.2.0's changes (4.2.0 shipped no images), so read both Upgrading lists before deploying: the [`[4.2.1]` block](../CHANGELOG.md#421--2026-12-05) and the [`[4.2.0]` block](../CHANGELOG.md#420--2026-12-04).

### Bug Fixes

### Security
- OpenSSL CVE-2026-107493, CVE-2026-107494, CVE-2026-107496, CVE-2026-121482, CVE-2026-124709, CVE-2026-84786, CVE-2026-88823, CVE-2026-95691 and CVE-2026-95692 (High) are fixed in the backend and frontend images ([Containerization](./containerization.md#debian-fixes-the-base-has-not-shipped-yet))
- The database, backup and migration Pods run with a read-only root filesystem and no service-account token, and the next deploy restarts the database Pod
- The database, the backups, the migration's wait step and cloudflared read their secrets from mounted files, which closes the CKV_K8S_35 alerts for PostgreSQL, both backup CronJobs and cloudflared ([Database](./database.md))
- The backend and the migration read their secrets from files in `/run/secrets/app` instead of the environment, which closes the last CKV_K8S_35 alerts, and the next deploy restarts the backend Pods
- The IaC scan renders a chart by digest, as a deploy does, so this template reports 0 failed checks (1 suppressed)
- **Before upgrading:** read the Upgrading list of the changelog, since several secret and environment sources change

### Release process
- jq is a pinned tool (1.8.1), and every CI job that runs jq installs it first; a workflow test fails when a job runs jq without the install

### Documentation
