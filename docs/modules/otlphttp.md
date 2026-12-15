# Module `otlphttp`

Import path: `import otlphttp`

## Overview

`otlphttp` is a single-module, explicit-lifetime OTLP/HTTP Protobuf exporter
for OpenTelemetry traces (`/v1/traces`) and logs (`/v1/logs`). It bridges
`observe.traces.SpanSinkRef` and `observe.logs.LogSinkRef` producers to a
caller-injected `TransportRef` without global singletons, hidden background
threads, or hidden network I/O.

## Allocated Error Codes (`264001..264099`)

| Constant | Code | Category | Meaning |
| :--- | :---: | :--- | :--- |
| `err_invalid_config` | `264001` | `invalid_input` | Zero/invalid `Limits`, nil `send_fn`, missing or duplicate `Resource`, bad path or backoff bounds |
| `err_uninitialized` | `264002` | `invalid_input` | Operation on zero-value or destroyed `Exporter` / sink |
| `err_closed` | `264003` | `closed` | Operation on closed `Exporter` or expired sink |
| `err_invalid_record` | `264004` | `invalid_input` | Invalid UTF-8, unset kind/level, invalid `TraceContext`, `NaN`/`Inf`, pre-1970 or inverted timestamps |
| `err_record_too_large` | `264005` | `limit_exceeded` | Single record (with envelope) exceeds `max_batch_bytes` or `max_queue_bytes` |
| `err_queue_full` | `264006` | `limit_exceeded` | Queue memory ceiling reached; newest record dropped (`dropped_local`) |
| `err_drainer_busy` | `264007` | `conflict` | Concurrent `drain()` call while another drainer is active |
| `err_invalid_context` | `264008` | `invalid_input` | Zero-value / uninitialized `base.context.Context` |
| `err_canceled` | `264009` | `canceled` | `ctx` already canceled at `drain()` entry |
| `err_deadline_exceeded` | `264010` | `timeout` | `ctx` deadline already expired at `drain()` entry |
| `err_encode_failed` | `264011` | `internal` / `limit_exceeded` | Internal Protobuf wire size overflow or encoding mismatch |
| `err_reply_too_large` | `264012` | `limit_exceeded` | Raw or decompressed HTTP reply exceeded `max_reply_raw_bytes` / `max_reply_bytes` / expansion ratio |
| `err_unsupported_encoding` | `264013` | `unsupported` | Unsupported `Content-Encoding` (only empty, `identity`, and `gzip` are accepted) |
| `err_corrupt_reply` | `264014` | `corrupt` | Malformed gzip stream, invalid Protobuf wire type, truncated field, invalid UTF-8, or negative rejected count |
| `err_invalid_retry_after` | `264015` | `invalid_input` / `limit_exceeded` | Malformed delta-seconds / IMF-fixdate or nanosecond overflow |
| `err_transport_failed` | `264016` | `unavailable` | Reserved code for caller transport failures |
| `err_reentrant_export` | `264017` | `conflict` | Active drainer thread attempted to emit telemetry back into the same exporter |
| `err_clock_domain_mismatch` | `264018` | `invalid_input` | `drain()` context monotonic clock domain does not match parked retry schedule |

## Public Types

- `Limits`: `max_queue_bytes` (logical pre-construction reserved payload + scope byte ceiling), `max_batch_bytes`, `max_reply_bytes`, `max_attempts` (all strictly positive; `max_batch_bytes <= max_queue_bytes`).
- `ResourceAttr`: `{ key string; value string }` for explicit OTLP `Resource.attributes`.
- `Config`: `limits`, `resource_attrs`, `service_name`, `scope_name`, `scope_version`, `traces_path` (default `/v1/traces`), `logs_path` (default `/v1/logs`), `retry_base_ms`, `retry_max_ms`, `max_retry_after_ms` (default `60_000` ms, or `retry_max_ms` if larger), `jitter_seed`, `max_reply_raw_bytes`, `max_reply_expansion_ratio`, optional `clock` (`observe.ClockRef`), and optional `sleep_fn` / `sleep_data`.
- `RequestView`, `HttpReply`, `SendFn`, `TransportRef`: zero-boxing borrowed HTTP transport contract (`POST`, `application/x-protobuf`). `HttpReply` strings are transport-owned borrowed views valid until the next `SendFn` call or `Exporter.destroy()`; `reply_buf` is fixed-capacity exporter-owned storage (`len == max_reply_raw_bytes`) written in place without resizing; `raw_body_bytes == 0` means full raw length equals `body_len`.
- `ExportReport`: cumulative `sent`, `rejected`, `dropped_local`, `unknown_outcome`, `attempts`, current `pending_bytes`, `pending_records`, `reserved_bytes`, `peak_reserved_bytes`, per-bucket `constructing_bytes` / `queued_bytes` / `inflight_bytes` / `retry_bytes`, plus `retry_deferred` and `next_retry_delay_ns`.
- `PartialSuccess`: decoded `Export*ServiceResponse` `partial_success` (`rejected`, `error_message`) with idempotent `destroy()`.
- `Exporter`: single-owner handle constructed by `new_exporter` or `new_exporter_with_config`.

## Public Functions & Methods

- `(l Limits) validate() !`
- `new_exporter(l Limits, send TransportRef) !Exporter`
- `new_exporter_with_config(cfg Config, send TransportRef) !Exporter`
- `(e Exporter) span_sink() !traces.SpanSinkRef`
- `(e Exporter) log_sink() !logs.LogSinkRef`
- `(e Exporter) report() ExportReport`
- `(e Exporter) is_closed() bool`
- `(mut e Exporter) drain(mut ctx bctx.Context) !ExportReport`
- `(mut e Exporter) close()`
- `(mut e Exporter) destroy()`
- `parse_retry_after_ns(header string, now_utc_sec i64) !u64`
- `decode_export_response(body []u8) !PartialSuccess`

## Wire Mapping Notes

- `observe.AttrKind.uint_val`: values `<= max_i64` encode as OTLP `AnyValue.int_value` (field 3, `int64`); values `> max_i64` encode losslessly as decimal `AnyValue.string_value` (field 1) to avoid silent negative wraparound.
- `observe.AttrKind.redacted`: always encodes as `AnyValue.string_value` using the redaction marker (default `'[REDACTED]'`), never inspecting numeric or boolean slots.
- `SpanView.scope_name` and `LogRecordView.target` populate `InstrumentationScope.name` (falling back to `Config.scope_name` when empty); consecutive queued records with distinct scope names split cleanly into separate FIFO batches.
