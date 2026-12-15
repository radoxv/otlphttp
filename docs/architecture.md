# Architecture & Import DAG — `radoxv/otlphttp`

## Design Goals

`radoxv/otlphttp` sits above `observe` in the `radoxv` dependency DAG so that
`observe` remains a single-dependency Layer-0 observability core while callers
who need OTLP/HTTP Protobuf export can opt into `otlphttp` without pulling in
a concrete HTTP client stack.

## Dependency DAG

```text
radoxv/otlphttp
  ├── radoxv/base       (base.clock, base.context, base.errors)
  ├── radoxv/observe    (observe, observe.traces, observe.logs)
  ├── radoxv/codec      (codec, codec.compress)
  └── radoxv/tasks      (tasks.resilience)
```

Runtime imports are strictly allow-listed and audited by `make check-imports`
(`tools/check_imports.py`). Production files never import `net`, `net.http`,
`os`, or `drift_v`.

## Internal File Split

| File | Responsibility |
| :--- | :--- |
| `otlphttp.v` | Public types (`Limits`, `Config`, `TransportRef`, `ExportReport`, `Exporter`), config validation, static `Resource` pre-encoding, lifecycle (`close`, `destroy`), thread-safe `report()`. |
| `encode.v` | Exact OTLP 1.x Protobuf wire size pre-calculation, single-pass `codec.Writer` encoding for `Resource`, `Span`, `LogRecord`, `ExportTraceServiceRequest`, `ExportLogsServiceRequest`, zero-`memdup` `partial_success` decoding, and anti-bomb `codec.compress` gzip reply decoding. |
| `queue.v` | MPSC `RecordQueue` ring buffer, producer quiescence gate, re-entrant drainer telemetry guard, oversized single-record rejection, and atomic pre-construction byte reservation (`constructing -> queued`). |
| `drain.v` | Single-drainer state machine (`err_drainer_busy`), lock-free `TransportRef.send_fn` execution, HTTP status classification, RFC 9110 `Retry-After` parser (delta-seconds + IMF-fixdate), `tasks.resilience` deterministic jitter backoff, and deadline-aware retry deferral. |

## Data Flow

1. **Producer path (MPSC, non-blocking):** `observe.traces.Tracer` or
   `observe.logs.Logger` invokes `span_sink()` / `log_sink()`. The callback
   validates the borrowed view, computes exact Protobuf wire size without
   allocating, rejects records whose minimal batch exceeds `max_batch_bytes`
   or `max_queue_bytes`, atomically reserves `constructing_bytes` under mutex,
   encodes outside the mutex into an exact-sized `[]u8`, and commits
   (`constructing_bytes -> queued_bytes`) into the signal's FIFO `RecordQueue`.
2. **Drainer path (single active drainer, lock-free I/O):** `drain(mut ctx)`
   alternates fairly between trace and log signals, checks due retry batches
   first, moves a bounded batch (`<= max_batch_bytes`) out under mutex
   (`queued/retry -> inflight`), releases the mutex before encoding the outer
   request envelope and invoking `TransportRef.send_fn`, decodes the bounded
   reply, and updates counters/retry state under mutex.
