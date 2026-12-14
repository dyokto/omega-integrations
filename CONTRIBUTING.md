# Contributing

The Dyokto [contributing guide](https://github.com/dyokto/.github/blob/main/CONTRIBUTING.md) applies. Every commit needs a [Developer Certificate of Origin](https://developercertificate.org/) sign-off (`git commit -s`); CI rejects pull requests with unsigned commits.

## Checks

Each integration directory has a `Makefile`. Before opening a pull request, run in the directory you changed:

```sh
make lint
make test
```

and from the repository root:

```sh
npx markdownlint-cli2 "**/*.md"
actionlint
```

The end-to-end targets (`make e2e`) create a kind cluster and need Docker, kind, kubectl and helm. CI runs them on every pull request that touches the directory.

## Security issues

Do not open a public issue. See [SECURITY.md](SECURITY.md).
