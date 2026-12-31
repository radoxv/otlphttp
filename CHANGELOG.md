# Changelog

All notable changes to `radoxv/otlphttp` are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

- Add a fail-closed Linux CI gate requiring 70% line coverage in each executable library source file.


- **Tooling (`vlint.toml`):** enable `vlint 0.3.6` rules `mem-spawn-stack-addr-leak = "error"` (`vlang/v#35004`) and `mem-uninit-voidptr-hazard = "warn"` (76/76 rules).
- Bump `tools/drift/cli-version` to `0.16.2` and enable `vlint 0.3.5` (74 rules: `build-prod-lto-perf`, `mem-unsafe-mut-alias-hazard`).

## 0.1.1 - 2026-12-17
### Changed

- Tighten `Config` endpoint path validation (`traces_path`, `logs_path`) to a
  conservative ASCII subset of RFC 9112 `origin-form` (rejecting non-ASCII
  bytes, leading `//`, fragments `#`, backslashes, `[` / `]` and other
  forbidden URI delimiters, and malformed `%` escapes) and enforce control-byte
  rejection consistently for `service.name` in `resource_attrs`. Callers using
  unencoded non-ASCII paths or malformed escapes now receive
  `err_invalid_config`.
- Validate non-empty `HttpReply.content_type` on `200 OK` replies against
  `application/x-protobuf` (case-insensitive, OWS-trimmed, optional `;`
  parameters permitted without control bytes or invalid UTF-8); non-protobuf
  media types and header control bytes now classify as `unknown_outcome` with
  zero retries, while an empty `content_type` skips media-type checking.
- Add `[Assertide]` reference in `AGENTS.md`.

### Fixed

- Track `active_closers` during `close()` quiescence so concurrent `close()`
  waiters and re-entrant `destroy()` from `SendFn` / `SleepFn` never reclaim
  `ExporterState` before every `close()` waiter exits.
- Replace saturating `not_before_ns` retry deadline arithmetic with
  overflow-free elapsed timing `(parked_at_ns, retry_delay_ns)` so retry delays
  near `max_u64` monotonic clock values can never shorten prematurely.
- Reject non-standard Protobuf tags exceeding 32 bits (`tag > max_u32`) in
  `decode_export_response` (matching `google.protobuf`).
- Validate full `Retry-After` delta-seconds digit syntax before reporting
  overflow (so malformed trailing delimiters classify as `.invalid_input`
  rather than `.limit_exceeded`) and clamp valid overflowing `Retry-After`
  values monotonically to `max_retry_after_ms`.
- Add regression, boundary, `-gc none` ASan/LSan, and TSan tests covering all
  of the above plus malformed `200 OK` reply fields, `4xx`/`502`/timeout/cancel
  paths, concurrent `close()` + re-entrant `destroy()`, and bounded
  synchronization in `otlphttp_laws_test.v`.

## 0.1.0 - 2026-12-15

### Added

- Explicit-lifetime OTLP/HTTP Protobuf exporter (`otlphttp.v`, `queue.v`,
  `encode.v`, `drain.v`) for `/v1/traces` (`ExportTraceServiceRequest`) and
  `/v1/logs` (`ExportLogsServiceRequest`) with caller-injected `TransportRef`.
- Pre-construction MPSC byte reservation enforcing
  `constructing + queued + inflight + retry <= max_queue_bytes`, explicit
  oversized single-record rejection (`err_record_too_large`), and drop-newest
  backpressure (`dropped_local`, `err_queue_full`).
- Single active drainer (`err_drainer_busy`), lock-free HTTP I/O and retry
  waits, re-entrant transport telemetry guard (`err_reentrant_export`), and
  quiescent idempotent `close()` / `destroy()`.
- OTLP 1.x Protobuf wire encoder and `Export*ServiceResponse` `partial_success`
  decoder with anti-decompression-bomb gzip reply decoding (`codec.compress`)
  and `google.protobuf` wire-parity oracle (`tools/otlp_proto_oracle.py`).
- HTTP status and RFC 9110 `Retry-After` (delta-seconds and IMF-fixdate)
  retry state machine with deterministic seeded exponential backoff
  (`tasks.resilience`) and deadline-aware stop preventing premature retries.
- Unit, law, 60-second virtual-clock 1 MiB MPSC outage, ASan/LSan/UBSan,
  ThreadSanitizer, `vlint`, external `VMODULES` probe, and DRIFT contract
  (`otlphttp-core.toml`, 12 cases) verification suites.
