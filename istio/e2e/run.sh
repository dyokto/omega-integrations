#!/usr/bin/env bash
# End-to-end check: Istio sidecars take their mTLS identity from omega agent,
# and an AuthorizationPolicy with action CUSTOM asks Omega's AuthZEN PDP.
#
# Needs docker, kind, kubectl and helm. KEEP=1 keeps the cluster.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
cluster="${CLUSTER:-omega-istio}"
omega_version="${OMEGA_VERSION:-0.17.0}"
istio_version="${ISTIO_VERSION:-1.32.1}"
image="ghcr.io/dyokto/omega-istio:dev"

cleanup() {
	status=$?
	if [[ $status -ne 0 ]]; then
		diagnose || true
	fi
	[[ "${KEEP:-}" == 1 ]] || kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
	exit "$status"
}
trap cleanup EXIT

diagnose() {
	echo "=== diagnostics"
	kubectl get pods -A -o wide
	kubectl -n demo describe pods | tail -80
	for app in web client; do
		echo "--- $app omega-sds"
		kubectl -n demo logs "deploy/$app" -c omega-sds --tail=40 || true
		echo "--- $app istio-proxy"
		kubectl -n demo logs "deploy/$app" -c istio-proxy --tail=60 || true
	done
	echo "--- omega agent"
	kubectl -n omega logs daemonset/omega-agent --tail=60 || true
	echo "--- omega-ext-authz"
	kubectl -n omega logs deploy/omega-ext-authz --tail=60 || true
}

step() { echo "[e2e] $*"; }
fail() {
	echo "FAIL: $*" >&2
	exit 1
}

step "creating kind cluster $cluster"
kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
kind create cluster --name "$cluster" --wait 120s >/dev/null

step "building $image"
docker build -q -t "$image" "$here" >/dev/null
kind load docker-image "$image" --name "$cluster" >/dev/null

step "installing Omega $omega_version"
helm repo add omega https://dyokto.github.io/omega --force-update >/dev/null
helm repo add istio https://istio-release.storage.googleapis.com/charts --force-update >/dev/null
helm install omega omega/omega --version "$omega_version" --namespace omega --create-namespace \
	--values "$here/deploy/omega-values.yaml" --wait --timeout 5m >/dev/null
kubectl -n omega rollout status daemonset/omega-agent --timeout=180s >/dev/null

step "installing Istio $istio_version"
helm install istio-base istio/base --version "$istio_version" --namespace istio-system \
	--create-namespace --wait >/dev/null
helm install istiod istio/istiod --version "$istio_version" --namespace istio-system \
	--values "$here/deploy/istiod-values.yaml" --wait --timeout 5m >/dev/null

step "deploying omega-ext-authz and the demo"
kubectl apply -f "$here/deploy/ext-authz.yaml" >/dev/null
kubectl -n omega rollout status deploy/omega-ext-authz --timeout=120s >/dev/null
kubectl apply -f "$here/e2e/demo.yaml" >/dev/null
for app in web client intruder outsider; do
	kubectl -n demo rollout status "deploy/$app" --timeout=240s >/dev/null
done

# HTTP status of a request from the curl container of deploy/$1.
status_from() {
	local app="$1"
	shift
	kubectl -n demo exec "deploy/$app" -c curl -- \
		curl --silent --output /dev/null --write-out '%{http_code}' --max-time 10 "$@" || true
}

expect_status() {
	local want="$1" app="$2"
	shift 2
	local got=""
	for _ in $(seq 1 20); do
		got="$(status_from "$app" "$@")"
		[[ "$got" == "$want" ]] && break
		sleep 3
	done
	[[ "$got" == "$want" ]] || fail "$app $* returned $got, want $want"
	echo "  ok: $app $* -> $got"
}

step "checking the certificate web's sidecar serves"
root_pem="$(kubectl get --raw /api/v1/namespaces/omega/services/omega-server:8080/proxy/v1/bundle)"
omega_root_serial="$(openssl x509 -noout -serial <<<"$root_pem" | cut -d= -f2 | tr 'A-F' 'a-f' | sed 's/^0*//')"
istiod_root_serial="$(kubectl -n demo get configmap istio-ca-root-cert -o jsonpath='{.data.root-cert\.pem}' |
	openssl x509 -noout -serial | cut -d= -f2 | tr 'A-F' 'a-f' | sed 's/^0*//')"
[[ -n "$omega_root_serial" && "$omega_root_serial" != "$istiod_root_serial" ]] ||
	fail "Omega's root ($omega_root_serial) is not distinct from istiod's ($istiod_root_serial)"
certs="$(kubectl -n demo exec deploy/web -c istio-proxy -- pilot-agent request GET certs)"
# The TLS context that holds the workload certificate, as opposed to the one
# istio-agent uses to reach istiod.
workload_context='[.certificates[] | select(any(.cert_chain[]?.subject_alt_names[]?; .uri != null))]'
uri="$(jq -r "$workload_context | [.[].cert_chain[].subject_alt_names[]?.uri // empty] | first" <<<"$certs")"
[[ "$uri" == "spiffe://cluster.local/ns/demo/sa/web" ]] || fail "web's sidecar serves $uri"
echo "  ok: web's sidecar serves $uri"
ca_serials="$(jq -r "$workload_context | [.[].ca_cert[]?.serial_number] | unique | .[]" <<<"$certs" |
	sed 's/^0*//')"
grep -qx "$omega_root_serial" <<<"$ca_serials" ||
	fail "web's sidecar does not trust Omega's root $omega_root_serial (has: $ca_serials)"
if grep -qx "$istiod_root_serial" <<<"$ca_serials"; then
	fail "web's sidecar still trusts istiod's root for workload traffic"
fi
echo "  ok: web's sidecar validates peers with Omega's root only"

step "checking requests"
expect_status 200 client http://web.demo/get
expect_status 403 client --request POST http://web.demo/post
expect_status 403 client http://web.demo/headers
expect_status 403 intruder http://web.demo/get

# The server sidecar forwards the verified client identity in XFCC.
xfcc="$(kubectl -n demo exec deploy/client -c curl -- curl --silent --max-time 10 http://web.demo/get |
	jq -r '.headers["X-Forwarded-Client-Cert"][0] // empty')"
grep -q 'URI=spiffe://cluster.local/ns/demo/sa/client' <<<"$xfcc" ||
	fail "web did not see the client's Omega identity: $xfcc"
echo "  ok: web saw the client as spiffe://cluster.local/ns/demo/sa/client"

# A sidecar with an istiod-issued certificate cannot complete the handshake.
got="$(status_from outsider http://web.demo/get)"
[[ "$got" != 200 && "$got" != 403 ]] || fail "outsider with an istiod identity got $got"
echo "  ok: outsider with an istiod-issued identity is rejected at TLS ($got)"

decisions="$(kubectl -n omega logs deploy/omega-ext-authz)"
grep -q 'subject=spiffe://cluster.local/ns/demo/sa/intruder' <<<"$decisions" ||
	fail "omega-ext-authz did not ask about the intruder"
echo "  ok: the PDP was asked about the intruder by its SPIFFE ID"

echo
echo "[e2e] success - Istio mTLS identities come from omega agent, and Omega's PDP decides"
