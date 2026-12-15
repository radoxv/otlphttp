# Verification Evidence — `radoxv/otlphttp`

Evidence recorded for `v0.1.0` on pinned `V 0.5.3` (`tools/v-commit` =
`c53fad065b549fcb50406f59aeea1b1c320541af`):

## Automated Gates

- **Import DAG & allow-list (`make check-imports`):** 0 violations; production
  imports limited to `base`, `observe`, `codec`, `tasks`, and audited vlib
  (`math`, `sync`, `sync.stdatomic`, `time`).
- **Documentation & Quick Start (`make check-docs`):** version parity, internal
  links/anchors, DRIFT count (`1 contract / 12 cases`), and Quick Start
  `-W -gc none -check` passed.
- **Static analysis (`make lint`, `make fmt`, `make vet`):** 0 errors, 0
  warnings, 0 suppressions across all 72 rules in `vlint.toml`.
- **Native unit & law tests (`make test`):** `otlphttp_test.v`,
  `otlphttp_laws_test.v`, and `examples/basic/main.v` passed.
- **Manual-memory safety (`make lsan`):** `otlphttp_test.v`,
  `otlphttp_laws_test.v`, and `examples/basic/main.v` passed under `-gc none`
  with GCC ASan/LSan/UBSan (0 leaks, 0 UB).
- **Concurrency safety (`make tsan`):** `otlphttp_test.v` and
  `otlphttp_laws_test.v` (including 60s virtual-clock 1 MiB MPSC outage with
  4 concurrent producers, tight 2 KiB cap, and `close()` quiescence) passed
  under `-gc none` with GCC ThreadSanitizer (0 data races).
- **External consumer probe (`make ext-probe`):** passed under both default GC
  and `-gc none` ASan/LSan/UBSan.
- **Independent Protobuf wire oracle (`python3 tools/otlp_proto_oracle.py`):**
  `/v1/traces` (2 spans, all attribute types, events, status, flags, parent
  span, Resource, InstrumentationScope), `/v1/logs` (2 correlated logs), and
  `partial_success` roundtrip verified byte-for-byte identical against official
  `google.protobuf` OTLP 1.x descriptors.
- **DRIFT contract (`otlphttp-core.toml`):** 12/12 cases verified, 54/54
  assertion mutants killed (0 survived), awaiting owner `drift approve`.

## Microbenchmark (`-prod -gc none -cc gcc`)

Measured over 100,000 OTLP spans (4 attributes each, 17,124,890 wire bytes
across 262 batches of up to 64 KiB):

- **MPSC enqueue + OTLP Protobuf `Span` encode:** `~1,254 ns/span` (`~130.2 MiB/s`)
- **End-to-end enqueue + batch request assembly + drain:** `~1,381 ns/span` (`~118.3 MiB/s`)

*Observed on the development workstation under `-prod -gc none -cc gcc`; not a
cross-hardware guarantee.*
