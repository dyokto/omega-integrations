# External Secrets Operator: Omega trust bundles

A `ClusterSecretStore` for [External Secrets Operator](https://external-secrets.io/)'s existing [Webhook provider](https://external-secrets.io/latest/provider/webhook/) that copies Omega's trust bundles into Kubernetes Secrets, so workloads that do not speak the SPIFFE Workload API can still verify Omega-issued SVIDs. No change to ESO and no adapter: only manifests.

| `remoteRef.key` | Omega endpoint | Content |
| --- | --- | --- |
| `bundle` | `GET /v1/bundle` | X.509 trust anchors (PEM), to verify X.509-SVIDs |
| `jwt-bundle` | `GET /v1/jwt/bundle` | JWKS, to verify JWT-SVIDs |
| `spiffe-bundle` | `GET /v1/spiffe-bundle` | SPIFFE trust domain bundle, both of the above in one document |

The store's URL template maps only these three keys. Any other key is sent to `/v1/unsupported-key`, which Omega answers with 404, so the sync fails (with ESO's default `deletionPolicy: Retain`) and the store never reaches another Omega path.

Status: **experimental**. Tested against Omega 0.17.0 and ESO 2.15.0 (`external-secrets.io/v1`).

## What works

- [clustersecretstore.yaml](clustersecretstore.yaml) and [examples/externalsecret.yaml](examples/externalsecret.yaml): one Secret with `bundle.pem`, `jwks.json` and `spiffe-bundle.json`, refreshed every five minutes (Omega's default `spiffe_refresh_hint`), so a CA rotation reaches the Secret within one refresh.
- `make e2e` runs [test/e2e.sh](test/e2e.sh) in kind against the released Omega image: it checks that the Secret holds exactly what Omega serves, verifies an X.509-SVID and a JWT-SVID Omega issued with the bundles from the Secret, and checks that an ExternalSecret for another key does not sync and that Omega refuses to issue to a caller without a client certificate.
- `make test` runs [test/contract.sh](test/contract.sh) against a local Omega binary, without Kubernetes.

CI runs both on every pull request that touches this directory.

## What does not, on purpose

ESO does not deliver SVIDs, only the bundles to check them.

- **X.509-SVID private keys.** The workload generates its key and sends Omega a CSR; the key never leaves the workload. A Secret holding an SVID key would put it in etcd and in front of everyone who can read Secrets in the namespace. Use `omega agent` (SPIFFE Workload API) or Omega's cert-manager Issuer.
- **JWT-SVIDs.** With `--require-auth`, Omega issues a JWT-SVID only to a caller whose mTLS client certificate carries that same SPIFFE ID. The Webhook provider takes a CA bundle but cannot present a client certificate, so it cannot authenticate as the workload. Without `--require-auth`, any client can mint any identity, so a store that works that way is an open CA. A JWT-SVID is also a bearer token that lives five minutes by default; copying it into a Secret widens who can use it. Fetch it from the Workload API.

## Requirements on Omega

TLS with `--require-auth` and `--client-cert-optional` ([ADR 0012](https://github.com/dyokto/omega/blob/main/docs/adr/0012-optional-client-certificates.md)): the bundles are served to callers without a client certificate, while issuance, writes and the PDP still require one. Without `--client-cert-optional`, the TLS handshake demands a client certificate and the store cannot connect. [test/omega.yaml](test/omega.yaml) is the setup the end-to-end check uses.

## Install

1. Install ESO.
2. In the `external-secrets` namespace, create the Secret `omega-ca` with key `ca.crt`: the CA that signed Omega's serving certificate (not Omega's SVID CA).
3. Change the host in [clustersecretstore.yaml](clustersecretstore.yaml) if Omega is not at `omega.omega-system.svc:8443`, and apply it.
4. Apply an ExternalSecret like [examples/externalsecret.yaml](examples/externalsecret.yaml) in the namespace that needs the bundle.

The bundles are public data, so a `ClusterSecretStore` usable from every namespace is deliberate. ESO writes Secrets by default; writing ConfigMaps needs ESO's `--unsafe-allow-generic-targets`.

## Checks

```sh
make lint    # shellcheck, Python and YAML parse
make test    # contract test against a local Omega (go install, pinned in the Makefile)
make e2e     # kind cluster, ESO, Omega
```
