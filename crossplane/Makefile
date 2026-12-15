# Omega release the end-to-end check runs against (the only place it is pinned).
OMEGA_IMAGE ?= ghcr.io/dyokto/omega:0.17.0@sha256:f34e6ae26170e65c355e543c0333a9063c6a0dd79f1fe9386cd65a3c0ddaf2d6
CROSSPLANE ?= crossplane
KIND_CLUSTER ?= omega-crossplane

.PHONY: build test lint e2e

# Build the Configuration package (not pushed anywhere).
build:
	mkdir -p bin
	$(CROSSPLANE) xpkg build --package-root=package --examples-root=examples --package-file=bin/omega-domains.xpkg

# Render the Composition and validate the output. Needs Docker unless
# FUNCTIONS and CROSSPLANE_BINARY point at local ones (see test/render.sh).
test:
	CROSSPLANE=$(CROSSPLANE) test/render.sh

lint:
	shellcheck test/*.sh
	yq -e 'true' package/*.yaml examples/*.yaml test/testdata/*.yaml *.yaml >/dev/null

# Create a kind cluster, run test/e2e.sh in it and delete it.
e2e:
	kind create cluster --name $(KIND_CLUSTER) --wait 2m
	OMEGA_IMAGE=$(OMEGA_IMAGE) test/e2e.sh; rc=$$?; kind delete cluster --name $(KIND_CLUSTER); exit $$rc

.PHONY: print-omega-image
print-omega-image:
	@echo $(OMEGA_IMAGE)
