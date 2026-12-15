#!/usr/bin/env bash
# e2e.sh: External Secrets Operator copies Omega's trust bundles into a
# Secret in a kind cluster, and the check uses them to verify credentials
# Omega issued.
#
#   1. issues a demo CA, Omega's serving certificate and a client
#      certificate for spiffe://omega.test/demo/client, and runs the
#      released Omega image with --require-auth --client-cert-optional;
#   2. installs ESO, the ClusterSecretStore and the ExternalSecret;
#   3. checks that the Secret holds exactly what Omega serves at
#      /v1/bundle, /v1/jwt/bundle and /v1/spiffe-bundle;
#   4. has Omega issue an X.509-SVID and a JWT-SVID to the client and
#      verifies them with the bundles from the Secret;
#   5. checks the refusals: an ExternalSecret asking for another key
#      fails to sync, and Omega refuses to issue a JWT-SVID to a caller
#      with no client certificate (which is what ESO is).
#
# Needs a kind cluster as the current kubectl context, kubectl, helm,
# curl, jq, openssl and python3. OMEGA_IMAGE comes from the Makefile.
set -euo pipefail

: "${OMEGA_IMAGE:?set OMEGA_IMAGE (see Makefile)}"
ESO_CHART_VERSION="${ESO_CHART_VERSION:-2.15.0}"
HERE="$(cd "$(dirname "$0")" && pwd)"
DIR="$(cd "$HERE/.." && pwd)"
WORK="$(mktemp -d)"
PORT="${PORT:-18444}"
CLIENT=spiffe://omega.test/demo/client
PF_PID=""

cleanup() {
	[[ -n "$PF_PID" ]] && kill "$PF_PID" 2>/dev/null || true
	rm -rf "$WORK"
}
trap cleanup EXIT

dump() {
	echo "FAIL: $1" >&2
	kubectl get clustersecretstores,externalsecrets -A -o yaml >&2 || true
	kubectl -n external-secrets logs deploy/external-secrets --tail=50 >&2 || true
	kubectl -n omega-system logs deploy/omega --tail=50 >&2 || true
	exit 1
}

echo "[e2e] issuing the demo CA, Omega's certificate and a client certificate"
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
issue client "URI:$CLIENT"

echo "[e2e] starting Omega ($OMEGA_IMAGE)"
sed "s|OMEGA_IMAGE|$OMEGA_IMAGE|" "$HERE/omega.yaml" | kubectl apply -f - >/dev/null
kubectl -n omega-system create secret generic omega-tls \
	--from-file=tls.crt="$WORK/server.crt" --from-file=tls.key="$WORK/server.key" --from-file=ca.crt="$WORK/ca.crt" \
	--dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n omega-system rollout status deploy/omega --timeout=3m

echo "[e2e] installing External Secrets Operator $ESO_CHART_VERSION"
helm upgrade --install external-secrets external-secrets --repo https://charts.external-secrets.io \
	--version "$ESO_CHART_VERSION" -n external-secrets --create-namespace --wait --timeout 5m >/dev/null

kubectl -n external-secrets create secret generic omega-ca --from-file=ca.crt="$WORK/ca.crt" \
	--dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl apply -f "$DIR/clustersecretstore.yaml" >/dev/null
kubectl wait clustersecretstore/omega-trust-bundle --for=condition=Ready --timeout=2m || dump "ClusterSecretStore not Ready"

kubectl create namespace demo --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl apply -f "$DIR/examples/externalsecret.yaml" >/dev/null
kubectl -n demo wait externalsecret/omega-trust-bundle --for=condition=Ready --timeout=2m || dump "ExternalSecret not Ready"

kubectl port-forward -n omega-system svc/omega "$PORT:8443" >"$WORK/pf.log" 2>&1 &
PF_PID=$!
U="https://127.0.0.1:$PORT"
anon() { curl -sS --cacert "$WORK/ca.crt" "$@"; }
client() { curl -sS --cacert "$WORK/ca.crt" --cert "$WORK/client.crt" --key "$WORK/client.key" "$@"; }
for _ in $(seq 1 30); do anon -fo /dev/null "$U/healthz" 2>/dev/null && break; sleep 1; done

echo "[e2e] comparing the Secret with what Omega serves"
secret_key() { kubectl -n demo get secret omega-trust-bundle -o "jsonpath={.data.${1//./\\.}}" | base64 -d; }
for pair in bundle.pem:/v1/bundle jwks.json:/v1/jwt/bundle spiffe-bundle.json:/v1/spiffe-bundle; do
	key="${pair%%:*}" path="${pair#*:}"
	secret_key "$key" >"$WORK/$key"
	anon -f "$U$path" >"$WORK/$key.want"
	[[ -s "$WORK/$key" ]] || dump "$key is empty"
	cmp -s "$WORK/$key" "$WORK/$key.want" || dump "$key differs from $path"
done

echo "[e2e] verifying an X.509-SVID with bundle.pem from the Secret"
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=svid" \
	-keyout "$WORK/svid.key" -out "$WORK/svid.csr" 2>/dev/null
client -f -X POST "$U/v1/svid" -H 'Content-Type: application/json' \
	-d "$(jq -n --arg id "$CLIENT" --rawfile csr "$WORK/svid.csr" '{spiffe_id: $id, csr: $csr}')" |
	jq -r .svid >"$WORK/svid.pem"
openssl verify -CAfile "$WORK/bundle.pem" "$WORK/svid.pem" >/dev/null || dump "X.509-SVID does not verify with bundle.pem"
openssl verify -CAfile "$WORK/ca.crt" "$WORK/svid.pem" >/dev/null 2>&1 && dump "X.509-SVID verifies with the wrong CA"

echo "[e2e] verifying a JWT-SVID with jwks.json from the Secret"
client -f -X POST "$U/v1/svid/jwt" -H 'Content-Type: application/json' \
	-d "$(jq -n --arg id "$CLIENT" '{spiffe_id: $id, audience: ["e2e"]}')" | jq -r .token >"$WORK/jwt"
python3 "$HERE/verify_jwt.py" "$WORK/jwks.json" "$WORK/jwt" || dump "JWT-SVID does not verify with jwks.json"

echo "[e2e] an ExternalSecret for another key must not sync"
kubectl apply -f - >/dev/null <<YAML
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: not-allowed
  namespace: demo
spec:
  refreshInterval: 1m
  secretStoreRef:
    kind: ClusterSecretStore
    name: omega-trust-bundle
  target:
    name: not-allowed
  data:
    - secretKey: token
      remoteRef:
        key: svid/jwt
YAML
for _ in $(seq 1 40); do
	reason="$(kubectl -n demo get externalsecret/not-allowed -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}')"
	[[ -n "$reason" ]] && break
	sleep 3
done
[[ "$reason" == SecretSyncedError ]] || dump "not-allowed: want SecretSyncedError, got '$reason'"
kubectl -n demo get secret not-allowed >/dev/null 2>&1 && dump "secret not-allowed was created"

echo "[e2e] Omega refuses to issue a JWT-SVID without a client certificate"
code="$(anon -o /dev/null -w '%{http_code}' -X POST "$U/v1/svid/jwt" -H 'Content-Type: application/json' \
	-d "$(jq -n --arg id "$CLIENT" '{spiffe_id: $id, audience: ["e2e"]}')")"
[[ "$code" == 401 ]] || dump "anonymous JWT-SVID issuance: want 401, got $code"

echo "[e2e] ok"
