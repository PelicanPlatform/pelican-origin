#!/usr/bin/env bash
# Offline checks of the chart: renders every example, and confirms that bad
# values are rejected with a useful message.  Needs only helm.
set -euo pipefail
cd "$(dirname "$0")/.."

status=0
fail() { echo "FAIL: $*"; status=1; }

for values in ci/*-values.yaml; do
  if helm lint --strict . -f "$values" >/dev/null && helm template test . -f "$values" >/dev/null; then
    echo "ok: $values renders"
  else
    fail "$values does not render"
  fi
done

# expect_line <description> <yes|no> <fixed string> <helm args...>
expect_line() {
  local description="$1" want="$2" text="$3" got=no
  shift 3
  local rendered
  rendered="$(helm template test . "$@")"
  if grep -qF -- "$text" <<<"$rendered"; then got=yes; fi
  if [[ "$got" == "$want" ]]; then echo "ok: $description"; else fail "$description"; fi
}

# expect_error <expected message> <helm args...>
expect_error() {
  local message="$1" output
  shift
  if output="$(helm template test . "$@" 2>&1)"; then
    fail "rendered, but should have been rejected: $message"
  elif grep -qF -- "$message" <<<"$output"; then
    echo "ok: rejected: $message"
  else
    fail "expected \"$message\" but got: $output"
  fi
}

posix=(-f ci/posix-values.yaml)
s3=(-f ci/s3-issuer-values.yaml)
multiuser=(-f ci/multiuser-values.yaml)

expect_line "XRootD backends expose the data port" yes "containerPort: 8443" "${posix[@]}"
expect_line "native backends do not expose the data port" no "port: 8443" "${posix[@]}" --set origin.storageType=posixv2
expect_line "S3 credentials are configured" yes "S3AccessKeyfile: /etc/pelican/s3/access.key" "${s3[@]}"
expect_line "logs go to a file by default" yes "LogLocation:" "${posix[@]}"
expect_line "logs go to the container output without a logging volume" no "LogLocation:" "${posix[@]}" --set logging.persistence.enabled=false
expect_line "an existing TLS secret replaces the Certificate" no "kind: Certificate" "${multiuser[@]}"
expect_line "hostNetwork removes the Service" no "kind: Service" "${posix[@]}" --set hostNetwork=true

expect_error "serverHostname must be nonempty"
expect_error "serverHostname must be a bare hostname" "${posix[@]}" --set serverHostname=https://a.example.org
expect_error "sitename must be nonempty" "${posix[@]}" --set sitename=
expect_error "origin.storageType must be one of" "${posix[@]}" --set origin.storageType=nfs
expect_error "origin.s3.serviceUrl must be nonempty" "${s3[@]}" --set origin.s3.serviceUrl=
expect_error "origin.multiuser requires" "${s3[@]}" --set origin.multiuser=true
expect_error "origin.exports must contain at least one export" "${posix[@]}" --set-json 'origin.exports=[]'
expect_error "origin.exports[0].FederationPrefix must be set" "${posix[@]}" --set 'origin.exports[0].FederationPrefix=example'
expect_error "origin.exports[0].Capabilities must be nonempty" "${posix[@]}" --set-json 'origin.exports=[{"FederationPrefix":"/a","StoragePrefix":"/data"}]'
expect_error "must be at or below a mounted volume" "${posix[@]}" --set storage.type=none
expect_error "must be at or below a mounted volume" "${posix[@]}" --set storage.mountPath=/dat
expect_error "storage.type must be" "${posix[@]}" --set storage.type=nfs
expect_error "storage.hostPath.path must be nonempty" "${posix[@]}" --set storage.hostPath.path=
expect_error "storage.pvc.storageClass must be nonempty" "${posix[@]}" --set storage.type=pvc
expect_error "logging.persistence.storageClass must be nonempty" "${posix[@]}" --set logging.persistence.storageClass=
expect_error "database.persistence.storageClass must be nonempty" "${posix[@]}" --set database.persistence.storageClass=
expect_error "issuerKey.existingSecret must be nonempty" "${posix[@]}" --set issuerKey.existingSecret=
expect_error "set webPassword.existingSecret or oidc.enabled" "${posix[@]}" --set webPassword.existingSecret=
expect_error "oidc.existingSecret must be nonempty" "${s3[@]}" --set oidc.existingSecret=
expect_error "either oidc.adminUsers or oidc.adminGroups" "${s3[@]}" --set-json 'oidc.adminGroups=[]'
expect_error "is an OIDC subject" "${s3[@]}" --set 'oidc.adminUsers={http://cilogon.org/serverA/users/1}'
expect_error "oidc.enabled must be true when oidc.adminUsers" "${posix[@]}" --set 'oidc.adminGroups={a}'
expect_error "oidc.enabled must be true when issuer.enabled" "${posix[@]}" --set issuer.enabled=true
expect_error "issuer.enabled must be true" "${s3[@]}" --set issuer.enabled=false
expect_error "choose exactly one TLS source" "${posix[@]}" --set tls.existingSecret=a
expect_error "tls.existingSecret must be nonempty" "${posix[@]}" --set tls.certManager.enabled=false

exit $status
