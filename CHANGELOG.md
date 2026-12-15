# Changelog

All notable changes to `radoxv/otlphttp` are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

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
