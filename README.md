# otlphttp

[![CI](https://img.shields.io/github/actions/workflow/status/radoxv/otlphttp/ci.yml?branch=main&label=CI&style=flat-square)](https://github.com/radoxv/otlphttp/actions/workflows/ci.yml)
![V 0.5.3](https://img.shields.io/badge/V-0.5.3-5D87BF?style=flat-square)
[![License: MIT](https://img.shields.io/badge/license-MIT-455A64?style=flat-square)](LICENSE)
[![Sponsor](https://img.shields.io/badge/sponsor-rad--ox-EA4AAA?style=flat-square&logo=githubsponsors)](https://github.com/sponsors/rad-ox)

Non-blocking OTLP/HTTP Protobuf traces and logs exporter for V (`V 0.5.3`),
with caller-injected transport, pre-construction MPSC byte reservation,
RFC 9110 `Retry-After` handling, and bounded reply decompression.

- **Pre-construction byte budget:** computes exact OTLP Protobuf wire sizes before allocation and atomically enforces `constructing + queued + inflight + retry <= max_queue_bytes` across concurrent MPSC producers (with queue ring metadata and drainer workspace separately bounded by `Limits`).
- **Zero lock during HTTP I/O:** producers never perform network I/O or wait for `drain()`; a single active drainer releases all locks across `TransportRef.send_fn` and retry waits.
- **Protocol & anti-bomb discipline:** canonical OTLP 1.x `/v1/traces` and `/v1/logs` Protobuf encoding, zero-retry `200 OK` `partial_success`, RFC 9110 delta-seconds and IMF-fixdate `Retry-After` with deadline-aware stop, and bounded gzip reply decompression via `codec.compress`.

## Installation

Add `otlphttp` and its direct dependencies to your `v.mod` (exact tested refs live in [`.github/workflows/ci.yml`](.github/workflows/ci.yml)):

```v
Module {
	name: 'my_app'
	version: '0.1.0'
	dependencies: [
		'https://github.com/radoxv/otlphttp',
		'https://github.com/radoxv/observe',
		'https://github.com/radoxv/codec',
		'https://github.com/radoxv/tasks',
		'https://github.com/radoxv/base',
	]
}
```

Or install into `VMODULES`:

```sh
v install https://github.com/radoxv/base
v install https://github.com/radoxv/observe
v install https://github.com/radoxv/codec
v install https://github.com/radoxv/tasks
v install https://github.com/radoxv/otlphttp
```

For verified multi-module installation from pinned release tarballs, see the
[organization distribution guide](https://github.com/radoxv/.github/blob/main/README.md#ecosystem-bill-of-materials-bom-and-clean-room-smoke-test).

## Quick Start

Connect `observe` spans and logs to an explicit-lifetime `otlphttp.Exporter`
with a caller-injected `TransportRef`:

```v
module main

import base.clock as bclock
import base.context as bctx
import base.errors
import observe.logs
import otlphttp

fn send_otlp(_ voidptr, req otlphttp.RequestView, mut _ []u8, mut _ bctx.Context) !otlphttp.HttpReply {
	assert req.method == 'POST'
	assert req.content_type == otlphttp.protobuf_content_type
	return otlphttp.HttpReply{
		status_code:  200
		content_type: otlphttp.protobuf_content_type
		body_len:     0
	}
}

fn run() ! {
	mut exp := otlphttp.new_exporter_with_config(otlphttp.Config{
		limits:       otlphttp.Limits{
			max_queue_bytes: 65536
			max_batch_bytes: 16384
			max_reply_bytes: 4096
			max_attempts:    3
		}
		service_name: 'orders-api'
		scope_name:   'orders.http'
	}, otlphttp.TransportRef{
		send_fn:   send_otlp
		user_data: unsafe { nil }
	})!
	defer {
		exp.destroy()
	}

	sink := exp.log_sink()!
	ts := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 9, .manual)!
	sink.write(logs.LogRecordView{
		timestamp: ts
		level:     .info
		target:    'orders.http'
		message:   'order accepted'
	})!

	mut ctx := bctx.background()
	rep := exp.drain(mut ctx)!
	assert rep.sent == 1
	assert rep.pending_bytes == 0
}

fn main() {
	run() or {
		errors.destroy_error(err)
		exit(1)
	}
}
```

See [`examples/basic/main.v`](examples/basic/main.v) for end-to-end `observe`
`Redactor`, `Tracer`, trace-correlated `Logger`, and `otlphttp.Exporter`
wiring (verified leak-free under `-gc none` with `make lsan`).

## Modules

| Module | Import | Summary |
| :--- | :--- | :--- |
| [otlphttp](docs/modules/otlphttp.md) | `import otlphttp` | `Limits`, `Config`, `ResourceAttr`, `TransportRef`, `Exporter`, `ExportReport`, OTLP/HTTP Protobuf `/v1/traces` and `/v1/logs` encoding, `parse_retry_after_ns`, `decode_export_response` |

## Documentation

- [Architecture & Import DAG](docs/architecture.md) · [API Design](docs/api-design.md)
- [Ownership, Lifetime & Concurrency](docs/ownership-lifetime.md) · [Mathematical Laws](docs/laws.md)
- [Behaviour Contracts (DRIFT)](docs/contract.md) · [Testing](docs/testing.md) · [Governance](docs/governance.md) · [Evidence](docs/evidence.md) · [Release Checklist](docs/release.md)

## Verification & Development

Pins live in [`.v-version`](.v-version), [`tools/v-commit`](tools/v-commit),
[`vlint.toml`](vlint.toml), [`tools/drift/cli-version`](tools/drift/cli-version),
and [`.github/workflows/ci.yml`](.github/workflows/ci.yml) (1 contract / 12
cases). Install direct and transitive `radoxv` dependencies in `~/.vmodules`
or as sibling checkouts.

```sh
V_C_ERROR_BUG_REPORT_DISABLED=1 make check   # full local verification gate (includes lsan + tsan)
make package                                  # reproducible source archive and SHA256SUMS in .build/dist
```

<details>
<summary>Individual verification targets</summary>

```sh
make check-imports     # enforce acyclic DAG and strict dependency allow-list
make check-docs        # version parity, Markdown links, DRIFT counts, Quick Start check
make ext-probe         # external VMODULES consumer build (GC default and -gc none + LSan)
make fmt               # check V formatting
make vet               # reject v vet diagnostics across production, test, and example files
make test              # run native unit/law suites + example (GC default)
make lsan              # run native suites + example under -gc none + ASan/LSan/UBSan
make tsan              # run concurrent suites under -gc none + ThreadSanitizer
make lint              # run vlint against vlint.toml
make drift-check       # validate .drift/ config, profile, and contract
make drift-gate        # run bridge suite + contract mutants + drift gate
make bridge-provenance # verify SHA-256 digests of vendored tools/drift/bridges/drift_v
```

</details>

Shared CI in [`radoxv/.github`](https://github.com/radoxv/.github) runs docs
checks, native Linux/Windows tests, Linux ASan/LSan/UBSan and TSan checks,
`vlint`, and DRIFT schema validation. The mutation-backed DRIFT gate runs
locally and on protected releases.

## Community & Support

- [Contributing](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md) · [Code of Conduct](https://github.com/radoxv/.github/blob/main/CODE_OF_CONDUCT.md)
- [Support](https://github.com/radoxv/.github/blob/main/SUPPORT.md) · [Security reporting](.github/SECURITY.md) · [Changelog](CHANGELOG.md)
- Sponsor development on GitHub Sponsors: [rad-ox](https://github.com/sponsors/rad-ox)

## License

MIT — see [`LICENSE`](LICENSE).
