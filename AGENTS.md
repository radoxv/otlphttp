# AGENTS.md — radoxv/otlphttp

V 0.5.3 explicit-lifetime, non-blocking OTLP/HTTP Protobuf exporter for
traces (`/v1/traces`) and logs (`/v1/logs`) with caller-injected `TransportRef`
(pin: `tools/v-commit`). Supports default GC and `-gc none`.

## Read by task

- **Orient:** start with `README.md`, `otlphttp.v`, `queue.v`, `encode.v`,
  `drain.v`, and nearby tests. Do not bulk-read `docs/`.
- **Public API:** read `docs/api-design.md` and `docs/modules/otlphttp.md`.
- **Ownership, manual memory (`-gc none`), or concurrency:** read
  `docs/ownership-lifetime.md`.
- **Covered behaviour:** read `.drift/contracts/otlphttp-core.toml` and
  `docs/contract.md`.
- **V compiler or `vlib` bugs:** follow the
  [upstream V guide](https://github.com/radoxv/.github/blob/main/docs/upstream-v.md).

## Hard invariants

- **Strict acyclic DAG:** runtime dependencies are strictly limited to
  `radoxv/base`, `radoxv/observe`, `radoxv/codec`, `radoxv/tasks`, and audited
  vlib modules (`math`, `sync`, `sync.stdatomic`, `time`). Zero hidden network
  or filesystem I/O (`net`, `net.http`, `os`, `drift_v` are forbidden in
  production). Run `make check-imports`.
- **Error-code range:** all `otlphttp` error codes live strictly within the
  allocated `264000..265999` range (root module `264001..264099`).
- **Pre-construction byte reservation:** always compute exact encoded byte
  sizes from borrowed views and atomically reserve `constructing_bytes` under
  mutex BEFORE allocating or encoding, maintaining
  `constructing_bytes + queued_bytes + inflight_bytes + retry_bytes <= limits.max_queue_bytes`
  at all times across concurrent MPSC producers.
- **Zero lock during HTTP I/O & single drainer:** `span_sink()` / `log_sink()`
  callbacks never perform network I/O or wait on `drain()`. `drain(mut ctx)`
  enforces a single active drainer (`err_drainer_busy`), releases internal locks
  across `TransportRef.send_fn` and retry waits, and blocks re-entrant
  telemetry emission from the active drainer thread (`err_reentrant_export`).
- **Protocol & anti-bomb safety:** never retry `200 OK` `partial_success` or
  permanent `4xx`/`500`/`501` replies; honour RFC 9110 `Retry-After`
  (delta-seconds and IMF-fixdate) and deterministic backoff, stopping
  immediately when required delay exceeds remaining `ctx` deadline; enforce
  both compressed raw reply cap (`max_reply_raw_bytes`) and bounded gzip
  decompression (`max_reply_bytes` + expansion ratio via `codec.compress`).
- **Manual-memory (`-gc none`) & thread safety:** keep `close()` / `destroy()`
  quiescent and strictly idempotent, release `IError` via
  `errors.destroy_error(err)`, and verify 0 leaks (`make lsan`) and 0 races
  (`make tsan`). Always set `V_C_ERROR_BUG_REPORT_DISABLED=1`.
- **Evidence integrity ([Assertide](https://github.com/rad-ox/assertide)):**
  never weaken checks or oracles, never fabricate or replay proof, never edit
  trust roots or workflows without explicit owner approval, and never run
  `drift approve` on the owner's behalf.
- **Changelog & review:** update `CHANGELOG.md` under `## [Unreleased]` for
  code, build, and contract PRs (or apply `skip-changelog`).

## Verify

- Targeted: `make check-imports`, `make check-docs`, `make ext-probe`,
  `make fmt`, `make vet`, `make test`, `make lsan`, `make tsan`, `make lint`.
- Independent wire oracle: `python3 tools/otlp_proto_oracle.py`.
- Full: `make check` adds `drift-check`, `drift-gate` (requires owner approval
  of `.drift/`), and `bridge-provenance`.
