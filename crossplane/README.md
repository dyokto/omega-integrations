# Crossplane: Omega domains and policies

A Crossplane v2 Composition that manages an Omega domain and the Cedar policies stored for it. A `ManagedDomain` in a namespace becomes one [provider-http](https://github.com/crossplane-contrib/provider-http) `Request` for the domain and one per policy, and provider-http calls Omega's API (`/v1/domains`, `/v1/policies`) over mTLS.

```yaml
apiVersion: omega.dyokto.io/v1alpha1
kind: ManagedDomain
metadata:
  name: payments
  namespace: team-payments
spec:
  domain: payments
  description: Payments team
  policies:
    - id: payments-read
      text: |
        permit (principal in Domain::"payments", action == Action::"read", resource);
```

Status: **experimental**. Tested against Omega 0.17.0, Crossplane 2.5.0, provider-http v1.0.16, function-go-templating v0.13.3 and function-auto-ready v0.7.5. The Configuration package is not published to a registry.

## What works

- Creating the domain (`POST /v1/domains`) with an optional description and admins, and deleting it when the `ManagedDomain` is deleted.
- Creating, updating and deleting stored policies (`/v1/policies`). Crossplane owns them: it updates with `If-Match: *`, so a change made in Omega directly is reverted on provider-http's next poll (one minute by default). Omega records every write in its audit chain with the Crossplane client identity as the actor.
- `make test` renders the Composition with `crossplane composition render` and validates the output, the examples and an invalid `ManagedDomain` with `crossplane resource validate`.
- `make e2e` runs [test/e2e.sh](test/e2e.sh) in kind against the released Omega image: it creates the domain and policy, evaluates AuthZEN requests the policy permits and denies, changes the policy from the XR, reverts a change made in Omega directly, and deletes everything. CI runs both on every pull request that touches this directory.

## What does not

- A domain's description and admins are set at creation only; Omega has no API to change them, so the XRD makes `domain`, `description` and `admins` immutable. Admin grants added later through `POST /v1/domains/{name}/admins` are not managed.
- Policy ids are global in Omega, not per domain. Two `ManagedDomain`s that use the same policy id overwrite each other's policy. Use a per-domain prefix.
- A Cedar policy is not confined to its domain: a `permit` in one `ManagedDomain` can name any principal or resource. That is why Omega only lets a `--domain-root-admin` write policies.
- Groups (`/v1/domains/{name}/groups`) are not managed.
- Omega's in-tree operator also creates domains from `OmegaDomain` objects. Use one or the other for a given domain.

## Security

The `ClusterProviderConfig` holds the client certificate of a `--domain-root-admin`. Anyone who can create a `ManagedDomain`, or a provider-http `Request` that names that `ClusterProviderConfig`, writes to Omega with root-admin authority. Grant `create` on `manageddomains.omega.dyokto.io` only to the people you would make Omega root admins, and do not grant `create` on `requests.http.m.crossplane.io` in tenant namespaces.

Omega must run with `--require-auth` and TLS: without `--require-auth`, Omega refuses every policy write.

## Install

1. Run Omega with `--tls-cert`, `--tls-key`, `--client-ca`, `--require-auth` and a `--domain-root-admin` for the Crossplane client identity, for example `spiffe://<trust-domain>/platform/crossplane`. [test/omega.yaml](test/omega.yaml) is the setup the end-to-end check uses.
2. Install the Configuration package. Crossplane pulls provider-http and the two functions it depends on and installs the XRD and the Composition:

   ```sh
   crossplane xpkg install configuration ghcr.io/dyokto/omega-crossplane:v0.1.0
   ```

   Without the CLI, apply a `Configuration` with `spec.package: ghcr.io/dyokto/omega-crossplane:v0.1.0`. To install from this directory instead, apply [provider.yaml](provider.yaml), [functions.yaml](functions.yaml), [package/definition.yaml](package/definition.yaml) and [package/composition.yaml](package/composition.yaml).
3. In `crossplane-system`, create the Secret `omega-ca` (key `ca.crt`, the CA of Omega's serving certificate) and the TLS Secret `omega-admin` (the client certificate whose URI SAN is the root admin's SPIFFE ID), then apply [examples/providerconfig.yaml](examples/providerconfig.yaml).
4. Create a `ManagedDomain` ([examples/manageddomain.yaml](examples/manageddomain.yaml)). `spec.omega.url` defaults to `https://omega.omega-system.svc:8443` and `spec.omega.providerConfigName` to `omega`.

The package is signed with cosign in GitHub Actions (keyless). To check it:

```sh
cosign verify ghcr.io/dyokto/omega-crossplane:v0.1.0 \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity-regexp '^https://github.com/dyokto/omega-integrations/\.github/workflows/crossplane-release\.yml@refs/tags/crossplane/v'
```

## Checks

```sh
make lint    # shellcheck, YAML parse
make build   # crossplane xpkg build -> bin/omega-domains.xpkg
make test    # render + validate (Docker, or FUNCTIONS/CROSSPLANE_BINARY, see test/render.sh)
make e2e     # kind cluster, Crossplane, provider-http, Omega
```

## Release

Push a tag `crossplane/vX.Y.Z`. [crossplane-release.yml](../.github/workflows/crossplane-release.yml) builds the package, pushes it to `ghcr.io/dyokto/omega-crossplane:vX.Y.Z` and signs it.
