#!/usr/bin/env bash
# contract.sh: check, against a local Omega server with the flags of
# test/omega.yaml, the behavior the ClusterSecretStore relies on. No
# Kubernetes needed.
#
#   - /v1/bundle, /v1/jwt/bundle and /v1/spiffe-bundle answer 200 to a
#     caller with no client certificate (ESO sends none), and
#     /v1/unsupported-key, where the store sends any other key, 404;
#   - issuing a JWT-SVID or an X.509-SVID without one is refused;
#   - test/verify_jwt.py accepts a JWT-SVID Omega issued and rejects one
#     with a changed payload.
#
# OMEGA_BIN is an omega binary of the release the Makefile pins.
set -euo pipefail

: "${OMEGA_BIN:?set OMEGA_BIN (see Makefile)}"
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
PORT="${PORT:-18445}"
CLIENT=spiffe://omega.test/demo/client
SERVER_PID=""

cleanup() {
	[[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null || true
	rm -rf "$WORK"
}
trap cleanup EXIT

fail() {
	echo "FAIL: $1" >&2
	tail -20 "$WORK/server.log" >&2 || true
	exit 1
}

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
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=omega-test-ca" -days 1 \
	-keyout "$WORK/ca.key" -out "$WORK/ca.crt" 2>/dev/null
issue server "IP:127.0.0.1"
issue client "URI:$CLIENT"

"$OMEGA_BIN" server --http-addr "127.0.0.1:$PORT" --trust-domain omega.test --data-dir "$WORK/data" \
	--tls-cert "$WORK/server.crt" --tls-key "$WORK/server.key" --client-ca "$WORK/ca.crt" \
	--require-auth --client-cert-optional >"$WORK/server.log" 2>&1 &
SERVER_PID=$!
U="https://127.0.0.1:$PORT"
anon() { curl -sS --cacert "$WORK/ca.crt" "$@"; }
client() { curl -sS --cacert "$WORK/ca.crt" --cert "$WORK/client.crt" --key "$WORK/client.key" "$@"; }
for _ in $(seq 1 100); do anon -fo /dev/null "$U/healthz" 2>/dev/null && break; sleep 0.1; done

echo "anonymous reads of the trust bundles"
anon -f "$U/v1/bundle" >"$WORK/bundle.pem" || fail "/v1/bundle"
openssl x509 -in "$WORK/bundle.pem" -noout || fail "/v1/bundle is not PEM"
anon -f "$U/v1/jwt/bundle" >"$WORK/jwks.json" || fail "/v1/jwt/bundle"
jq -e '.keys | length > 0' "$WORK/jwks.json" >/dev/null || fail "/v1/jwt/bundle has no keys"
anon -f "$U/v1/spiffe-bundle" >"$WORK/spiffe.json" || fail "/v1/spiffe-bundle"
jq -e '[.keys[].use] | index("x509-svid") and index("jwt-svid")' "$WORK/spiffe.json" >/dev/null ||
	fail "/v1/spiffe-bundle lacks x509-svid or jwt-svid keys"

code="$(anon -o /dev/null -w '%{http_code}' "$U/v1/unsupported-key")"
[[ "$code" == 404 ]] || fail "/v1/unsupported-key (where the store sends unknown keys): want 404, got $code"

echo "anonymous issuance is refused"
jwt_req="$(jq -n --arg id "$CLIENT" '{spiffe_id: $id, audience: ["test"]}')"
code="$(anon -o /dev/null -w '%{http_code}' -X POST "$U/v1/svid/jwt" -H 'Content-Type: application/json' -d "$jwt_req")"
[[ "$code" == 401 ]] || fail "anonymous POST /v1/svid/jwt: want 401, got $code"
code="$(anon -o /dev/null -w '%{http_code}' -X POST "$U/v1/svid" -H 'Content-Type: application/json' \
	-d "$(jq -n --arg id "$CLIENT" --rawfile csr "$WORK/client.csr" '{spiffe_id: $id, csr: $csr}')")"
[[ "$code" == 401 ]] || fail "anonymous POST /v1/svid: want 401, got $code"

echo "verify_jwt.py against an Omega-issued JWT-SVID"
client -f -X POST "$U/v1/svid/jwt" -H 'Content-Type: application/json' -d "$jwt_req" | jq -r .token >"$WORK/jwt"
python3 "$HERE/verify_jwt.py" "$WORK/jwks.json" "$WORK/jwt" || fail "verify_jwt.py rejected a valid token"
IFS=. read -r h _ s <"$WORK/jwt"
forged="$(printf '{"sub":"spiffe://omega.test/forged"}' | base64 | tr '+/' '-_' | tr -d '=\n')"
echo "$h.$forged.$s" >"$WORK/forged"
if python3 "$HERE/verify_jwt.py" "$WORK/jwks.json" "$WORK/forged" 2>/dev/null; then
	fail "verify_jwt.py accepted a token with a changed payload"
fi
echo "ok"
