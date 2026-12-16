# API Design — `radoxv/otlphttp`

## Principles

1. **Mechanism separated from policy:** `otlphttp` owns OTLP Protobuf encoding,
   bounded MPSC memory accounting, HTTP status classification, and retry
   scheduling. The caller injects policy (`Limits`, `Config`, `ResourceAttr`)
   and transport (`TransportRef`, optional `clock` and `sleep_fn`).
2. **Fail closed on zero values:** zero `Limits{}`, nil `TransportRef{}`,
   `new_exporter_with_config` without explicit `service_name` or
   `resource_attrs`, zero `Exporter{}`, uninitialized `base.context.Context{}`,
   malformed records, unsupported `Content-Encoding`, and malformed
   `Retry-After` headers all fail explicitly with stable error codes in
   `264001..264099`.
3. **Zero-boxing callback refs:** `TransportRef` (`SendFn` + `voidptr`) and
   `SleepFn` avoid V interface boxing leaks under `-gc none`, matching
   `observe.traces.SpanSinkRef` and `observe.logs.LogSinkRef`.
4. **Two constructors for ergonomics and explicitness:**
   - `new_exporter(l Limits, send TransportRef) !Exporter` provides the
     concise constructor with mandatory positive `Limits`, non-nil transport,
     and standard OTLP/HTTP paths (`/v1/traces`, `/v1/logs`).
   - `new_exporter_with_config(cfg Config, send TransportRef) !Exporter`
     requires explicit OTLP `Resource` metadata (`service_name` or
     `resource_attrs`) because `observe.traces.SpanView` and
     `observe.logs.LogRecordView` do not carry resource attributes.

## HTTP Status & Retry Semantics

| HTTP Status / Condition | Retryable? | Outcome Accounting |
| :--- | :---: | :--- |
| `200 OK` (valid body / empty) | **No** | `sent += batch - rejected`; `rejected += partial_success.rejected` (0 retries even when `rejected > 0`) |
| `200 OK` (corrupt / bomb / unsupported encoding / non-protobuf `Content-Type` / `rejected > batch`) | **No** | `unknown_outcome += batch` (never duplicate-send after `200 OK`) |
| `400` and permanent `4xx` (`!= 429`), `501` | **No** | `rejected += batch` (stops immediately on attempt 1) |
| `429`, `503` | Yes (up to `max_attempts`) | Honours `Retry-After` or seeded exponential backoff; on exhaustion `rejected += batch` |
| `502`, `504`, transport error / timeout | Yes (up to `max_attempts`) | Honours `Retry-After` (for `502`/`504`) or seeded exponential backoff; on exhaustion `unknown_outcome += batch` |
| `500` and other non-retryable status | **No** | `unknown_outcome += batch` |

## Deadline & Virtual-Clock Discipline

- Parsed `Retry-After` delays are capped at `Config.max_retry_after_ms`
  (default `60_000` ms, or `retry_max_ms` if larger) so an extreme server
  header cannot stall a signal indefinitely.
- If a required retry delay (`Retry-After` or computed backoff) exceeds
  `ctx.remaining()`, `drain(mut ctx)` parks the batch in `retry_batch`
  (`retry_bytes`), sets `ExportReport.retry_deferred = true` and a fresh
  `next_retry_delay_ns`, and **terminates the entire `drain()` call
  immediately without sleeping or making further HTTP calls**.
- Parked retry schedules record their originating monotonic clock
  `domain_id()`; calling `drain()` later with a context from a different clock
  domain fails closed with `err_clock_domain_mismatch` (`264018`) while
  preserving the parked batch.
- With a `base.clock.ManualClock` (`domain_id() != 0`):
  - If `Config.sleep_fn` is provided, `drain()` invokes `sleep_fn` and verifies
    that the required retry delay has elapsed on the virtual clock before
    retrying.
  - If `Config.sleep_fn` is nil, `drain()` never blocks or deadlocks; it defers
    the signal cleanly until the caller advances the virtual clock and calls
    `drain()` again.
- Pass a distinct non-zero `Config.jitter_seed` per exporter instance in fleet
  deployments to decorrelate exponential backoff across nodes.
