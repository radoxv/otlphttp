## Summary & linked issue

<!-- Explain what changed and why. Link related issues (e.g. Fixes #123) and call out any intentional behaviour changes. -->

## Affected surface

- [ ] `otlphttp` core & config (`otlphttp.v`)
- [ ] `otlphttp` MPSC queue & byte reservation (`queue.v`)
- [ ] `otlphttp` OTLP/HTTP Protobuf encoder & reply decoder (`encode.v`)
- [ ] `otlphttp` drainer, Retry-After & backoff (`drain.v`)
- [ ] Build, Tools & CI (`Makefile`, `tools/`, `.github/`)
- [ ] DRIFT Contracts (`.drift/`, `tools/drift/tests/`)
- [ ] Documentation (`*.md`, `docs/`)

## Engineering & Compatibility Checklist

- [ ] Strict acyclic DAG and import allow-list preserved (`make check-imports`).
- [ ] Pre-construction byte reservation and fail-closed defaults preserved.
- [ ] Manual-memory and concurrency safety under `-gc none` verified (`make lsan` and `make tsan` pass with 0 leaks and 0 races on Linux).
- [ ] `v fmt -verify` and `v vet` produce no diagnostics.
- [ ] Docs and DRIFT contracts updated where behaviour changed (no weakened tests or unapproved contract edits).
- [ ] *(Recommended on green PRs)* Test-adequacy review considered with [Countergreen](https://github.com/rad-ox/countergreen) before merge.

## Local validation

```bash
make check-imports
make check-docs
make ext-probe
make fmt
make vet
make test
make lsan
make tsan
make bridge-provenance
# When DRIFT and vlint are available:
make check
```

## License

- [ ] I confirm that this contribution is submitted under the MIT License as set out in [LICENSE](../LICENSE) and [CONTRIBUTING.md](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md).
