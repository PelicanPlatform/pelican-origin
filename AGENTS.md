# AGENTS.md — Context for AI Coding Agents

A Helm chart that runs a [Pelican](https://pelicanplatform.org) origin.
[README.md](README.md) is the user documentation; this file records why the chart is the way it is.

## Where it came from

- **Structure, value names, and validation style** follow [pelican-cache](https://github.com/PelicanPlatform/pelican-cache).
  Keep the two consistent where they overlap.
- **Origin configuration** follows `manifests/base/pelican-origin-v4` in `opensciencegrid/tiger-osg-config`.

## Deliberate differences

From the v4 Kustomize base:

- **Not privileged.** The default container capabilities are enough, including for `multiuser`.
- **No `Server.EnablePKCS11`.** The v26.0.3 image lacks `p11-kit-client`, so the setting silently does nothing.
  With that package installed, XRootD fails to start: Pelican's p11proxy rejects the protocol version used by p11-kit 0.26.
- **TLS is mounted at `/etc/pelican/cert-orig`**, as in pelican-cache, so that `/etc/pelican/certificates` stays writable.
  The connection broker creates a CA there.
- **pprof is off, and no admin groups are set.** Those were OSDF operations choices.

From pelican-cache:

- **No logrotate sidecar.** Pelican v26 rotates its own logs.
- **The issuer key Secret is mounted as a directory**, so it can hold several keys during a rotation.
- **`extraPelicanConfig` is a separate, later file**, so it can override nested keys without creating duplicates.
- **Logs and the database cannot share the data volume**, because the origin exports that volume.

## Behavior to preserve

- `origin.exports` and `issuer.authorizationTemplates` are passed through verbatim.
  Do not introduce chart-specific names for their fields.
- Only the types listed in the `pelican-origin.usesXrootd` helper listen on `server.originPort`.
  The others serve data on `server.webPort`.
- There is no default readiness probe, because the origin must reach itself through its Service in order to start.
- Secrets are referenced, never created.

## Publishing

Charts go to `pelican-ci` automatically and reach `pelican_platform` only through an approved promotion, which copies the CI artifact by digest.
See [.github/workflows/README.md](.github/workflows/README.md).

## Making changes

- Every check in `pelican-origin.validateRequiredValues` has a matching `expect_error` line in `ci/test.sh`.
- Check Pelican settings against `docs/parameters.yaml` at the release tag in `appVersion`.
- `ci/test.sh` only renders templates; `ci/e2e.sh` installs the chart in a throwaway k3s cluster with its own federation and moves data through it.
  Run both before pushing; CI runs the E2E test on every pull request and before every publish.
- When a feature needs a running origin to check, add it to `ci/e2e.sh` and the values in `ci/e2e/`.
- The E2E test must never reach a real federation.
  The default `osdf-origin` image uses the OSDF's production redirector and monitoring hosts whatever the discovery URL, so the test runs the `origin` image, and its pods have no route out of the cluster.
- The E2E test never disables TLS verification: every component trusts the test CA instead.
  A test that only passes with `TLSSkipVerify` is hiding a problem users will have with private CAs.
