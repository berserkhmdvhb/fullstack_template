# Release Notes — v4.0.0

> Fill this in at tag time. The category bodies are pre-filled from the `[4.0.0]` block of
> [`CHANGELOG.md`](../CHANGELOG.md) — copy them into the GitHub release, then set the tag, date, and
> image tag. Tag policy and the release pipeline are in [`versioning.md`](./versioning.md) and
> [`releasing.md`](./releasing.md).

**Tag:** `v4.0.0`
**Date:** YYYY-MM-DD *(set to the day the release pull request is merged)*
**Channel:** main (production)
**Image tag:** `4.0.0-prod-<short-sha>` — the same tag for every image of the release
  (`ghcr.io/<owner>/<repo>/backend`, `…/frontend` and `…/waf`: [`.github/container-images.yml`](../.github/container-images.yml))

---

## Changes

Every adopter action is in the Upgrading list of the [`[4.0.0]` block](../CHANGELOG.md#400--2026-11-30); read it before deploying.

### New Features
- An optional `api` host (`EDGE_API_HOST`) and one hostname per environment, composed from `EDGE_DOMAIN` at deploy time
- A weekly, read-only live-drift check ([CI/CD, Live drift](./ci-cd.md#live-drift))
- Service level objectives with multiwindow burn-rate alerts, new alerts with a runbook link, and opt-in Grafana dashboards
- `monitoring.flavour: prometheus-operator | gmp`, with GMP rules split into `Rules` and `ClusterRules`
- The WAF as an image this repository builds, fetching nothing at runtime; its upstream is configurable
- AuthN `AUTH_MODE=oidc`, request safety, trusted client IP resolution and typed settings
- Opt-in tracing, Redis rate-limit storage and CSP reports; optional native arm64 images
- release-please cuts the releases; a pre-release tag never deploys to production
- A signed chart and a provenance list in each release; optional pull request previews
- A curated documentation site, governance files, architecture decision records and a threat model
- Image structure checks, an accessibility gate, Lighthouse budgets and kind tests of the deployed release

### Bug Fixes
- A write's response no longer goes out before its commit
- Deploys: verify finds the release's Pods whatever its name, a failed migration no longer rolls back the next deploy, and every Helm wait is below the rollout deadline
- The WAF no longer turns a Pod's shutdown into a 503, refuses `PATCH` / `DELETE`, or runs out of memory at startup on a large node
- Gateway identity headers count only from the auth proxy
- The release OpenVEX no longer claims `not_affected` for fixable findings
- Backup CronJob names fit a long release name; backups run on any storage class
- The full list is the `Fixed` section of the [`[4.0.0]` block](../CHANGELOG.md#400--2026-11-30)

### Breaking Changes
- The API docs moved to `/api/docs` and the schema to `/api/openapi.json`
- API error bodies are RFC 9457 `application/problem+json`
- Migrations run before the app, not inside it
- Metrics are served on their own port (`config.METRICS_PORT`, `9102`); scrapers must target it
- The nginx static tier is removed (backend 8000, frontend 3000 only)
- Values: `waf.envoyImage` / `waf.wasmImage` removed, `postgresql.image` and `clientImage` are `{repository, tag, digest}`, `externalDatabase.port` removed, a second secret source fails the render
- `secrets.externalSecret.remoteKeys` is replaced by `keys` and `remoteKeyTemplate`
- The chart needs Kubernetes 1.34 or later and no longer creates its namespaces or quota (a one-time admin bootstrap does)
- pnpm replaces npm, prek runs the git hooks, and the developer toolchain moves to mise
- The changelog moved to `CHANGELOG.md` at the repository root
- Each with its migration step: the Upgrading list of the [`[4.0.0]` block](../CHANGELOG.md#400--2026-11-30)

### Security
- Kerberos and glibc CVEs fixed in the images before their distroless bases ship the fix ([Containerization](./containerization.md#debian-fixes-the-base-has-not-shipped-yet))
- The distroless bases' signatures are verified before the build
- A `main` ruleset with no bypass actor; production rules and placeholders the deploy refuses
- Gateway headers trusted only from the auth proxy; a stricter `form-action` in the CSP of the pages and the API docs

### Kubernetes
- Every third-party image in the chart is pinned by digest; rolling updates, resources and graceful shutdown are set
- External Secrets is the app Secret's source in dev, qa and production ([GKE Cluster Setup](./gke-cluster-setup.md#14-the-apps-secrets-external-secrets-with-secret-manager))
- Edge modes with a NetworkPolicy per mode; the `cloudflared` connector ships as files
- kubeconform validates every render offline; `helm test` behind `tests.enabled`
- **Before upgrading:** re-run `scripts/k8s-bootstrap.sh <env>` and set up External Secrets (the Upgrading list of the [`[4.0.0]` block](../CHANGELOG.md#400--2026-11-30))

### Supply Chain
- Images are built, scanned, signed and attested by one reusable workflow; pushes, signing and attestations run on `main` and `v*` tags only, never in a pull request
- Release builds use no build cache; the release carries the SBOMs, the VEX, the digests and a provenance list
- A weekly re-scan of the running and released images; Renovate, a pin refresh and a blocking pin-drift check; OpenSSF Scorecard
- CI moved from GitLab CI to GitHub Actions; the frozen `infra/security/*.sh` scripts were re-baselined once, and new logic lives under `infra/security/local/`
