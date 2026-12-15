# Behaviour Contracts (DRIFT) — `radoxv/otlphttp`

`radoxv/otlphttp` uses DRIFT Assurance (`.drift/config.toml`, profile
`.drift/profiles/otlphttp-api@1.toml`, contract
`.drift/contracts/otlphttp-core.toml`) to bind core behavioural invariants to
fresh executable observations and assertion-mutant discrimination.

## Contract Inventory

| Contract | Cases | Bound Bridge Test | Scope |
| :--- | :---: | :--- | :--- |
| `.drift/contracts/otlphttp-core.toml` | `12` | `tools/drift/tests/otlphttp_core_drift_test.v` | Config fail-closed, oversized rejection, full-queue drop-newest, `200 partial_success` 0 retries, `400` immediate stop, `429 Retry-After` delta & IMF-fixdate deadline discipline, gzip anti-bomb & unsupported encoding, trace-log correlation & redaction |

## Local Commands

```sh
make bridge-provenance   # verify SHA-256 of vendored tools/drift/bridges/drift_v
make drift-check         # validate .drift/ config, profile, and contract syntax/schema
make drift-gate          # run V bridge suite, kill assertion mutants, and evaluate drift gate
```

## Approval Boundary

Contract and config `[approval]` seals are applied exclusively by the
repository owner (`drift approve`) after reviewing `drift review .drift/contracts`.
Automation and worker agents must never run `drift approve` or hand-edit
`[approval]`, `.build/events/*.jsonl`, or `.meta.json` artifacts.
