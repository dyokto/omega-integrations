#!/usr/bin/env bash
# e2e.sh: a Linkerd proxy takes its mesh identity from omega agent.
#
# In a kind cluster: installs Omega (released chart) with the SPIFFE CSI
# driver and the agent's Kubernetes workload attestor, installs Linkerd
# with Omega's root added to its trust anchors, runs ext-server with a
# Linkerd proxy in mesh expansion mode that fetches its X.509-SVID from
# omega agent, and checks from injected clients that the proxy serves
# that SVID, that clients verify it, and that Linkerd authorization
# policy on ext-server applies.
#
# Needs kind, kubectl, helm, openssl, curl and docker.
# KEEP_CLUSTER=1 keeps the cluster after the run.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=versions.env
source "$HERE/versions.env"
M="$HERE/manifests"
CLUSTER="${CLUSTER:-omega-linkerd}"
WORK="$(mktemp -d)"
TD=root.linkerd.cluster.local
EXT_ID="spiffe://$TD/ns/ext/sa/ext-server"
EXT_SNI=ext-server.ext.cluster.local
CLIENT_ID=client.client.serviceaccount.identity.linkerd.cluster.local
URL=http://ext-server.ext.svc.cluster.local:8080/
PF_PID=""

log() { echo "[e2e] $*"; }
ok() { echo "  ok: $*"; }
fail() {
	echo "FAIL: $*" >&2
	exit 1
}

diagnostics() {
	echo "::group::diagnostics"
	kubectl get pods -A -o wide || true
	kubectl -n ext describe pod ext-server || true
	kubectl -n ext get externalworkload ext-server -o yaml || true
	kubectl -n ext get endpointslices -o yaml || true
	kubectl -n ext logs ext-server -c linkerd-init --tail=50 || true
	kubectl -n ext logs ext-server -c linkerd-proxy --tail=200 || true
	kubectl -n client logs client -c linkerd-proxy --tail=100 || true
	kubectl -n omega logs ds/omega-agent -c agent --tail=100 || true
	kubectl -n omega logs statefulset/omega-server --tail=50 || true
	kubectl -n linkerd logs deploy/linkerd-destination -c destination --tail=50 || true
	kubectl -n linkerd logs deploy/linkerd-destination -c policy --tail=50 || true
	echo "::endgroup::"
}

cleanup() {
	local rc=$?
	if [[ -n "$PF_PID" ]]; then kill "$PF_PID" 2>/dev/null || true; fi
	if [[ $rc -ne 0 ]]; then
		diagnostics
	fi
	rm -rf "$WORK"
	if [[ "${KEEP_CLUSTER:-}" != 1 ]]; then
		kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
	fi
	exit "$rc"
}
trap cleanup EXIT

# curl_code POD_NS POD: prints the HTTP status of GET $URL from that pod
# (000 when the request fails), and leaves the body in $WORK/body.
curl_code() {
	kubectl -n "$1" exec "$2" -c curl -- \
		curl -sS -o /dev/stdout -w '\n%{http_code}' --max-time 5 "$URL" >"$WORK/out" 2>/dev/null || true
	sed '$d' "$WORK/out" >"$WORK/body"
	tail -n1 "$WORK/out"
}

# wait_code POD_NS POD WANT: retries until the request returns WANT.
wait_code() {
	local code=""
	for _ in $(seq 1 60); do
		code="$(curl_code "$1" "$2")"
		[[ "$code" == "$3" ]] && return 0
		sleep 2
	done
	echo "last status from $1/$2: $code" >&2
	cat "$WORK/body" >&2 || true
	return 1
}

# mark_ready NAME: sets the Ready condition of ExternalWorkload ext/NAME.
mark_ready() {
	kubectl -n ext patch externalworkload "$1" --subresource=status --type=merge \
		-p "{\"status\":{\"conditions\":[{\"type\":\"Ready\",\"status\":\"True\",\"lastTransitionTime\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}]}}"
}

metrics() { kubectl get --raw "/api/v1/namespaces/$1/pods/$2:4191/proxy/metrics"; }

case "$LINKERD_PROXY_IMAGE" in
*":$LINKERD_VERSION@sha256:"*) ;;
*) fail "LINKERD_PROXY_IMAGE ($LINKERD_PROXY_IMAGE) is not $LINKERD_VERSION pinned by digest" ;;
esac

log "creating kind cluster $CLUSTER"
kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
kind create cluster --name "$CLUSTER" --image "$KIND_NODE_IMAGE" --wait 120s

log "installing Omega $OMEGA_CHART_VERSION (agent k8s attestor, SPIFFE CSI driver)"
kubectl create namespace omega
# Before the server starts: only the agents may reach its API (see the file).
kubectl apply -f "$M/omega-netpol.yaml"
helm install omega omega --repo https://dyokto.github.io/omega --version "$OMEGA_CHART_VERSION" \
	-n omega -f "$HERE/omega-values.yaml" --wait --timeout 5m
kubectl -n omega rollout status daemonset/omega-agent --timeout=180s
kubectl -n omega rollout status daemonset/omega-csi --timeout=180s

log "fetching Omega's X.509 trust bundle (GET /v1/bundle)"
# Over port-forward: the NetworkPolicy keeps the API server's service
# proxy out, like every other client that is not an agent.
kubectl -n omega port-forward svc/omega-server 18080:8080 >"$WORK/port-forward.log" 2>&1 &
PF_PID=$!
for _ in $(seq 1 30); do
	curl -sSf --max-time 5 -o "$WORK/omega-root.pem" http://127.0.0.1:18080/v1/bundle 2>/dev/null && break
	sleep 1
done
kill "$PF_PID" 2>/dev/null || true
PF_PID=""
touch "$WORK/omega-root.pem"
grep -q 'BEGIN CERTIFICATE' "$WORK/omega-root.pem" || fail "no certificate in Omega's bundle"
openssl x509 -in "$WORK/omega-root.pem" -noout -subject

log "generating Linkerd's trust anchor and issuer"
cat >"$WORK/ca.ext" <<'EOF'
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
EOF
cat >"$WORK/issuer.ext" <<'EOF'
basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
EOF
openssl ecparam -name prime256v1 -genkey -noout -out "$WORK/linkerd-root.key"
openssl req -new -key "$WORK/linkerd-root.key" -subj "/CN=root.linkerd.cluster.local" -out "$WORK/linkerd-root.csr"
openssl x509 -req -in "$WORK/linkerd-root.csr" -signkey "$WORK/linkerd-root.key" -days 2 \
	-extfile "$WORK/ca.ext" -out "$WORK/linkerd-root.pem"
openssl ecparam -name prime256v1 -genkey -noout -out "$WORK/issuer.key"
openssl req -new -key "$WORK/issuer.key" -subj "/CN=identity.linkerd.cluster.local" -out "$WORK/issuer.csr"
openssl x509 -req -in "$WORK/issuer.csr" -CA "$WORK/linkerd-root.pem" -CAkey "$WORK/linkerd-root.key" \
	-CAcreateserial -days 2 -extfile "$WORK/issuer.ext" -out "$WORK/issuer.pem"
# Both roots: injected proxies then accept certificates Omega issued.
cat "$WORK/linkerd-root.pem" "$WORK/omega-root.pem" >"$WORK/trust-anchors.pem"

log "installing Gateway API $GATEWAY_API_VERSION CRDs and Linkerd $LINKERD_VERSION"
kubectl apply --server-side -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/$GATEWAY_API_VERSION/standard-install.yaml" >/dev/null
helm install linkerd-crds linkerd-crds --repo https://helm.linkerd.io/edge --version "$LINKERD_CHART_VERSION" \
	-n linkerd --create-namespace --wait
helm install linkerd-control-plane linkerd-control-plane --repo https://helm.linkerd.io/edge --version "$LINKERD_CHART_VERSION" \
	-n linkerd \
	--set-file identityTrustAnchorsPEM="$WORK/trust-anchors.pem" \
	--set-file identity.issuer.tls.crtPEM="$WORK/issuer.pem" \
	--set-file identity.issuer.tls.keyPEM="$WORK/issuer.key" \
	--wait --timeout 10m

log "starting ext-server: proxy identity from omega agent"
kubectl create namespace ext
kubectl -n ext create configmap mesh-trust-anchors --from-file=ca-bundle.crt="$WORK/trust-anchors.pem"
sed "s|\${LINKERD_PROXY_IMAGE}|$LINKERD_PROXY_IMAGE|g" "$M/external.yaml" | kubectl apply -f -
kubectl -n ext wait pod/ext-server --for=condition=Ready --timeout=300s
EXT_POD_IP="$(kubectl -n ext get pod ext-server -o jsonpath='{.status.podIP}')"
sed "s/\${EXT_POD_IP}/$EXT_POD_IP/" "$M/external-workload.yaml" | kubectl apply -f -
# Nothing probes an ExternalWorkload in-cluster; mark it Ready as the
# Linkerd mesh expansion docs do.
mark_ready ext-server
kubectl apply -f "$M/policy.yaml"

log "starting clients"
kubectl apply -f "$M/clients.yaml"
kubectl -n client wait pod/client pod/other --for=condition=Ready --timeout=300s
kubectl -n plain wait pod/plain pod/tls-probe --for=condition=Ready --timeout=300s

echo
log "check 1: ext-server's proxy serves an SVID that Omega issued"
# A TLS client hello to the app port, with the proxy's SNI, reaches the
# proxy's inbound side (iptables), which answers with its certificate.
for _ in $(seq 1 30); do
	kubectl -n plain exec tls-probe -- openssl s_client -connect "$EXT_POD_IP:8080" \
		-servername "$EXT_SNI" -showcerts </dev/null >"$WORK/s_client.txt" 2>/dev/null || true
	grep -q 'BEGIN CERTIFICATE' "$WORK/s_client.txt" && break
	sleep 1
done
awk '/BEGIN CERTIFICATE/{f=1} f{print} /END CERTIFICATE/{exit}' "$WORK/s_client.txt" >"$WORK/leaf.pem"
grep -q 'BEGIN CERTIFICATE' "$WORK/leaf.pem" || fail "ext-server's proxy presented no certificate"
openssl x509 -in "$WORK/leaf.pem" -noout -subject -issuer -ext subjectAltName
openssl x509 -in "$WORK/leaf.pem" -noout -ext subjectAltName | grep -F "URI:$EXT_ID" >/dev/null ||
	fail "the certificate's URI SAN is not $EXT_ID"
ok "the certificate's URI SAN is $EXT_ID"
openssl verify -CAfile "$WORK/omega-root.pem" "$WORK/leaf.pem" >/dev/null ||
	fail "the certificate does not chain to Omega's root"
ok "the certificate chains to Omega's root (from GET /v1/bundle)"
if openssl verify -CAfile "$WORK/linkerd-root.pem" "$WORK/leaf.pem" >/dev/null 2>&1; then
	fail "the certificate chains to Linkerd's trust anchor; it should come from Omega"
fi
ok "the certificate does not chain to Linkerd's trust anchor"
kubectl -n omega logs ds/omega-agent -c agent | grep 'k8s attested' | grep -F 'k8s:ns:ext' |
	grep -F "k8s:sa:ext-server" >/dev/null || fail "omega agent did not log attesting the ext-server pod"
ok "omega agent attested the ext-server pod (k8s:ns:ext, k8s:sa:ext-server)"

log "check 2: client (allowed by MeshTLSAuthentication) reaches ext-server over mTLS"
wait_code client client 200 || fail "client did not get 200 from ext-server"
grep -qiF "L5d-Client-Id: $CLIENT_ID" "$WORK/body" ||
	fail "ext-server's proxy did not pass the client's identity (no l5d-client-id: $CLIENT_ID)"
ok "200, and ext-server saw l5d-client-id: $CLIENT_ID"
metrics client client >"$WORK/client-metrics.txt"
grep 'direction="outbound"' "$WORK/client-metrics.txt" | grep 'tls="true"' |
	grep -F "server_id=\"$EXT_ID\"" >/dev/null ||
	fail "client's proxy has no outbound mTLS connection with server_id=\"$EXT_ID\""
ok "client's proxy verified server_id=\"$EXT_ID\" (outbound metrics, tls=\"true\")"
metrics ext ext-server >"$WORK/ext-metrics.txt"
grep 'direction="inbound"' "$WORK/ext-metrics.txt" | grep 'tls="true"' |
	grep -F "client_id=\"$CLIENT_ID\"" >/dev/null ||
	fail "ext-server's proxy has no inbound mTLS connection with client_id=\"$CLIENT_ID\""
ok "ext-server's proxy accepted client_id=\"$CLIENT_ID\" (inbound metrics, tls=\"true\")"

log "check 3: authorization policy denies everyone else"
code="$(curl_code client other)"
[[ "$code" == 403 ]] || fail "meshed client/other got $code, want 403"
ok "meshed client with service account 'other': 403"
code="$(curl_code plain plain)"
[[ "$code" == 403 ]] || fail "unmeshed plain/plain got $code, want 403"
ok "unmeshed client: 403"

log "check 4: a client refuses ext-server when Linkerd expects another identity for it"
sed "s/\${EXT_POD_IP}/$EXT_POD_IP/" "$M/wrong-identity.yaml" | kubectl apply -f -
mark_ready ext-server-wrong-id
listed=0
for _ in $(seq 1 60); do
	kubectl -n ext get endpointslices -l kubernetes.io/service-name=ext-server-wrong-id \
		-o jsonpath='{.items[*].endpoints[*].addresses[*]}' | grep -wF "$EXT_POD_IP" >/dev/null && {
		listed=1
		break
	}
	sleep 2
done
[[ $listed == 1 ]] || fail "no EndpointSlice lists $EXT_POD_IP for ext-server-wrong-id"
kubectl -n client exec client -c curl -- curl -sS -o /dev/null -D - --max-time 10 \
	http://ext-server-wrong-id.ext.svc.cluster.local:8080/ >"$WORK/wrong.txt" 2>&1 || true
cat "$WORK/wrong.txt"
code="$(awk 'toupper($1) ~ /^HTTP/ {c=$2} END {print c}' "$WORK/wrong.txt")"
[[ -n "$code" && "$code" != 200 && "$code" != 403 ]] ||
	fail "request to the wrong-identity Service got '$code', want a proxy error"
ok "client's proxy answered $code to the request"
# The cause must be the identity check, not missing endpoints: the client
# proxy logs the failed TLS connection to the pod.
for _ in $(seq 1 15); do
	kubectl -n client logs client -c linkerd-proxy >"$WORK/client-proxy.log"
	grep -F "$EXT_POD_IP:8080" "$WORK/client-proxy.log" | grep -F 'certificate does not match TLS identity' >"$WORK/mismatch.txt" && break
	sleep 2
done
[[ -s "$WORK/mismatch.txt" ]] ||
	fail "client's proxy log has no 'certificate does not match TLS identity' for $EXT_POD_IP:8080"
tail -n1 "$WORK/mismatch.txt"
ok "client's proxy refused the connection: certificate does not match TLS identity"

log "check 5: only the agents reach the Omega server, which issues any SVID it is asked for"
# The plain pod POSTs to /v1/svid; the NetworkPolicy must drop it before
# it connects. curl exit 28 (timeout) or 7 (refused) with no HTTP status;
# exit 6 (no DNS) would not prove anything.
set +e
kubectl -n plain exec plain -c curl -- curl -sS -o /dev/null -w '%{http_code}' --max-time 5 \
	-X POST -H 'Content-Type: application/json' -d '{}' \
	http://omega-server.omega.svc.cluster.local:8080/v1/svid >"$WORK/svid-code.txt" 2>"$WORK/svid-err.txt"
rc=$?
set -e
code="$(cat "$WORK/svid-code.txt")"
cat "$WORK/svid-err.txt"
[[ "$code" == 000 && ($rc == 28 || $rc == 7) ]] ||
	fail "plain pod reached omega-server /v1/svid (HTTP $code, curl exit $rc), want no connection"
ok "plain pod cannot connect to omega-server:8080 (curl exit $rc); the agent could (check 1)"

echo
log "PASS: Linkerd proxy identity from omega agent over the SPIFFE Workload API"
