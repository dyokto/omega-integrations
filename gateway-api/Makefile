GATEWAY_API_VERSION ?= v1.7.0

.PHONY: lint test validate

lint:
	shellcheck validate.sh

test: lint

validate:
	GATEWAY_API_VERSION=$(GATEWAY_API_VERSION) ./validate.sh
