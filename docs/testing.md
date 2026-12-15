# Testing & Verification — `radoxv/otlphttp`

## Verification Matrix

| Target | What It Verifies |
| :--- | :--- |
| `make check-imports` | Strictly acyclic DAG and production import allow-list (`tools/check_imports.py`) |
| `make check-docs` | Version parity, Markdown links/anchors, DRIFT count parity, and `README.md` Quick Start compile check under `-W -gc none -check` |
| `make ext-probe` | External `VMODULES` consumer build & execution under both default GC and `-gc none` ASan/LSan/UBSan |
| `make fmt` / `make vet` | Canonical `v fmt` formatting and zero `v vet` diagnostics |
| `make test` | Native unit suite (`otlphttp_test.v`), law/outage suite (`otlphttp_laws_test.v`), and `examples/basic` under default GC |
| `make lsan` | Every `*_test.v` and `examples/*/main.v` compiled and executed under `-gc none` with GCC ASan, LSan (`exitcode=23`), and UBSan (`0` leaks) |
| `make tsan` | `otlphttp_test.v` and `otlphttp_laws_test.v` compiled and executed under `-gc none` with GCC ThreadSanitizer (`0` data races, `setarch -R`) |
| `make lint` | Static `-gc none` policy enforcement via `vlint` (`vlint.toml`, 72 rules, `--fail-on-warn`) |
| `python3 tools/otlp_proto_oracle.py` | Independent `google.protobuf` OTLP 1.x wire-format parity & `partial_success` roundtrip verification |
| `v -os windows -check` | Cross-OS Windows compilation check (CI also runs full `windows-latest` native tests) |
| `make drift-check` / `make drift-gate` | DRIFT schema check, bridge observations, and assertion-mutant kill check |
| `make bridge-provenance` | SHA-256 verification of vendored `tools/drift/bridges/drift_v/` |

## Determinism & Hygiene Rules

- Always run with `V_C_ERROR_BUG_REPORT_DISABLED=1` (exported by `Makefile`).
- Virtual-clock tests (`base.clock.ManualClock` + `base.context.background_with_clock`)
  avoid wall-clock flakiness and allow simulating 60-second outages in
  milliseconds.
- Temporary files in file-backed tests/probes must use `os.temp_dir()` +
  `os.path_separator` (never `os.join_path` under `-gc none` LSan).
