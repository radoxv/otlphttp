# Mathematical Laws & Invariants — `radoxv/otlphttp`

1. **Pre-construction memory ceiling (Adv-M5):**
   At every reachable state across arbitrary concurrent MPSC producers and an
   active drainer:
   ```text
   constructing_bytes + queued_bytes + inflight_bytes + retry_bytes <= limits.max_queue_bytes
   peak_reserved_bytes <= limits.max_queue_bytes
   ```
   Verified in `otlphttp_laws_test.v` under both 1 MiB (60s virtual outage,
   18,000 records across 4 concurrent producers) and 2 KiB tight-cap stress
   with GCC ThreadSanitizer (`make tsan`) and ASan/LSan/UBSan (`make lsan`).

2. **Exact record conservation:**
   For every valid record submitted to `span_sink()` / `log_sink()` before
   `close()`:
   ```text
   submitted == sent + rejected + dropped_local + unknown_outcome + pending_records
   ```
   After full drain with a healthy collector, `pending_records == 0`,
   `pending_bytes == 0`, and `reserved_bytes == 0`.

3. **Batch size admissibility & hard wire cap:**
   Every record accepted into `trace_q` / `log_q` satisfies
   `min_batch_wire_len <= limits.max_batch_bytes`, ensuring no record can
   deadlock the head of the queue. Every outgoing HTTP `RequestView.body`
   satisfies `u64(req.body.len) <= limits.max_batch_bytes`.

4. **Zero retry on `200 OK` `partial_success` and permanent errors:**
   `200 OK` (whether `rejected == 0`, `0 < rejected <= batch`, or corrupt
   reply) and permanent `4xx != 429` / `500` / `501` perform strictly `1`
   transport attempt.

5. **Deadline-bounded `Retry-After` & deterministic seeded backoff:**
   For retryable failures (`429`, `502`, `503`, `504`, transport error), if
   `delay_ns > ctx.remaining()`, the drainer performs **zero** premature
   retries and defers immediately. Given identical `jitter_seed`,
   `retry_base_ms`, and `retry_max_ms`, two exporters produce identical
   backoff delay sequences bounded in `[capped / 2, capped]`.

6. **Canonical OTLP Protobuf wire parity:**
   `calc_span_wire_size` / `calc_log_wire_size` / `calc_batch_request_size`
   equal the exact written byte count of `encode_span_into` /
   `encode_log_into` / `encode_batch_request`, and serialized `/v1/traces` and
   `/v1/logs` payloads match official `google.protobuf` canonical serialization
   byte-for-byte (`tools/otlp_proto_oracle.py`).

7. **Redaction & trace-log correlation preservation:**
   When wired behind `observe.Redactor`, secret sentinels never appear in
   captured `/v1/traces` or `/v1/logs` request bytes, while correlated spans
   and logs carry identical 16-byte `trace_id` and 8-byte `span_id` fields.
