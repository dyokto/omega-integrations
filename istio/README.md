# Istio

Istio sidecars take their mTLS identity from `omega agent` over the SPIFFE Workload API, and an Istio `AuthorizationPolicy` with action `CUSTOM` asks Omega's AuthZEN PDP about every request. This is the Istio row of the mesh table in Omega's [non-goals](https://github.com/dyokto/omega/blob/main/docs/non-goals.md#omega-is-not-a-service-mesh).

```text
 client pod                                   web pod
 +-----------------------------+              +-----------------------------+
 | curl -> istio-proxy ========|== mTLS ======|=> istio-proxy -> go-httpbin |
 |            ^ SDS            |              |      ^ SDS      | ext_authz  |
 |         omega-sds           |              |   omega-sds     |            |
 +------------|----------------+              +------|----------|------------+
              | SPIFFE Workload API (CSI socket)     |          v
              +--------------> omega agent <---------+   omega-ext-authz
                                   |                            |
                                   v                            v POST /access/v1/evaluation
                              omega server  <-------------------+
```

Two small programs, one image:

| Program | What it does |
| --- | --- |
| `omega-sds` | Runs as a container in each workload pod. Fetches the pod's X.509-SVID and trust bundle from `omega agent` and serves them to the sidecar over Envoy SDS, on the socket `istio-agent` looks for under `/var/run/secrets/workload-spiffe-uds/` ([Istio's SPIRE integration](https://istio.io/latest/docs/ops/integrations/spire/) uses the same socket). Pushes a new SVID when the agent rotates it. |
| `omega-ext-authz` | Envoy ext_authz v3 gRPC server. Maps the request to an AuthZEN 1.0 access evaluation and asks Omega: the subject is the SPIFFE ID Envoy verified on the mTLS connection (`{"type": "Spiffe", "id": ...}`, Cedar `Spiffe::"..."`), the action is the HTTP method, the resource is `{"type": "HttpPath", "id": <path without query>}`. No peer, a non-SPIFFE peer, a PDP error or a non-boolean decision is a deny. |

`omega-sds` exists because `omega agent` speaks the SPIFFE Workload API but not Envoy SDS, which is what Istio reads. Where SPIRE's agent serves both on one socket, Omega needs this extra container.

## Files

| File | What it is |
| --- | --- |
| `deploy/omega-values.yaml` | Values for the Omega Helm chart 0.17.0: trust domain `cluster.local`, SPIFFE IDs in Istio's `ns/<namespace>/sa/<service account>` form, the SPIFFE CSI driver, and the demo's Cedar policy. |
| `deploy/istiod-values.yaml` | Values for the istiod chart: the `omega` ext_authz provider and the `omega` injection template. |
| `deploy/ext-authz.yaml` | `omega-ext-authz` Deployment and Service. |
| `e2e/demo.yaml` | Demo namespace, workloads and policies. |
| `e2e/run.sh` | The end-to-end check. |

A workload opts in with two pod annotations:

```yaml
annotations:
  inject.istio.io/templates: sidecar,omega
  sidecar.istio.io/nativeSidecar: "false"
```

## Run the end-to-end check

Needs Docker, kind, kubectl, helm, jq and openssl.

```sh
make e2e        # KEEP=1 make e2e keeps the kind cluster
```

It creates a kind cluster, installs Omega 0.17.0 and Istio 1.32.1 from their Helm charts, builds the image, deploys the demo and checks that:

- `web`'s sidecar serves the certificate `spiffe://cluster.local/ns/demo/sa/web`, and validates peers with Omega's root and not istiod's;
- `client` can `GET /get` (200), and gets 403 for `POST /post` and `GET /headers`;
- `intruder`, which also has an Omega identity but no policy, gets 403, and Omega was asked about it by its SPIFFE ID;
- `web` saw the caller as `spiffe://cluster.local/ns/demo/sa/client` in `X-Forwarded-Client-Cert`;
- `outsider`, a sidecar with the default istiod identity, cannot connect.

CI runs it on every pull request that touches `istio/`. `make lint test` runs the Go checks and unit tests.

## What works today

- Sidecar-to-sidecar mTLS with Omega-issued X.509-SVIDs. `omega-sds` pushes a new SVID to Envoy on every Workload API update; the unit tests cover this, the end-to-end check does not wait for a rotation.
- Per-request authorization by Omega's Cedar PDP through `AuthorizationPolicy` `CUSTOM`.
- If `omega-sds` never comes up, `istio-agent` fails after `WORKLOAD_IDENTITY_SOCKET_TIMEOUT` instead of falling back to istiod's CA, because the template sets a non-default socket name (Istio 1.32 behaviour, not exercised by the end-to-end check).

## What does not

- Native sidecars. With them `istio-proxy` starts first and waits for an SDS socket that `omega-sds`, a regular container, cannot open yet; the pod opts out with the annotation above.
- Ingress and egress gateways, ambient mode (ztunnel) and federated trust domains: not configured or tested. `omega-sds` serves only the bundle of the pod's own trust domain.
- Production attestation. The Omega agent's Kubernetes workload attestor and a server without `--require-auth` are Omega's development and evaluation path ([ADR 0020](https://github.com/dyokto/omega/blob/main/docs/adr/0020-agent-side-kubernetes-workload-attestor.md)).
- Transport security to the PDP: `omega-ext-authz` calls Omega over plain HTTP inside the cluster.
- The image `ghcr.io/dyokto/omega-istio` is not published; `make image` builds it.
- Requests that carry a user identity (a bearer token) on top of the workload identity: use [portero](https://github.com/dyokto/portero), which verifies the token and asks the same PDP.
