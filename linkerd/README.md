# Linkerd

A Linkerd proxy that takes its mesh identity (its X.509-SVID) from `omega agent` over the SPIFFE Workload API. Linkerd has no external authorization hook, so this integration covers identity only. Authorization stays with Linkerd's own policy resources.

The proxy uses Linkerd's mesh expansion mode, the mode Linkerd documents for [non-Kubernetes workloads with SPIRE](https://linkerd.io/2-edge/tasks/adding-non-kubernetes-workloads/). `omega agent` serves the same Workload API calls the proxy makes to a SPIRE agent (`FetchX509SVID`). Linkerd sees the workload as an `ExternalWorkload`, and clients get its SPIFFE ID from the destination controller.

## What is here

| File | What it is |
| --- | --- |
| [versions.env](versions.env) | Omega chart, Linkerd, Linkerd proxy image (by digest), Gateway API and kind node versions. |
| [omega-values.yaml](omega-values.yaml) | Omega chart values: trust domain `root.linkerd.cluster.local`, the agent's Kubernetes workload attestor, the SPIFFE CSI driver. |
| [manifests/omega-netpol.yaml](manifests/omega-netpol.yaml) | NetworkPolicy: only the Omega agents may reach the Omega server's API port. |
| [manifests/external.yaml](manifests/external.yaml) | The `ext-server` pod: proxy-init, a Linkerd proxy with `LINKERD2_PROXY_IDENTITY_SPIRE_WORKLOAD_API_ADDRESS` pointing at the CSI-mounted `agent.sock`, and an HTTP app. |
| [manifests/external-workload.yaml](manifests/external-workload.yaml) | The `ExternalWorkload` for that pod (identity `spiffe://root.linkerd.cluster.local/ns/ext/sa/ext-server`) and a `Service` that selects it. |
| [manifests/policy.yaml](manifests/policy.yaml) | `Server`, `MeshTLSAuthentication` and `AuthorizationPolicy`: only the meshed `client` service account may call port 8080. |
| [manifests/wrong-identity.yaml](manifests/wrong-identity.yaml) | The same pod under an identity it does not hold, for the negative check. |
| [manifests/clients.yaml](manifests/clients.yaml) | Two injected clients (`client`, `other`), one pod that is not meshed, and an openssl pod that reads the proxy's certificate. |
| [e2e.sh](e2e.sh) | The end-to-end check. |

## Run

```sh
make e2e    # kind cluster, Omega, Linkerd, checks; deletes the cluster afterwards
make lint   # shellcheck and kubeconform
```

Needs `kind`, `kubectl`, `helm`, `openssl`, `curl` and Docker. `KEEP_CLUSTER=1 make e2e` keeps the cluster. CI runs the same target in [linkerd.yml](../.github/workflows/linkerd.yml).

`make e2e` installs the released Omega chart and Linkerd's edge Helm charts, adds Omega's root (from `GET /v1/bundle`) to Linkerd's trust anchors, then checks:

1. The certificate the `ext-server` proxy presents has the URI SAN `spiffe://root.linkerd.cluster.local/ns/ext/sa/ext-server`, chains to Omega's root and not to Linkerd's trust anchor, and the Omega agent log shows it attested that pod.
2. The meshed `client` pod gets a 200 from `ext-server` through its Service. The client proxy's metrics show an outbound mTLS connection with that SPIFFE ID as `server_id`, the `ext-server` proxy's metrics show the inbound connection with the client's Linkerd identity as `client_id`, and the app received that identity in `l5d-client-id`.
3. The meshed `other` pod and the unmeshed pod get 403 from the `ext-server` proxy.
4. A second `ExternalWorkload` and Service for the same pod, registered with an identity Omega did not issue to it ([manifests/wrong-identity.yaml](manifests/wrong-identity.yaml)), gets an error from the client's proxy (not 200, not 403), and the client proxy logs `certificate does not match TLS identity` for the pod's address: the client checks the SPIFFE ID in the certificate before it sends the request.
5. The unmeshed pod cannot connect to `omega-server:8080` (`POST /v1/svid` times out or is refused), while the agent can (check 1 needs it).

## What works today and what does not

- Works: a proxy started in mesh expansion mode gets its SVID from `omega agent`, serves it to meshed clients, and is subject to Linkerd's authorization policy. Clients in the cluster keep their identity from Linkerd's identity service.
- Pods injected by Linkerd cannot take this path. The proxy injector always configures Linkerd's identity service, so a workload with an Omega identity is run as an `ExternalWorkload` with a hand-written proxy, as here.
- Linkerd's trust anchors must include Omega's root, or no injected proxy accepts the Omega-issued certificate. The proxy reads its trust anchors from `LINKERD2_PROXY_IDENTITY_TRUST_ANCHORS` and ignores the bundle in the Workload API response, so a change of Omega's root means updating that bundle on both sides.
- The SVID must be ECDSA P-256 (the only signature scheme the Linkerd proxy offers). Omega's built-in CA issues P-256.
- The `ExternalWorkload` `Ready` condition is set by `e2e.sh`. Nothing in Linkerd probes it.
- Not for production. The Omega server runs without `--require-auth`, because the agent's Kubernetes workload attestor needs that ([ADR 0020](https://github.com/dyokto/omega/blob/main/docs/adr/0020-agent-side-kubernetes-workload-attestor.md)). Without it, `POST /v1/svid` issues an SVID for any `root.linkerd.cluster.local` ID to anyone who can reach `omega-server`, and every proxy in the mesh accepts that SVID because Omega's root is a trust anchor. [manifests/omega-netpol.yaml](manifests/omega-netpol.yaml) limits the API port to the agent pods, and check 5 tests it; that only holds where the CNI enforces NetworkPolicy (kindnet does). The agents themselves can still get an SVID for any ID, so a compromised node agent can impersonate any workload.
- This integration cannot run against an Omega server with `--require-auth` today, with either attestor. The agent requests SVIDs for the workload's ID, not its own, and an authenticated server only lets a caller renew its own ID (`caller may not issue an SVID for a different identity`). Attesting by UID (`agent.uidMap`) instead of by pod does not change this.
- The trust domain `root.linkerd.cluster.local` is the one Linkerd's mesh expansion docs use.
