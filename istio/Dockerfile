# One image with both commands: omega-sds (sidecar in each workload pod) and
# omega-ext-authz (one Deployment). Build from the istio/ directory.
FROM --platform=$BUILDPLATFORM golang:1.27.5@sha256:69a66737734b5ce5a8fd0d5f4a6f2cfa052d4c5771d9617947b0603680551deb AS build
ARG TARGETOS TARGETARCH
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY cmd cmd
COPY internal internal
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH \
    go build -trimpath -ldflags="-s -w" -o /out/ ./cmd/omega-sds ./cmd/omega-ext-authz

FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab
COPY --from=build /out/omega-sds /out/omega-ext-authz /usr/local/bin/
USER 65532:65532
ENTRYPOINT ["/usr/local/bin/omega-ext-authz"]
