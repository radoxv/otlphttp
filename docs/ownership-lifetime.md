# Ownership, Lifetime & Concurrency — `radoxv/otlphttp`

## Ownership Model (`-gc none` Safe)

- **`Exporter` (single owner):** owns `&ExporterState` and all internal heap
  storage (`resource_wire`, `trace_q`, `log_q`, `trace_retry`, `log_retry`,
  `reply_buf`, cloned path/scope strings, and `sync.Mutex`). Call `close()`
  and `destroy()` idempotently.
- **`SpanSinkRef` / `LogSinkRef` (borrowed):** returned by `span_sink()` and
  `log_sink()`, borrowing `&ExporterState`. They expire when `close()` is
  called (returning `err_closed`) and **must never be dereferenced after
  `destroy()` begins**. Wait for all producer threads to exit before calling
  `destroy()`.
- **`RequestView` (borrowed):** valid strictly for the duration of
  `TransportRef.send_fn`. Callers wishing to retain request bytes must copy
  `req.body` inside `send_fn`.
- **`HttpReply` & `reply_buf` (borrowed):** `HttpReply` header strings
  (`content_type`, `content_encoding`, `retry_after`) are transport-owned
  borrowed views valid until the next `SendFn` call or `Exporter.destroy()`;
  `otlphttp` reads them synchronously and never frees them. `reply_buf` is
  fixed-capacity exporter-owned storage (`len == max_reply_raw_bytes`);
  `SendFn` must write at most `reply_buf.len` bytes in place without
  reallocation or slice replacement. Errors returned from `SendFn` / `SleepFn`
  are released with `base.errors.destroy_error(err)` and must follow
  `base.errors` ownership conventions (literal or `StructuredError`).
- **`PartialSuccess` (single owner):** returned by `decode_export_response()`.
  Call `destroy()` idempotently under `-gc none`.

## Pre-Construction Byte Reservation (Adv-M5)

Every record's logical queue payload budget (`entry_bytes = wire_len + eff_scope.len`)
is computed from the borrowed `SpanView` / `LogRecordView` **before** any heap
allocation occurs:

```text
constructing_bytes + queued_bytes + inflight_bytes + retry_bytes <= limits.max_queue_bytes
```

Queue ring-buffer metadata (bounded by `max_queue_bytes / min_record_wire_bytes`)
and the single drainer's workspace (`<= max_batch_bytes` request body,
`<= max_reply_raw_bytes` reply buffer, and `<= 2 * max_reply_bytes` gzip decode
buffer) are separately bounded by `Limits`.

State transitions are strictly conservative (bytes never drop transiently to 0
while ownership is in motion, and terminal batches free their heap storage
before releasing `inflight_bytes`):

1. `reserve_constructing`: `+constructing_bytes` under mutex before allocation.
2. On encoding error or concurrent `close()`: `-constructing_bytes` (rollback
   `defer`, zero leak, zero double-accounting; closed commit counts `dropped_local`).
3. `commit_record`: `-constructing_bytes, +queued_bytes` under mutex.
4. `pop_fresh_batch_locked`: `-queued_bytes, +inflight_bytes` (`+inflight_records`) under mutex.
5. Retry wait start: `-inflight_bytes, +retry_bytes` (`-inflight_records, +active_retry_records`) under mutex.
6. Next attempt start: `-retry_bytes, +inflight_bytes` (`-active_retry_records, +inflight_records`) under mutex.
7. Terminal outcome: `batch.destroy()` first, then `-inflight_bytes, -inflight_records` under mutex.

## Lock Hierarchy & Quiescence

- A single `sync.Mutex` (`st.mtx`) protects queue metadata, byte buckets,
  counters, `closed`, `destroy_pending`, `active_producers`, `active_closers`,
  and `drainer_active` / `drainer_tid`.
- **Never held during I/O or waits:** `st.mtx` is always released before
  encoding records, encoding outer batches, invoking `TransportRef.send_fn`,
  decompressing/decoding HTTP replies, or sleeping between retries.
- **Single active drainer:** `drainer_active` rejects concurrent `drain()`
  calls immediately with `err_drainer_busy`, giving the active drainer
  exclusive race-free access to `st.reply_buf` and `st.rng_state`.
- **No re-entrant transport telemetry:** if `send_fn` emits a span or log into
  the same exporter on `drainer_tid`, `enter_producer` rejects it immediately
  with `err_reentrant_export` and increments `dropped_local`.
- **Quiescence & deferred re-entrant teardown on `close()` / `destroy()`:**
  `Exporter` is a single-owner handle: callers must synchronize teardown so no
  new `close()`, `drain()`, `report()`, or sink-acquisition call enters
  concurrently with or after `destroy()`. `close()` sets `closed = true` and
  tracks `active_closers` under `st.mtx`, waiting until
  `active_producers == 0 && !drainer_active` (returning early without deadlock
  if invoked re-entrantly on `drainer_tid`). `destroy()` enforces confirmed
  quiescence before freeing storage (`active_producers == 0 && !drainer_active
  && active_closers == 0`): if called re-entrantly from inside `SendFn` or
  `SleepFn`, it sets `destroy_pending = true` and detaches the handle so
  `drain()`'s exit `defer` waits for all active producers and already-registered
  `close()` waiters to exit and frees `ExporterState` safely with zero
  use-after-free.
