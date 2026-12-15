# Omega release the checks run against (the only place it is pinned): the
# image for the kind end-to-end check, the module version for `make test`.
OMEGA_VERSION ?= v0.17.0
OMEGA_IMAGE ?= ghcr.io/dyokto/omega:0.17.0@sha256:f34e6ae26170e65c355e543c0333a9063c6a0dd79f1fe9386cd65a3c0ddaf2d6
KIND_CLUSTER ?= omega-eso

.PHONY: build test lint e2e print-omega-image

# Manifests only: there is nothing to compile.
build:
	@echo "external-secrets: manifests only, nothing to build"

bin/omega:
	GOBIN=$(CURDIR)/bin go install github.com/dyokto/omega/cmd/omega@$(OMEGA_VERSION)

# Local Omega, no Kubernetes: the behavior the ClusterSecretStore relies on.
test: bin/omega
	OMEGA_BIN=$(CURDIR)/bin/omega test/contract.sh

lint:
	shellcheck test/*.sh
	python3 -c "import ast; ast.parse(open('test/verify_jwt.py').read())"
	yq -e 'true' *.yaml examples/*.yaml test/*.yaml >/dev/null

# Create a kind cluster, run test/e2e.sh in it and delete it.
e2e:
	kind create cluster --name $(KIND_CLUSTER) --wait 2m
	OMEGA_IMAGE=$(OMEGA_IMAGE) test/e2e.sh; rc=$$?; kind delete cluster --name $(KIND_CLUSTER); exit $$rc

print-omega-image:
	@echo $(OMEGA_IMAGE)
