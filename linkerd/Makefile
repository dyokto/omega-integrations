SHELL := /usr/bin/env bash

KUBECONFORM ?= kubeconform
# Schemas for the Linkerd CRDs in manifests/; core kinds come from the default
# location. The catalog has no ExternalWorkload schema, so that kind is skipped.
CRD_SCHEMAS := https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json

.PHONY: build test lint e2e

# Nothing to build: this integration is manifests and a script.
build:
	@echo "nothing to build"

# Static checks: the shell parses and every manifest is valid YAML for its kind.
test:
	bash -n e2e.sh
	$(KUBECONFORM) -strict -summary -skip ExternalWorkload \
		-schema-location default -schema-location '$(CRD_SCHEMAS)' manifests/

lint:
	shellcheck -x e2e.sh
	$(MAKE) test

e2e:
	./e2e.sh
