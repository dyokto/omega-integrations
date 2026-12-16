# omega-integrations

> [!NOTE]
> Archived on 2026-12-17. Nobody was using it, and the work goes to [dyokto/visado](https://github.com/dyokto/visado) and [dyokto/demo](https://github.com/dyokto/demo) for now. The code still works against the omega version it was tested with. Open an issue on [dyokto/omega](https://github.com/dyokto/omega) if you need it back.

Reference integrations between [Omega](https://github.com/dyokto/omega) and the projects Omega deliberately does not ship: service meshes, gateways and other Kubernetes tools. Omega's [non-goals](https://github.com/dyokto/omega/blob/main/docs/non-goals.md) page says why these live outside the Omega repository.

Each directory is one integration, with its own README and its own CI workflow. The end-to-end checks run in kind against a released Omega image and Helm chart.

| Directory | What it does |
| --- | --- |
| [istio](istio/) | Istio sidecars take their mTLS identity from `omega agent` (through a small SDS bridge), and `AuthorizationPolicy` `CUSTOM` asks Omega's AuthZEN PDP through an ext_authz adapter |
| [linkerd](linkerd/) | A Linkerd proxy (mesh expansion mode, as an `ExternalWorkload`) takes its mesh identity from `omega agent` over the SPIFFE Workload API, and Linkerd's authorization policy applies to it. Identity only: Linkerd has no external authorization hook |
| [gateway-api](gateway-api/) | Design proposal: Gateway API's experimental `ExternalAuth` filter in front of Omega's AuthZEN PDP, and the gaps upstream. The example HTTPRoute is validated against the v1.7.0 CRDs |
| [crossplane](crossplane/) | Crossplane v2 Composition (provider-http) that manages Omega domains and stored Cedar policies |
| [external-secrets](external-secrets/) | External Secrets Operator Webhook store that copies Omega's trust bundles (PEM, JWKS, SPIFFE bundle) into Secrets; SVIDs deliberately not delivered |

Status: **experimental**. Nothing here is released, and no images are published yet.

## License

Apache-2.0. See [LICENSE](LICENSE).
