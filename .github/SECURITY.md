# Security Policy

## Supported Versions

| Version | Supported |
| --- | --- |
| `0.1.x` | Yes |

## Reporting a Vulnerability

Do not disclose vulnerabilities in public issues, discussions, or pull requests.
Use one of these private channels:

1. [GitHub Private Vulnerability Reporting](https://github.com/radoxv/otlphttp/security/advisories/new).
2. Email `rad-ox@users.noreply.github.com` with `[SECURITY] otlphttp` in the subject.

Include the affected version, OS and architecture, V version (`v version`),
a minimal reproduction, and the impact and conditions needed to trigger it.

## Security Model and Verification

- **Strict acyclic dependency DAG.** `otlphttp` depends only on `radoxv/base`,
  `radoxv/observe`, `radoxv/codec`, and `radoxv/tasks`, enforced by
  `python3 tools/check_imports.py`. It performs no hidden network I/O; all HTTP
  transport is caller-injected via `TransportRef`.
- **Fail-closed defaults and anti-bomb limits.** Pre-construction byte
  reservation enforces `constructing + queued + inflight + retry <= max_queue_bytes`,
  oversized records are rejected before buffering, and HTTP replies enforce both
  raw compressed byte caps (`max_reply_raw_bytes`) and decompressed output /
  expansion-ratio ceilings (`max_reply_bytes`) via `codec.compress`.
- **Manual-memory and concurrency safety.** `make lsan` and `make tsan` compile
  and run every test suite and example under `-gc none` with ASan/LSan/UBSan
  (`0` leaks) and ThreadSanitizer (`0` data races).
- **Offline verification.** The Makefile exports
  `V_C_ERROR_BUG_REPORT_DISABLED=1` so V compiler checks do not send compile
  snippets externally. `make bridge-provenance` checks the vendored MIT DRIFT V
  bridge against `tools/drift/bridges/drift_v/PROVENANCE.sha256`.
