#!/usr/bin/env bash
# e2e.sh: Crossplane provisions an Omega domain and policy in a kind
# cluster, and the check reads them back from Omega's API.
#
#   1. issues a demo CA, Omega's serving certificate and a client
#      certificate for spiffe://omega.test/platform/crossplane, and runs
#      the released Omega image with --require-auth, that identity as the
#      only --domain-root-admin;
#   2. installs Crossplane, provider-http, the two functions, the XRD and
#      the Composition, and a ClusterProviderConfig with the client
#      certificate;
#   3. applies examples/manageddomain.yaml and waits for it to be Ready;
#   4. reads the domain and the policy from Omega and evaluates an
#      AuthZEN request the policy permits, and one it does not;
#   5. changes the policy text in the XR and waits for Omega to serve it;
#   6. changes the policy in Omega directly and waits for Crossplane to
#      put it back;
#   7. deletes the XR and waits for the domain and the policy to be gone.
#
# Needs a kind cluster as the current kubectl context, kubectl, helm,
# curl, jq, yq and openssl. OMEGA_IMAGE comes from the Makefile.
set -euo pipefail

: "${OMEGA_IMAGE:?set OMEGA_IMAGE (see Makefile)}"
CROSSPLANE_CHART_VERSION="${CROSSPLANE_CHART_VERSION:-2.5.0}"
HERE="$(cd "$(dirname "$0")" && pwd)"
DIR="$(cd "$HERE/.." && pwd)"
WORK="$(mktemp -d)"
PORT="${PORT:-18443}"
ADMIN=spiffe://omega.test/platform/crossplane
NS=team-payments
PF_PID=""

cleanup() {
	[[ -n "$PF_PID" ]] && kill "$PF_PID" 2>/dev/null || true
	rm -rf "$WORK"
}
trap cleanup EXIT

dump() {
	echo "FAIL: $1" >&2
	kubectl get managed,manageddomains -A -o wide >&2 || true
	kubectl -n "$NS" get requests.http.m.crossplane.io -o yaml >&2 || true
	kubectl -n crossplane-system logs deploy/crossplane --tail=50 >&2 || true
	kubectl -n crossplane-system logs -l pkg.crossplane.io/provider --tail=80 >&2 || true
	kubectl -n omega-system logs deploy/omega --tail=50 >&2 || true
	exit 1
}

# until_true SECONDS WHAT CMD...: run CMD every 3s until it succeeds.
until_true() {
	local deadline=$((SECONDS + $1)) what="$2"
	shift 2
	until "$@"; do
		((SECONDS < deadline)) || dump "$what"
		sleep 3
	done
}

echo "[e2e] issuing the demo CA, Omega's certificate and the admin client certificate"
issue() {
	{
		echo "basicConstraints=CA:FALSE"
		echo "keyUsage=digitalSignature"
		echo "extendedKeyUsage=serverAuth,clientAuth"
		echo "subjectAltName=$2"
	} >"$WORK/$1.ext"
	openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$1" \
		-keyout "$WORK/$1.key" -out "$WORK/$1.csr" 2>/dev/null
	openssl x509 -req -in "$WORK/$1.csr" -CA "$WORK/ca.crt" -CAkey "$WORK/ca.key" \
		-CAcreateserial -days 1 -extfile "$WORK/$1.ext" -out "$WORK/$1.crt" 2>/dev/null
}
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=omega-e2e-ca" -days 1 \
	-keyout "$WORK/ca.key" -out "$WORK/ca.crt" 2>/dev/null
issue server "DNS:omega.omega-system.svc,DNS:omega.omega-system.svc.cluster.local,DNS:localhost,IP:127.0.0.1"
issue admin "URI:$ADMIN"

echo "[e2e] starting Omega ($OMEGA_IMAGE)"
sed "s|OMEGA_IMAGE|$OMEGA_IMAGE|" "$HERE/omega.yaml" | kubectl apply -f - >/dev/null
kubectl -n omega-system create secret generic omega-tls \
	--from-file=tls.crt="$WORK/server.crt" --from-file=tls.key="$WORK/server.key" --from-file=ca.crt="$WORK/ca.crt" \
	--dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n omega-system rollout status deploy/omega --timeout=3m

echo "[e2e] installing Crossplane $CROSSPLANE_CHART_VERSION"
helm upgrade --install crossplane crossplane --repo https://charts.crossplane.io/stable \
	--version "$CROSSPLANE_CHART_VERSION" -n crossplane-system --create-namespace --wait --timeout 5m >/dev/null

echo "[e2e] installing provider-http and the functions"
kubectl apply -f "$DIR/provider.yaml" -f "$DIR/functions.yaml" >/dev/null
kubectl wait --for=condition=Healthy --timeout=5m \
	provider.pkg.crossplane.io/crossplane-contrib-provider-http \
	function.pkg.crossplane.io/crossplane-contrib-function-go-templating \
	function.pkg.crossplane.io/crossplane-contrib-function-auto-ready
kubectl wait --for=condition=Established --timeout=2m crd/clusterproviderconfigs.http.m.crossplane.io crd/requests.http.m.crossplane.io

kubectl -n crossplane-system create secret generic omega-ca --from-file=ca.crt="$WORK/ca.crt" \
	--dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n crossplane-system create secret tls omega-admin --cert="$WORK/admin.crt" --key="$WORK/admin.key" \
	--dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl apply -f "$DIR/examples/providerconfig.yaml" >/dev/null

echo "[e2e] installing the XRD and the Composition"
kubectl apply -f "$DIR/package/definition.yaml" >/dev/null
kubectl wait --for=condition=Established --timeout=2m xrd/manageddomains.omega.dyokto.io
kubectl apply -f "$DIR/package/composition.yaml" >/dev/null

kubectl port-forward -n omega-system svc/omega "$PORT:8443" >"$WORK/pf.log" 2>&1 &
PF_PID=$!
omega() { curl -sS --cacert "$WORK/ca.crt" --cert "$WORK/admin.crt" --key "$WORK/admin.key" "$@"; }
U="https://127.0.0.1:$PORT"
until_true 30 "port-forward to Omega" omega -fo /dev/null "$U/healthz"

echo "[e2e] applying examples/manageddomain.yaml"
kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl apply -f "$DIR/examples/manageddomain.yaml" >/dev/null
kubectl -n "$NS" wait manageddomain/payments --for=condition=Ready --timeout=5m || dump "ManagedDomain not Ready"

echo "[e2e] reading the domain and the policy from Omega"
[[ "$(omega "$U/v1/domains/payments" | jq -r .description)" == "Payments team" ]] || dump "domain payments"
want_text="$(yq '.spec.policies[0].text' "$DIR/examples/manageddomain.yaml")"
[[ "$(omega "$U/v1/policies/payments-read" | jq -r .text)" == "$want_text" ]] || dump "policy text"
[[ "$(omega "$U/v1/policies/payments-read" | jq -r .created_by)" == "$ADMIN" ]] || dump "policy created_by"

decide() {
	omega -X POST "$U/access/v1/evaluation" -H 'Content-Type: application/json' \
		-d "{\"subject\":{\"type\":\"Spiffe\",\"id\":\"$1\"},\"action\":{\"name\":\"$2\"},\"resource\":{\"type\":\"Doc\",\"id\":\"d\"}}" | jq -r .decision
}
[[ "$(decide spiffe://omega.test/payments/web read)" == true ]] || dump "payments/web read should be permitted"
[[ "$(decide spiffe://omega.test/other/web read)" == false ]] || dump "other/web read should be denied"
[[ "$(decide spiffe://omega.test/payments/web write)" == false ]] || dump "payments/web write should be denied"

echo "[e2e] changing the policy in the XR"
new_text='@id("workloads-read-write") permit (principal in Domain::"payments", action in [Action::"read", Action::"write"], resource);'
kubectl -n "$NS" patch manageddomain/payments --type=json \
	-p "[{\"op\":\"replace\",\"path\":\"/spec/policies/0/text\",\"value\":$(jq -Rn --arg t "$new_text" '$t')}]" >/dev/null
policy_is() { [[ "$(omega "$U/v1/policies/payments-read" | jq -r .text)" == "$1" ]]; }
until_true 180 "Omega to serve the changed policy" policy_is "$new_text"
[[ "$(decide spiffe://omega.test/payments/web write)" == true ]] || dump "payments/web write should be permitted"

echo "[e2e] changing the policy in Omega directly; Crossplane should revert it"
omega -fo /dev/null -X PUT "$U/v1/policies/payments-read" -H 'Content-Type: application/json' -H 'If-Match: *' \
	-d '{"id":"payments-read","text":"permit (principal, action, resource);"}'
until_true 180 "Crossplane to revert the drift" policy_is "$new_text"

echo "[e2e] deleting the XR"
kubectl -n "$NS" delete manageddomain/payments --wait=false >/dev/null
gone() { [[ "$(omega -o /dev/null -w '%{http_code}' "$U$1")" == 404 ]]; }
until_true 180 "policy to be deleted from Omega" gone /v1/policies/payments-read
until_true 180 "domain to be deleted from Omega" gone /v1/domains/payments

echo "[e2e] ok"
