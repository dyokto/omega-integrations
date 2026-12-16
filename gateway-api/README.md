# Gateway API authorization with Omega's AuthZEN PDP

Status: **design proposal**. Nothing here has been submitted to Gateway API, and this directory ships no code. Gateway API facts are as of v1.7.0 (released 2026-10-29), read on 2026-12-15.

Omega is an OpenID AuthZEN 1.0 policy decision point (PDP). A Kubernetes Gateway API implementation is a policy enforcement point (PEP) candidate: it sees every request and can refuse it. This page describes how to connect the two with the API that exists today, what that path cannot express, and what Omega would ask of Gateway API if it asked for anything.

## Where Gateway API is today

| Item | State in v1.7.0 | Source |
| --- | --- | --- |
| [GEP-1494](https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/geps/gep-1494/index.md) "HTTP Auth in Gateway API" | Experimental. Phase 1 (an HTTPRoute filter) is in the API; Phase 2 (a Policy that defaults the filter at Gateway or HTTPRoute scope) is not | [metadata.yaml](https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/geps/gep-1494/metadata.yaml) |
| HTTPRoute filter `type: ExternalAuth` (`HTTPExternalAuthFilter`) | Experimental channel only. Added in v1.4.0 ([#4001](https://github.com/kubernetes-sigs/gateway-api/pull/4001)). Not available on GRPCRoute | [httproute_types.go](https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/apis/v1/httproute_types.go) |
| Listener pre-routing filters, `Listener.filters.requests[]` with `type: ExternalAuth` (also on ListenerSet, [#5370](https://github.com/kubernetes-sigs/gateway-api/pull/5370)) | New in v1.7.0, experimental ([GEP-5224](https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/geps/gep-5224/index.md); the GEP text and CHANGELOG say Experimental, its metadata.yaml still says Implementable). Feature name `GatewayListenerFilters` | [gateway_types.go](https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/apis/v1/gateway_types.go) |
| Conformance tests for ExternalAuth | None yet. Open issue [#5082](https://github.com/kubernetes-sigs/gateway-api/issues/5082); open pull requests [#5113](https://github.com/kubernetes-sigs/gateway-api/pull/5113) (HTTPRoute ExternalAuth) and [#5487](https://github.com/kubernetes-sigs/gateway-api/pull/5487) (pre-routing filters) | |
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

Implementation support, from each project's own docs and code (there are no conformance results to cite): Cilium 1.20 (gRPC and HTTP), NGINX Gateway Fabric 2.7 and later (`protocol: HTTP` only, with experimental features enabled), agentgateway (HTTPRoute and Listener), and Istio through its agentgateway controller. kgateway has its own GatewayExtension `type: ExtAuth` instead of the Gateway API filter. Envoy Gateway v1.10 does not implement the filter; it has its own [`SecurityPolicy.spec.extAuth`](https://gateway.envoyproxy.io/docs/tasks/security/ext-auth/), which speaks the same ext_authz protocol. Treat this list as a snapshot and check the implementation before relying on it.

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
                | POST /access/v1/evaluation (AuthZEN 1.0 §6, §10.1)
                v
            Omega (Cedar PDP, audit log)
```

Two PEPs already exist in Dyokto, and they differ only in where the subject comes from:

| Traffic | Subject | PEP |
| --- | --- | --- |
| North-south: a person or an external client with a bearer token | The verified JWT's `sub` | [portero](https://github.com/dyokto/portero) (verifies the token against a JWK Set, maps routes, caches decisions) |
| East-west between Istio sidecars (`AuthorizationPolicy` `CUSTOM`); gateways and waypoints are not tested | The SPIFFE ID of the verified peer certificate (`CheckRequest.attributes.source.principal`) | `omega-ext-authz` in [../istio](../istio) |

An HTTPRoute then looks like this ([examples/httproute.yaml](examples/httproute.yaml); CI checks it with a server-side dry run against the v1.7.0 experimental CRDs, see below):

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

With `protocol: HTTP` the gateway sends the client's method and path (appended to `http.path`) and a few headers, with no body unless `forwardBody` is set, and only a 200 means allow. An AuthZEN PDP needs a `POST` with an evaluation as the body, so it rejects these calls and the route denies everything. And if something did send a valid evaluation, a deny comes back as `200 OK` with `{"decision": false}` (AuthZEN 1.0 §5.5, §10.1.2), which the filter reads as an allow. Either way a PEP that turns the decision into a status code is needed; portero's HTTP forward-auth endpoint does that.

### 3. Keep AuthZEN out of the Gateway API type

An obvious extension would be a third `protocol` value, `AuthZEN`, so a gateway calls a PDP without an adapter. This proposal does not ask for it:

- GEP-1494 chose ext_authz because Envoy-based data planes already speak it and the others have similar hooks, and it also standardized an HTTP mode. A third wire protocol would be implemented by few.
- How an HTTP request becomes subject, action and resource is the hard part, and it is deployment policy (which claim is the subject, which route template is the resource). AuthZEN has no normative mapping for API gateways: the working group's API gateway interop scenario ([`interop/authzen-api-gateways`](https://github.com/openid/authzen/tree/main/interop/authzen-api-gateways)) and the members' REST API Gateway Profile proposal, which portero follows by default, are both non-normative. Freezing one mapping into a Kubernetes API would be premature.
- The adapter is small and stateless, and it is the natural place for a decision cache and for failing closed.

### 4. What Omega would ask of Gateway API

If Omega engaged upstream, these are the gaps that matter to an external PDP, in order:

1. **Say what identity the authorization service receives.** GEP-1494 is silent on it. For `GRPC`, Envoy puts the first URI SAN of the verified downstream certificate in `attributes.source.principal` (falling back to a DNS SAN, then the Subject), but that is Envoy behaviour, not a Gateway API guarantee; whether agentgateway fills it in is unverified. A sentence in the filter's documentation that, when the listener verified a client certificate, its SPIFFE ID (URI SAN) is sent as the source principal would make the east-west case portable. This matters most for Listener-level filters (GEP-5224) on mesh waypoints.
2. **Conformance tests** for `ExternalAuth` with `GRPC` (the open work above), including the fail-closed case. The API already says "If there is any problem communicating with the external service, this filter MUST fail closed"; a test would hold implementations to it.
3. **An external decision for L7 authorization policy.** GEP-3779 is `ALLOW`-only and decides inside the data plane from a static list of identities. When L7 policy is designed (#3770), let a policy delegate the decision to an external service, as Istio's `AuthorizationPolicy` does with `action: CUSTOM`, and name that service with `HTTPExternalAuthFilter` rather than a new type.
4. **GEP-1494 Phase 2**, the defaulting Policy, so a platform team can require authorization for every route on a Gateway instead of every route owner adding the filter.

## Non-goals

Omega is a control plane: it ships no gateway or data plane ([non-goals](https://github.com/dyokto/omega/blob/main/docs/non-goals.md)), and the ext_authz bridge lives outside the binary (portero, `omega-ext-authz`).

## Checks

`make validate` (Docker, kind and kubectl) installs the Gateway API v1.7.0 experimental CRDs in a kind cluster, dry-runs the example HTTPRoute against the API server, and checks that the CRD rejects an `ExternalAuth` filter with `protocol: GRPC` and no `grpc` block. CI runs it on every pull request that touches this directory.

## What is not done

- No Gateway API implementation runs here, so no request goes through a gateway to Omega in this directory. The ext_authz-to-Omega path is checked end to end with Istio sidecars in [../istio](../istio), and portero's examples check it with Envoy and Traefik.
- Nothing has been proposed upstream.
