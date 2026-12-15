#!/usr/bin/env bash
# render.sh: render the Composition with `crossplane composition render`,
# check the Requests it produces, and validate everything against the
# XRD and provider-http's CRDs with `crossplane resource validate`.
#
# Functions and the render engine run in Docker by default. Set
# FUNCTIONS to a functions file with Development runtime annotations and
# CROSSPLANE_BINARY to a local crossplane binary to render without Docker.
set -euo pipefail

cd "$(dirname "$0")/.."
CROSSPLANE="${CROSSPLANE:-crossplane}"
FUNCTIONS="${FUNCTIONS:-functions.yaml}"
CROSSPLANE_VERSION="${CROSSPLANE_VERSION:-v2.5.0}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

render() {
	local engine=(--crossplane-version "$CROSSPLANE_VERSION")
	if [[ -n "${CROSSPLANE_BINARY:-}" ]]; then engine=(--crossplane-binary "$CROSSPLANE_BINARY"); fi
	"$CROSSPLANE" composition render "$1" package/composition.yaml "$FUNCTIONS" \
		--xrd package/definition.yaml --include-full-xr "${engine[@]}"
}

fail() { echo "FAIL: $*" >&2; exit 1; }

# want ACTUAL EXPECTED WHAT
want() { [[ "$1" == "$2" ]] || fail "$3: got '$1', want '$2'"; }

echo "render examples/manageddomain.yaml"
render examples/manageddomain.yaml >"$OUT/full.yaml"
want "$(yq 'select(.kind == "Request")' "$OUT/full.yaml" | yq -N '.metadata.name' | wc -l | tr -d ' ')" 2 "Requests for a domain with one policy"
domain() { yq "select(.metadata.annotations[\"crossplane.io/composition-resource-name\"] == \"$2\")" "$1"; }
want "$(domain "$OUT/full.yaml" domain | yq '.spec.forProvider.payload.body' | jq -cS .)" \
	'{"description":"Payments team","name":"payments"}' "domain body"
want "$(domain "$OUT/full.yaml" domain | yq '.spec.forProvider.mappings[].action' | tr '\n' ' ')" \
	"CREATE OBSERVE REMOVE " "domain actions (Omega cannot update a domain)"
policy="$(domain "$OUT/full.yaml" policy-payments-read)"
want "$(yq '.spec.forProvider.payload.body' <<<"$policy" | jq -r .id)" payments-read "policy id"
want "$(yq '.spec.forProvider.payload.body' <<<"$policy" | jq -r .text)" \
	"$(yq '.spec.policies[0].text' examples/manageddomain.yaml)" "policy text"
want "$(yq '.spec.forProvider.mappings[] | select(.action == "UPDATE") | .headers["If-Match"][0]' <<<"$policy")" '"*"' "PUT If-Match"
want "$(yq '.spec.providerConfigRef.kind + "/" + .spec.providerConfigRef.name' <<<"$policy")" ClusterProviderConfig/omega "providerConfigRef"

echo "render test/testdata/minimal.yaml"
render test/testdata/minimal.yaml >"$OUT/minimal.yaml"
want "$(yq 'select(.kind == "Request") | .spec.forProvider.payload.body' "$OUT/minimal.yaml")" \
	'{"name":"payments.api"}' "minimal domain body"

echo "validate"
mkdir "$OUT/ext"
cp package/definition.yaml provider.yaml "$OUT/ext/"
for f in "$OUT/full.yaml" "$OUT/minimal.yaml" examples/providerconfig.yaml; do
	"$CROSSPLANE" resource validate "$OUT/ext" "$f" --error-on-missing-schemas
done
if "$CROSSPLANE" resource validate "$OUT/ext" test/testdata/invalid.yaml >"$OUT/invalid.log" 2>&1; then
	cat "$OUT/invalid.log"
	fail "test/testdata/invalid.yaml passed validation"
fi
for msg in 'spec.domain' 'spec.admins\[0\]' 'spec.policies\[0\].id'; do
	grep -q "$msg" "$OUT/invalid.log" || { cat "$OUT/invalid.log"; fail "no error for $msg"; }
done
echo "ok"
