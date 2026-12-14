# Gateway API authorization with Omega's AuthZEN PDP

Status: **design proposal**. Nothing here has been submitted to Gateway API, and this directory ships no code. Gateway API facts are as of v1.7.0 (released 2026-10-29), read on 2026-12-15.

Omega is an OpenID AuthZEN 1.0 policy decision point (PDP). A Kubernetes Gateway API implementation is a policy enforcement point (PEP) candidate: it sees every request and can refuse it. This page describes how to connect the two with the API that exists today, what that path cannot express, and what Omega would ask of Gateway API if it asked for anything.

## Where Gateway API is today

| Item | State in v1.7.0 | Source |
| --- | --- | --- |
| [GEP-1494](https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/geps/gep-1494/index.md) "HTTP Auth in Gateway API" | Experimental. Phase 1 (an HTTPRoute filter) is in the API; Phase 2 (a Policy that defaults the filter at Gateway or HTTPRoute scope) is not | [metadata.yaml](https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/geps/gep-1494/metadata.yaml) |
| HTTPRoute filter `type: ExternalAuth` (`HTTPExternalAuthFilter`) | Experimental channel only. Added in v1.4.0 ([#4001](https://github.com/kubernetes-sigs/gateway-api/pull/4001)). Not available on GRPCRoute | [httproute_types.go](https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/apis/v1/httproute_types.go) |
| Listener pre-routing filters, `Listener.filters.requests[]` with `type: ExternalAuth` | New in v1.7.0, experimental ([GEP-5224](https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/geps/gep-5224/index.md), Implementable) | [gateway_types.go](https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/apis/v1/gateway_types.go) |
| Conformance tests for ExternalAuth | None yet. Open: [#5082](https://github.com/kubernetes-sigs/gateway-api/issues/5082), [#5113](https://github.com/kubernetes-sigs/gateway-api/issues/5113), [#5487](https://github.com/kubernetes-sigs/gateway-api/issues/5487) | |
| [GEP-3779](https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/geps/gep-3779/index.md) "Identity Based Authz for east-west traffic" (GAMMA) | Implementable, not in the API. `ALLOW` only, sources are ServiceAccounts or SPIFFE IDs, L4 only. No external decision point | [metadata.yaml](https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/geps/gep-3779/metadata.yaml) |
| L7 authorization policy for gateways and mesh | An open issue, [#3770](https://github.com/kubernetes-sigs/gateway-api/issues/3770), no GEP text | |
| OpenID AuthZEN | Not mentioned in any GEP or API type | |

The `ExternalAuth` filter fields (`HTTPExternalAuthFilter` at v1.7.0):

| Field | Meaning |
| --- | --- |
| `protocol` | `GRPC` or `HTTP` |
| `backendRef` | The authorization service. TLS to it is configured with BackendTLSPolicy |
| `grpc.allowedHeaders` | Request headers sent to a `GRPC` service, which "must use the Envoy ext_authz protocol" (`envoy.service.auth.v3.Authorization`) |
| `http.path`, `http.allowedHeaders`, `http.allowedResponseHeaders` | For `HTTP`: a 200 from the service allows the request, any other status denies it |
| `forwardBody.maxSize` | How much of the request body to buffer and send |

Implementation support, from each project's own docs and code (there are no conformance results to cite): Cilium 1.20 (gRPC and HTTP), NGINX Gateway Fabric 2.7, agentgateway (HTTPRoute and Listener), and kgateway and Istio through their agentgateway data plane. Envoy Gateway v1.10 does not implement the filter; it has its own [`SecurityPolicy.spec.extAuth`](https://gateway.envoyproxy.io/docs/tasks/security/ext-auth/), which speaks the same ext_authz protocol. Treat this list as a snapshot and check the implementation before relying on it.

## Proposal

### 1. Use `ExternalAuth` with `protocol: GRPC` and an ext_authz-to-AuthZEN PEP

No new API is needed to put Omega behind a Gateway API gateway. The gateway calls an Envoy ext_authz v3 gRPC service; that service maps the request to an AuthZEN access evaluation, calls `POST /access/v1/evaluation` on Omega, and turns the boolean decision into allow or deny.

```text
client --> Gateway (HTTPRoute, ExternalAuth filter, protocol GRPC)
                |
                | envoy.service.auth.v3.Authorization/Check
                v
            PEP adapter  -- maps the request, fails closed
                |
                | POST /access/v1/evaluation (AuthZEN 1.0 §6)
                v
            Omega (Cedar PDP, audit log)
```

Two PEPs already exist in Dyokto, and they differ only in where the subject comes from:

| Traffic | Subject | PEP |
| --- | --- | --- |
| North-south: a person or an external client with a bearer token | The verified JWT's `sub` | [portero](https://github.com/dyokto/portero) (verifies the token against a JWK Set, maps routes, caches decisions) |
| East-west through a gateway or waypoint that terminates mesh mTLS | The SPIFFE ID of the verified peer certificate (`CheckRequest.attributes.source.principal`) | `omega-ext-authz` in [../istio](../istio) |

An HTTPRoute then looks like this (field names checked against the v1.7.0 types; not exercised by a test in this repository):

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: todos
spec:
  parentRefs:
    - name: edge
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /todos
      filters:
        - type: ExternalAuth
          externalAuth:
            protocol: GRPC
            backendRef:
              name: portero
              port: 9191
            grpc:
              allowedHeaders: ["authorization"]
      backendRefs:
        - name: todos
          port: 8080
```

Envoy Gateway users get the same result with a `SecurityPolicy` whose `extAuth.grpc.backendRefs` points at the PEP.

### 2. Do not point `protocol: HTTP` at Omega directly

With `protocol: HTTP` the gateway forwards a copy of the original request and treats any 200 as an allow. An AuthZEN PDP answers a deny with `200 OK` and `{"decision": false}` (AuthZEN 1.0 §6.2), and it expects an AuthZEN evaluation as the body, not the original request. Pointing the filter at `/access/v1/evaluation` therefore allows every request. A PEP that translates the decision into a status is required either way; portero's HTTP forward-auth endpoint does exactly that.

### 3. Keep AuthZEN out of the Gateway API type

An obvious extension would be a third `protocol` value, `AuthZEN`, so a gateway calls a PDP without an adapter. This proposal does not ask for it:

- ext_authz is what GEP-1494 standardized on because most data planes already speak it; a second wire protocol would be implemented by few.
- How an HTTP request becomes subject, action and resource is the hard part, and it is deployment policy (which claim is the subject, which route template is the resource). AuthZEN itself has no normative mapping for API gateways yet; its working group keeps API gateway interop material under [`interop/authzen-api-gateways`](https://github.com/openid/authzen/tree/main/interop/authzen-api-gateways). Freezing one mapping into a Kubernetes API would be premature.
- The adapter is small and stateless, and it is the natural place for a decision cache and for failing closed.

### 4. What Omega would ask of Gateway API

If Omega engaged upstream, these are the gaps that matter to an external PDP, in order:

1. **Say what identity the authorization service receives.** GEP-1494 is silent on it. For `GRPC`, Envoy-based data planes put the verified downstream certificate's URI SAN in `attributes.source.principal`, but that is Envoy behaviour, not a Gateway API guarantee. A sentence in the filter's documentation that, when the listener verified a client certificate, its SPIFFE ID (URI SAN) is sent as the source principal would make the east-west case portable. This matters most for Listener-level filters (GEP-5224) on mesh waypoints.
2. **Conformance tests** for `ExternalAuth` with `GRPC` (the open issues above), including the fail-closed case: an unreachable authorization service must deny.
3. **An external decision for L7 authorization policy.** GEP-3779 is `ALLOW`-only and decides inside the data plane from a static list of identities. When L7 policy is designed (#3770), let a policy delegate the decision to an external service by reusing `HTTPExternalAuthFilter`, as Istio's `AuthorizationPolicy` does with `action: CUSTOM`, rather than inventing another way to name the service.
4. **GEP-1494 Phase 2**, the defaulting Policy, so a platform team can require authorization for every route on a Gateway instead of every route owner adding the filter.

## Non-goals

Omega does not ship a gateway, a Gateway API controller, or an ext_authz implementation inside the Omega binary ([non-goals](https://github.com/dyokto/omega/blob/main/docs/non-goals.md)).

## What is not done

- No end-to-end check here: no Gateway API implementation runs in CI in this directory. The ext_authz-to-Omega path itself is checked end to end with Istio in [../istio](../istio), and portero's examples check it with Envoy and Traefik.
- Nothing has been proposed upstream.
