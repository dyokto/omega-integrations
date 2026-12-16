#!/usr/bin/env bash
# Checks the example HTTPRoute against the Gateway API experimental CRDs with
# a server-side dry run, and checks that the API server rejects an
# ExternalAuth filter that the CRD's validation rules forbid.
#
# Needs docker, kind and kubectl. KEEP=1 keeps the cluster.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
cluster="${CLUSTER:-omega-gateway-api}"
version="${GATEWAY_API_VERSION:-v1.7.0}"

rejected="$(mktemp)"
cleanup() {
	rm -f "$rejected"
	[[ "${KEEP:-}" == 1 ]] || kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "[validate] creating kind cluster $cluster"
kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
kind create cluster --name "$cluster" --wait 120s >/dev/null

echo "[validate] installing Gateway API $version experimental CRDs"
kubectl apply --server-side -f \
	"https://github.com/kubernetes-sigs/gateway-api/releases/download/$version/experimental-install.yaml" >/dev/null
kubectl wait --for condition=Established --timeout=60s crd/httproutes.gateway.networking.k8s.io >/dev/null

echo "[validate] dry-running the example"
kubectl apply --dry-run=server -f "$here/examples/httproute.yaml"

echo "[validate] protocol GRPC without grpc must be rejected"
if sed '/grpc:$/,/allowedHeaders/d' "$here/examples/httproute.yaml" |
	kubectl apply --dry-run=server -f - 2>"$rejected"; then
	echo "FAIL: an ExternalAuth filter with protocol GRPC and no grpc block was accepted" >&2
	exit 1
fi
grep -q "grpc must be specified" "$rejected" || {
	cat "$rejected" >&2
	echo "FAIL: rejected for another reason" >&2
	exit 1
}
echo "  ok: rejected ($(grep -o 'grpc must be specified[^"]*' "$rejected" | head -1))"
echo "[validate] success"
