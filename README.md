# omega-integrations

Reference integrations between [Omega](https://github.com/dyokto/omega) and the projects Omega deliberately does not ship: service meshes, gateways and other Kubernetes tools. Omega's [non-goals](https://github.com/dyokto/omega/blob/main/docs/non-goals.md) page says why these live outside the Omega repository.

Each directory is one integration, with its own README, manifests and end-to-end check. Every end-to-end check runs in CI against a released Omega image and Helm chart.

Status: **experimental**. Nothing here is released, and no images are published yet.

## License

Apache-2.0. See [LICENSE](LICENSE).
