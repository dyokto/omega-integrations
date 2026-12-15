IMAGE ?= ghcr.io/dyokto/omega-istio:dev

.PHONY: build test fuzz lint image e2e

build:
	CGO_ENABLED=0 go build -o bin/ ./cmd/...

test:
	go test -race -count=1 ./...

fuzz:
	go test -run '^$$' -fuzz FuzzDecision -fuzztime 30s ./internal/extauthz

lint:
	test -z "$$(gofmt -l .)"
	go vet ./...
	golangci-lint run ./...
	shellcheck e2e/run.sh

image:
	docker build -t $(IMAGE) .

e2e:
	./e2e/run.sh
