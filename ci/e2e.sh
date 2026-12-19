#!/usr/bin/env bash
# End-to-end test of the chart.  Starts a throwaway k3s cluster in Docker,
# with cert-manager, a test CA, a federation (a director and a registry) and
# an S3 server; installs the chart several ways (ci/e2e/*-values.yaml); and
# moves data through the federation with the Pelican client.  Then it
# upgrades, uninstalls and reinstalls one origin, to check that its data and
# registration survive.
#
# The cluster's pods cannot reach anything outside it, so the test cannot
# touch a real federation.
#
# Every connection verifies TLS: the federation, the origins, the S3 server
# and the client all trust the test CA, which the origins get from /certs as
# the README tells users with a private CA to do.
#
# Needs docker, kubectl, helm and openssl.
#   E2E_KEEP=1   leave the cluster running afterwards, for debugging
#   E2E_CLUSTER  name of the k3s container (default: pelican-origin-e2e)
set -euo pipefail
cd "$(dirname "$0")/.."

K3S_IMAGE=rancher/k3s:v1.33.6-k3s1
CERT_MANAGER_VERSION=v1.18.2
CLUSTER="${E2E_CLUSTER:-pelican-origin-e2e}"
NS=e2e
POD_CIDR=10.42.0.0/16  # k3s default
FED="fed.${NS}.svc.cluster.local"
RELEASES=(posix posixv2 s3 s3v2 multiuser multiuserv2)

# The image the origins run; the federation and client use it too.
IMAGE=$(helm template e2e . -f ci/e2e/common-values.yaml -f ci/e2e/posix-values.yaml \
  | awk '$1 == "image:" {gsub(/"/, "", $2); print $2; exit}')

WORK=$(mktemp -d)
export KUBECONFIG="${WORK}/kubeconfig"

log() { printf '\n=== %s\n' "$*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# eventually <seconds> <command...>: retries the command until it succeeds,
# and shows the output of the last attempt if it never does.
eventually() {
  local deadline=$((SECONDS + $1))
  shift
  until "$@" > /dev/null 2>&1; do
    if ((SECONDS >= deadline)); then
      echo "Timed out waiting for: $*" >&2
      "$@" >&2 || true
      return 1
    fi
    sleep 5
  done
}

diagnostics() {
  log "Diagnostics"
  kubectl -n "${NS}" get pods,svc,pvc,certificates -o wide
  kubectl -n "${NS}" get events --sort-by=.lastTimestamp | tail -n 40
  local d
  for d in $(kubectl -n "${NS}" get deploy -o name); do
    log "${d}"
    kubectl -n "${NS}" logs "${d}" --all-containers --tail=80
    kubectl -n "${NS}" logs "${d}" --all-containers --previous --tail=40 2> /dev/null
  done
  for d in "${RELEASES[@]}"; do
    log "${d}: /var/log/pelican/pelican.log"
    kubectl -n "${NS}" exec "deploy/${d}-pelican-origin" -c pelican-origin -- \
      tail -n 80 /var/log/pelican/pelican.log 2> /dev/null
  done
}

cleanup() {
  local status=$?
  set +e
  if ((status != 0)) && [[ -s "${KUBECONFIG}" ]]; then
    diagnostics
  fi
  if [[ -n "${E2E_KEEP:-}" ]]; then
    echo "Left ${CLUSTER} running: export KUBECONFIG=${KUBECONFIG}"
  else
    docker rm -f -v "${CLUSTER}" > /dev/null 2>&1
    rm -rf "${WORK}"
  fi
  exit "${status}"
}
trap cleanup EXIT

# Commands in the client pod, and in an origin's container
client() { kubectl -n "${NS}" exec client -- "$@"; }
origin() {
  local release=$1
  shift
  kubectl -n "${NS}" exec "deploy/${release}-pelican-origin" -c pelican-origin -- "$@"
}
host() { echo "$1-pelican-origin.${NS}.svc.cluster.local"; }

# namespace_issuer <release>: the token issuer the director advertises for
# the release's namespace; empty until the origin has registered and
# advertised it.
namespace_issuer() {
  client curl -sS -D - -o /dev/null "https://${FED}/api/v1.0/director/origin/e2e/$1/" \
    | tr -d '\r' \
    | awk -F'issuer=' 'tolower($1) == "x-pelican-authorization: " {split($2, a, ","); print a[1]; exit}'
}

# token <release> [subject]: has the origin sign a token for its whole
# namespace, with its own key and as the namespace's issuer, and stores it in
# the client pod as /tmp/<release>.tok.  Fails until the director knows the
# namespace.
token() {
  local issuer
  issuer=$(namespace_issuer "$1")
  [[ -n "${issuer}" ]] || return 1
  origin "$1" pelican-server origin token create --issuer "${issuer}" \
    --audience https://wlcg.cern.ch/jwt/v1/any --subject "${2:-alice}" \
    --scope storage.read:/ --scope storage.create:/ --scope storage.modify:/ \
    --lifetime 3600 2> /dev/null | tail -n 1 \
    | kubectl -n "${NS}" exec -i client -- sh -c "cat > /tmp/$1.tok"
}

# HTTP status of a request through the director; without a token, unless the
# extra curl arguments give one
director_status() {
  local method=$1 path=$2
  shift 2
  client curl -sS -L -o /dev/null -w '%{http_code}' -X "${method}" "$@" \
    "https://${FED}/api/v1.0/director/origin${path}"
}

install_release() {
  helm install "$1" . -n "${NS}" -f ci/e2e/common-values.yaml -f "ci/e2e/$1-values.yaml" > /dev/null
}

log "Starting k3s (${K3S_IMAGE}) as ${CLUSTER}"
if docker container inspect "${CLUSTER}" > /dev/null 2>&1; then
  fail "a container named ${CLUSTER} already exists; remove it or set E2E_CLUSTER"
fi
docker pull -q "${K3S_IMAGE}" > /dev/null
# Without "--dns-search .", pods inherit the host's DNS search domain, and look
# up even in-cluster names outside the cluster, which hangs (see below).
docker run -d --name "${CLUSTER}" --dns-search . --privileged --tmpfs /run --tmpfs /var/run \
  -p 127.0.0.1::6443 "${K3S_IMAGE}" server --disable traefik --disable metrics-server \
  --tls-san 127.0.0.1 > /dev/null
port=$(docker port "${CLUSTER}" 6443/tcp | head -n 1 | sed 's/.*://')
eventually 120 docker exec "${CLUSTER}" test -s /etc/rancher/k3s/k3s.yaml
docker exec "${CLUSTER}" cat /etc/rancher/k3s/k3s.yaml \
  | sed "s#https://127.0.0.1:6443#https://127.0.0.1:${port}#" > "${KUBECONFIG}"
eventually 120 kubectl wait --for=condition=Ready node --all --timeout=5s

# Cut the pods off from everything outside the cluster, so that no mistake in
# the test can reach a real federation.  (The node still pulls images.)  The
# chart's NetworkPolicy allows all egress, and another policy could not take
# that away, so this has to be done on the node.
docker exec "${CLUSTER}" /bin/aux/iptables -t mangle -I FORWARD \
  -s "${POD_CIDR}" ! -d "${POD_CIDR}" -j DROP

# Pull the big image while cert-manager starts.
docker exec "${CLUSTER}" crictl pull "${IMAGE}" > /dev/null &
pull=$!

log "Installing cert-manager ${CERT_MANAGER_VERSION} and the test CA"
kubectl apply -f "https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml" > /dev/null
kubectl -n cert-manager wait --for=condition=Available deploy --all --timeout=300s > /dev/null
# The webhook takes a little longer than its Deployment to accept requests.
eventually 120 kubectl apply -f ci/e2e/ca.yaml
kubectl -n cert-manager wait --for=condition=Ready certificate/e2e-ca --timeout=120s > /dev/null

log "Creating the namespace, its secrets, the federation, the S3 server and the client"
kubectl create namespace "${NS}" > /dev/null
kubectl -n cert-manager get secret e2e-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > "${WORK}/ca.crt"
kubectl -n "${NS}" create configmap e2e-ca --from-file=ca.crt="${WORK}/ca.crt" > /dev/null
for name in fed "${RELEASES[@]}"; do
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${WORK}/${name}.pem" 2> /dev/null
  kubectl -n "${NS}" create secret generic "${name}-issuer-key" --from-file=issuer.pem="${WORK}/${name}.pem" > /dev/null
done
kubectl -n "${NS}" create secret generic e2e-oidc --from-literal=client.id=e2e \
  --from-literal=client.secret="$(openssl rand -hex 16)" > /dev/null
kubectl -n "${NS}" create secret generic e2e-s3 --from-literal=access.key=e2e \
  --from-literal=secret.key="$(openssl rand -hex 16)" > /dev/null

wait "${pull}" || fail "could not pull ${IMAGE}"
apply() { sed "s#@IMAGE@#${IMAGE}#g" "ci/e2e/$1.yaml" | kubectl -n "${NS}" apply -f - > /dev/null; }
apply client
apply s3
kubectl -n "${NS}" wait --for=condition=Ready pod/client --timeout=300s > /dev/null

# Pelican makes its own password files, as in the README
web_password=$(openssl rand -hex 16)
client sh -c "echo '${web_password}' > /tmp/pw && pelican-server generate password -p /tmp/pw -o /tmp/server-web-passwd" > /dev/null
client cat /tmp/server-web-passwd > "${WORK}/server-web-passwd"
kubectl -n "${NS}" create secret generic e2e-web-password --from-file="${WORK}/server-web-passwd" > /dev/null

# Users for the multi-user origins to map tokens to
for db in passwd group; do
  client cat "/etc/${db}" > "${WORK}/${db}"
done
printf '%s:x:%s:%s::/nonexistent:/sbin/nologin\n' alice 20001 20001 bob 20002 20002 >> "${WORK}/passwd"
printf '%s:x:%s:\n' alice 20001 bob 20002 >> "${WORK}/group"
kubectl -n "${NS}" create configmap e2e-users --from-file="${WORK}/passwd" --from-file="${WORK}/group" > /dev/null

apply federation
kubectl -n "${NS}" rollout status deploy/fed --timeout=300s > /dev/null
kubectl -n "${NS}" rollout status deploy/objectstore --timeout=300s > /dev/null
eventually 180 client curl -fsS "https://${FED}/.well-known/pelican-configuration"

# The request above shows that the client has working DNS and network.
if client curl -s -o /dev/null -m 5 https://hub.osg-htc.org/; then
  fail "pods can reach hosts outside the cluster"
fi

log "Installing the chart: ${RELEASES[*]}"
for release in "${RELEASES[@]}"; do
  install_release "${release}"
done
for release in "${RELEASES[@]}"; do
  kubectl -n "${NS}" rollout status "deploy/${release}-pelican-origin" --timeout=300s > /dev/null
done

client sh -c 'head -c 6M /dev/urandom > /tmp/in.bin'
for release in "${RELEASES[@]}"; do
  url="pelican://${FED}/e2e/${release}"
  log "${release}: write and read back through the federation"
  # The origin is usable once it has registered and the director knows it.
  eventually 300 token "${release}"
  eventually 120 client pelican object put /tmp/in.bin "${url}/in.bin" -t "/tmp/${release}.tok"
  client pelican object get --direct "${url}/in.bin" "/tmp/${release}.bin" -t "/tmp/${release}.tok"
  client cmp /tmp/in.bin "/tmp/${release}.bin"
  client pelican object ls "${url}/" -t "/tmp/${release}.tok" | grep in.bin > /dev/null \
    || fail "${release}: in.bin not listed"

  log "${release}: no token, no write"
  code=$(director_status PUT "/e2e/${release}/denied.bin" -T /tmp/in.bin)
  [[ "${code}" == 401 || "${code}" == 403 ]] || fail "${release}: write without a token got ${code}"
done

log "posix: public reads need no token"
client pelican object get --direct "pelican://${FED}/e2e/posix/in.bin" /tmp/public.bin
client cmp /tmp/in.bin /tmp/public.bin

for release in posixv2 s3 s3v2 multiuser multiuserv2; do
  log "${release}: private reads need a token"
  code=$(director_status GET "/e2e/${release}/in.bin")
  [[ "${code}" == 401 || "${code}" == 403 ]] || fail "${release}: read without a token got ${code}"
done

# HTTP status of a read through the director, with the release's current token
status_with_token() {
  client sh -c "echo \"Authorization: Bearer \$(cat /tmp/$1.tok)\" > /tmp/$1.hdr"
  director_status GET "/e2e/$1/in.bin" --location-trusted -H "@/tmp/$1.hdr"
}
for release in multiuser multiuserv2; do
  log "${release}: an upload belongs to the token's subject, and nobody else can read it if it is private"
  owner=$(origin "${release}" stat -c '%U:%G' /data/in.bin)
  case "${release}:${owner}" in
    multiuser:alice:alice) ;;
    multiuserv2:alice:*) ;;  # takes the group from the token, and ours name none
    *) fail "${release}: alice's upload belongs to ${owner}" ;;
  esac
  origin "${release}" chmod 600 /data/in.bin
  code=$(status_with_token "${release}")
  [[ "${code}" == 200 ]] || fail "${release}: alice reading her own file got ${code}"
  token "${release}" bob
  code=$(status_with_token "${release}")
  # The native backend answers 404 for any file that the user cannot open.
  # Alice just read this one, so it does exist.
  [[ "${code}" == 403 || "${release}:${code}" == multiuserv2:404 ]] \
    || fail "${release}: bob reading alice's private file got ${code}"
  origin "${release}" chmod 644 /data/in.bin
  code=$(status_with_token "${release}")
  [[ "${code}" == 200 ]] || fail "${release}: bob reading a file open to all got ${code}"
done

log "multiuser: the osdf-origin image can be kept from contacting the OSDF"
xrootd_cfg=$(origin multiuser cat /run/pelican/xrootd/origin/xrootd.cfg)
[[ "${xrootd_cfg}" == *"all.export /e2e/multiuser"* ]] || fail "multiuser: unexpected xrootd.cfg"
[[ "${xrootd_cfg}" != *osgstorage.org* ]] || fail "multiuser: XRootD is configured to contact the OSDF"

log "posix: the web UI accepts the password from the Secret"
client curl -fsS -o /dev/null -X POST -H 'Content-Type: application/json' \
  -d "{\"user\": \"admin\", \"password\": \"${web_password}\"}" \
  "https://$(host posix)/api/v1.0/auth/login" \
  || fail "posix: could not log in to the web UI"

log "posixv2: the embedded issuer serves its metadata"
client curl -fsS "https://$(host posixv2)/api/v1.0/issuer/ns/e2e/posixv2/.well-known/openid-configuration" \
  | grep '"issuer"' > /dev/null || fail "posixv2: no issuer metadata"

log "posix: the LoadBalancer Service gets an address"
lb_address() {
  [[ -n "$(kubectl -n "${NS}" get svc posix-pelican-origin -o jsonpath='{.status.loadBalancer.ingress[0].ip}')" ]]
}
eventually 120 lb_address

log "posix: an upgrade that changes the configuration restarts the origin; its data survives"
old_pod=$(kubectl -n "${NS}" get pod -l app.kubernetes.io/instance=posix -o name)
helm upgrade posix . -n "${NS}" -f ci/e2e/common-values.yaml -f ci/e2e/posix-values.yaml \
  --set loggingConfig.level=debug > /dev/null
kubectl -n "${NS}" wait --for=delete "${old_pod}" --timeout=300s > /dev/null
kubectl -n "${NS}" rollout status deploy/posix-pelican-origin --timeout=300s > /dev/null
eventually 300 client pelican object get --direct "pelican://${FED}/e2e/posix/in.bin" /tmp/upgraded.bin
client cmp /tmp/in.bin /tmp/upgraded.bin
origin posix grep -q 'level=debug' /var/log/pelican/pelican.log || fail "posix: no debug logging after the upgrade"

log "posix: uninstalling keeps the PVCs, and a reinstall reuses them"
helm uninstall posix -n "${NS}" --wait > /dev/null
for pvc in data logging database; do
  kubectl -n "${NS}" get pvc "posix-pelican-origin-${pvc}" > /dev/null || fail "posix: PVC ${pvc} was deleted"
done
install_release posix
kubectl -n "${NS}" rollout status deploy/posix-pelican-origin --timeout=300s > /dev/null
eventually 300 client pelican object get --direct "pelican://${FED}/e2e/posix/in.bin" /tmp/reinstalled.bin
client cmp /tmp/in.bin /tmp/reinstalled.bin
eventually 120 token posix
client pelican object put /tmp/in.bin "pelican://${FED}/e2e/posix/again.bin" -t /tmp/posix.tok

log "No container restarted"
restarts=$(kubectl -n "${NS}" get pods \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .status.containerStatuses[*]}{.restartCount}{" "}{end}{"\n"}{end}' \
  | awk '{for (i = 2; i <= NF; i++) if ($i != 0) print $1}')
[[ -z "${restarts}" ]] || fail "restarted: ${restarts}"

log "All end-to-end checks passed"
