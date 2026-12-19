# Pelican Origin Helm Chart

A Helm chart for running a [Pelican](https://pelicanplatform.org) origin on Kubernetes.
An origin makes data you already have, in a filesystem or an S3 bucket, available through a Pelican data federation.
By default the chart joins the [Open Science Data Federation (OSDF)](https://osg-htc.org/services/osdf.html).

To run a cache instead, see [pelican-cache](https://github.com/PelicanPlatform/pelican-cache).

## Before you start

You need:

- Kubernetes 1.24 or later, and Helm 3 or later.
- A DNS name for the origin, and a way for the internet to reach it.
  By default the chart creates a `LoadBalancer` Service on ports 8443 (data) and 443 (web UI and API).
- [cert-manager](https://cert-manager.io/) with an issuer your federation trusts, or a TLS certificate in a Secret.
- A namespace prefix for your data, agreed with your federation.
  See [Choosing a Namespace Prefix](https://docs.pelicanplatform.org/federating-your-data/choosing-namespaces).
- Storage classes for two small volumes: Pelican's database and its logs.

## Quick start

### 1. Create the Secrets

The chart never creates Secrets; it only refers to ones you make.
Every origin needs an issuer key, which is its identity in the federation, and at least one way for an administrator to log in.

```bash
mkdir origin-secrets && cd origin-secrets
docker run --rm -it -v "$PWD:/out" -w /out --entrypoint bash \
  hub.osg-htc.org/pelican_platform/osdf-origin:v26.0.3 -c '
    pelican-server key create --private-key issuer.pem
    pelican-server generate password -o server-web-passwd'

kubectl create secret generic origin-issuer-key --from-file=issuer.pem
kubectl create secret generic origin-web-passwd --from-file=server-web-passwd
```

**Back up `issuer.pem`.**
If you lose it, the federation will not recognize a replacement origin as yours.

### 2. Write a values file

This example serves a directory of public data from an existing volume:

```yaml
# my-values.yaml
serverHostname: origin.example.org
sitename: EXAMPLE_ORIGIN

origin:
  storageType: posix
  exports:
    - FederationPrefix: /example/public
      StoragePrefix: /data
      Capabilities: ["PublicReads", "Listings", "DirectReads"]

storage:
  type: pvc
  readOnly: true
  pvc:
    existingClaim: my-data

issuerKey:
  existingSecret: origin-issuer-key
webPassword:
  existingSecret: origin-web-passwd

logging:
  persistence:
    storageClass: standard
database:
  persistence:
    storageClass: standard
```

The origin requests 4 CPUs and 16 GiB of memory by default.
Set `origin.resources` if your nodes are smaller.

### 3. Install

```bash
helm install my-origin oci://hub.osg-htc.org/pelican_platform/pelican-origin \
  --version 0.1.0 -f my-values.yaml
```

Point DNS for `serverHostname` at the Service's address, then follow the steps Helm prints, which include completing the registration with the federation.

## What to serve

`origin.exports` is copied as is into Pelican's [`Origin.Exports`](https://docs.pelicanplatform.org/parameters#Origin-Exports), so anything documented there works here.

Complete examples:

| Example | Shows |
|---|---|
| [ci/posix-values.yaml](ci/posix-values.yaml) | Public, read-only directory on one node |
| [ci/s3-issuer-values.yaml](ci/s3-issuer-values.yaml) | Private S3 bucket, with tokens issued to a group |
| [ci/multiuser-values.yaml](ci/multiuser-values.yaml) | Several filesystems, accessed as each user, with an sssd sidecar |

### Files (`posix`)

`storage` mounts one volume, at `/data` by default:

- `type: pvc` uses `existingClaim`, or creates a new, empty volume.
- `type: hostPath` uses a directory on the node; set `nodeSelector` to pick the node.
  If the node mounts filesystems below that directory, set `storage.mountPropagation: HostToContainer`.

For more than one volume, use `extraVolumes` and `extraVolumeMounts`.
The chart rejects a `StoragePrefix` that is not on a mounted volume, because data written there would be lost on restart.

Files are read and written as the `xrootd` user (UID and GID 10940), which needs access to them.
If `xrootd` cannot write to a volume, one fix is to have Kubernetes change the volume's group:

```yaml
podSecurityContext:
  fsGroup: 10940
  fsGroupChangePolicy: OnRootMismatch
```

This changes the group of **every existing file** on volumes that support it, so do not use it on data shared with other systems.

With `origin.multiuser: true`, files are accessed as the user that the token maps to instead.
Those users must exist inside the container.

### S3 (`s3`)

Set `origin.s3.serviceUrl` and name the bucket in each export's `S3Bucket`.
For a private bucket, put the credentials in a Secret and name it in `origin.s3.existingSecret`:

```bash
kubectl create secret generic origin-bucket-keys \
  --from-file=access.key --from-file=secret.key
```

All exports share those credentials.
To give an export its own, mount them with `extraVolumes` and set that export's `S3AccessKeyfile` and `S3SecretKeyfile`.

`s3` ignores `origin.s3.region` ([known issue](https://github.com/PelicanPlatform/xrootd-s3-http/issues/67)): it signs requests for `us-east-1`, or for `<region>` if the endpoint's hostname starts with `s3.<region>.`.

### Other backends

The remaining storage types are configured through `extraPelicanConfig`.
In Pelican v26.0.3, `s3v2` fails to upload objects smaller than 5 MiB; use `s3` if you need writes.

## Controlling access

An export with `PublicReads` needs no token to read.
Everything else needs a token from an issuer that the origin trusts.

To have the origin issue tokens itself, set `issuer.enabled` and describe who may do what in `issuer.authorizationTemplates`.
This requires OIDC login:

```yaml
oidc:
  enabled: true
  existingSecret: origin-oidc    # keys: client.id, client.secret
  adminGroups: ["origin-admins"]
```

Register `https://<serverHostname>/api/v1.0/auth/oauth/callback` as the callback URL with your OIDC provider, which is CILogon unless you change `OIDC.Issuer` in `extraPelicanConfig`.

`oidc.adminUsers` takes Pelican usernames, as shown on the user's profile page in the web UI.
CILogon identifiers such as `http://cilogon.org/serverA/users/12345` stopped working in Pelican v7.27, and the chart rejects them.

## Startup

While starting, the origin connects to itself at `https://<serverHostname>`, and exits if it cannot within `server.startupTimeout` (60 seconds).
Kubernetes then restarts it, so a new origin normally restarts a few times until its DNS name, load balancer and certificate are ready.

If it never succeeds:

- **The name works from outside the cluster but not from the pod.**
  Some load balancers cannot be reached from the pods behind them.
  Set `server.resolveHostnameLocally: true`.
- **You added a `readinessProbe`.**
  Kubernetes sends no traffic to a pod that is not ready, which can include the origin's connection to itself.
  Remove the probe, or also set `server.resolveHostnameLocally: true`.

If your certificate comes from a private CA, mount the CA certificate as a `.crt` file in `/certs` using `extraVolumes` and `extraVolumeMounts`.
`TLSSkipVerify` is not enough, because the XRootD backends do not honor it when checking tokens.

## Logs

Logs go to `/var/log/pelican/pelican.log` on the logging volume, and Pelican rotates them itself:

```bash
kubectl exec deploy/my-origin-pelican-origin -c pelican-origin -- tail -f /var/log/pelican/pelican.log
```

Set `logging.persistence.enabled: false` to send them to `kubectl logs` instead.

## Upgrading and uninstalling

- The origin runs as a single pod, so upgrades and configuration changes cause a short outage.
  Transfers get up to `origin.shutdownTimeoutSeconds` (75 seconds) to finish first.
- `helm uninstall` keeps the volumes the chart created.
  Installing again with the same release name reuses them.
- Settings changed in the web UI are lost when the pod restarts; make lasting changes in your values file.
- Changing a Secret does not restart the origin; use `kubectl rollout restart`.

To replace the issuer key without an interruption, add the new key to the Secret as a second `.pem` file.
All keys in the Secret are trusted, and the first in alphabetical order signs new tokens.

## Values

[values.yaml](values.yaml) describes every setting.
These are required:

| Value | Description |
|---|---|
| `serverHostname` | Public DNS name of the origin |
| `sitename` | Display name in the federation; for the OSDF, the Topology resource name |
| `origin.storageType` | Storage backend |
| `origin.exports` | Namespaces to export |
| `storage.*` | Where the data is (`posix` and `posixv2` only, unless you mount your own volumes) |
| `issuerKey.existingSecret` | Secret with the issuer key |
| `webPassword.existingSecret` or `oidc.*` | How administrators log in |
| `logging.persistence.storageClass` | Or `existingClaim`, or `enabled: false` |
| `database.persistence.storageClass` | Or `existingClaim` |
| `tls.*` | Only if your cert-manager issuer is not a ClusterIssuer named `letsencrypt-prod` |

For any other [Pelican parameter](https://docs.pelicanplatform.org/parameters), use `extraPelicanConfig`, which overrides everything the chart sets:

```yaml
extraPelicanConfig:
  Monitoring:
    StorageWarningThreshold: 90
```

For a federation other than the OSDF, set `federation.discoveryUrl`, and set `origin.image.repository` to `hub.osg-htc.org/pelican_platform/origin`.

## Development

```bash
ci/test.sh    # lints and renders the chart; needs only helm
ci/e2e.sh     # installs it in a throwaway k3s cluster with a test federation;
              # needs docker, kubectl, helm and openssl, and takes a few minutes
```

To release, bump `version` in `Chart.yaml`, push a matching tag (`v0.1.0` for version `0.1.0`), and run the "Promote Helm Chart" workflow once the tag's build passes.
See [.github/workflows/README.md](.github/workflows/README.md).
