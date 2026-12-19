# Workflows

These follow the release process of [Pelican's own workflows](https://github.com/PelicanPlatform/pelican/blob/main/.github/workflows/README.md): automated builds go to a CI repo, and only charts a person approved reach the release repo.

| Workflow | Runs on | Does |
|---|---|---|
| `ci.yaml` | pull requests, pushes to `main` | Runs `ci/test.sh` |
| `e2e.yaml` | pull requests; called by `publish.yaml` | Runs `ci/e2e.sh` |
| `publish.yaml` | pushes to `main`, `v<X.Y.Z>` tags | Runs `e2e.yaml` and `ci/test.sh`, then pushes to `hub.osg-htc.org/pelican-ci` |
| `promote.yaml` | manual, with a version | After approval, copies that version from `pelican-ci` to `hub.osg-htc.org/pelican_platform` |

`publish.yaml` versions a push to `main` as `<Chart.yaml version>-dev.<run number>+<commit>`, and a tag as the tag without its `v`.
A tag must match `Chart.yaml`, and each release version can be pushed only once.

## Releasing

1. Bump `version` in `Chart.yaml` (and `appVersion`, for a new Pelican release), and merge.
1. Push the tag `v<version>` on that commit, and wait for `publish.yaml` to pass.
1. Run "Promote Helm Chart" with the version.
   A reviewer for `chart-promotion` must approve it; the run summary shows the digest to be copied.

## Required repository configuration

Registry credentials are environment secrets, so that only the jobs that use them can read them.
Each environment's deployment branch or tag policy is what restricts its credentials to the intended refs, so those policies are part of the security model.

| Environment | Used by | Deployment refs | Contents |
|---|---|---|---|
| `harbor-ci` | `publish.yaml` | branch `main`; tags `v[0-9]*.[0-9]*.[0-9]*` and `v[0-9]*.[0-9]*.[0-9]*-rc.[0-9]*` | `PELICAN_HARBOR_PUSH_*`: push on `pelican-ci` |
| `chart-promotion` | `promote.yaml`, `approve` job | branch `main` | Required reviewers, the same as Pelican's `image-promotion`; no secrets |
| `harbor-promote` | `promote.yaml`, `promote` job | branch `main` | `PELICAN_HARBOR_PUSH_*`: pull on `pelican-ci`, push on `pelican_platform` |

`PELICAN_HARBOR_PUSH_*` means the pair `PELICAN_HARBOR_PUSH_USER` and `PELICAN_HARBOR_PUSH_PASSWORD`.
None of these credentials may also be repository or organization secrets, or any job could read them.
