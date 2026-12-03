# Release Notes — v4.1.0

> Fill this in at tag time. The category bodies are pre-filled from the `[4.1.0]` block of
> [`CHANGELOG.md`](../CHANGELOG.md) — copy them into the GitHub release, then set the tag, date, and
> image tag. Tag policy and the release pipeline are in [`versioning.md`](./versioning.md) and
> [`releasing.md`](./releasing.md).

**Tag:** `v4.1.0`
**Date:** YYYY-MM-DD *(set to the day the release pull request is merged)*
**Channel:** main (production)
**Image tag:** `4.1.0-prod-<short-sha>` — the same tag for every image of the release
  (`ghcr.io/<owner>/<repo>/backend`, `…/frontend` and `…/waf`: [`.github/container-images.yml`](../.github/container-images.yml))

---

## Changes

Every adopter action is in the Upgrading list of the [`[4.1.0]` block](../CHANGELOG.md#410--2026-12-03); read it before deploying.

### New Features
- Four optional deploy settings per environment, as GitHub environment variables: `EDGE_MODE`, `TRUSTED_PROXY_CIDRS` (or a secret), `TRUST_CF_CONNECTING_IP` and `SECRET_STORE_NAME`; empty, the committed values decide ([Cloudflare Setup, 9.3](./cloudflare-setup.md#93-edge_domain-and-the-apps-settings))
- The identifying deploy values can be environment secrets, read as `secrets.NAME || vars.NAME`, so existing variables keep working ([Platform Setup](./platform-setup.md#secret-or-variable))

### Bug Fixes
- DNS egress reaches NodeLocal DNSCache as well as kube-dns: where the cache runs, lookups timed out and the Cloudflare connector never became ready

### Security
- On a public repository, values derived from the deploy secrets are masked before the cluster login, and error lines, the deployments page and the public smoke report no longer show a host ([Security, public repositories](./security.md#public-repositories-logs-summaries-and-the-deployments-page))
- `release.yml` passes the deploy secrets to the called `deploy.yml` by name; the hardening lint allows exactly that call

### Kubernetes
- The default DNS peer of the chart's egress policies and of `deploy/cloudflared/networkpolicy.yaml` is `k8s-app` in (`kube-dns`, `node-local-dns`); a `networkPolicy.dns.podSelector` you set replaces it as before
- **Before upgrading:** if you run the Cloudflare tunnel, re-apply `deploy/cloudflared/networkpolicy.yaml`
