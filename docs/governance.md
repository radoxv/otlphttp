# Governance — `radoxv/otlphttp`

## Repository Policy

- **License:** MIT (`LICENSE`).
- **Toolchain pins:**
  - V compiler baseline: `.v-version` (`0.5.3`) and `tools/v-commit`.
  - Static analyzer policy: `vlint.toml` (schema v2, 72 published rules).
  - DRIFT CLI CI pin: `tools/drift/cli-version` (`0.15.0`) and `tools/drift/revision`.
  - Vendored DRIFT V bridge provenance: `tools/drift/bridges/drift_v/PROVENANCE.sha256`.
  - Reusable CI and release workflows: `.github/workflows/ci.yml` and `.github/workflows/release.yml`.
- **Owner authority:** Only repository owners may approve DRIFT contracts
  (`drift approve`), activate repository rulesets (`tools/harden-github-repo.sh`),
  merge release PRs, or publish release tags.
- **Security disclosures:** Follow `.github/SECURITY.md` (GitHub Private
  Vulnerability Reporting).
- **Changelog discipline:** Every code, build, or contract PR updates
  `CHANGELOG.md` (enforced by CI via `tools/check_docs.py --check-changelog`).
