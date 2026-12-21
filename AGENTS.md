# AGENTS.md — radoxv/base

Zero-dependency V 0.5.3 foundation library (`base.v` + 9 acyclic submodules:
`types`, `errors`, `validate`, `resources`, `context`, `clock`, `config`, `realtime`, `files`).
Supports default GC and `-gc none` (0 leaks under ASan/LSan/UBSan; 0 races under TSan).

## Progressive reading (do NOT bulk-read `docs/` or all contracts)
- **Orient first:** inspect only the target module and run `drift recall query` (if DRIFT is active).
- **Public API change:** read `docs/api-design.md` and `docs/modules/<mod>.md`.
- **Memory (`-gc none`) or concurrency:** read `docs/ownership-lifetime.md`.
- **Behaviour change on covered code:** read only `.drift/contracts/base-<mod>.toml` and follow the DRIFT skill.
- **V compiler or `vlib` bugs:** follow the [upstream V guide](https://github.com/radoxv/.github/blob/main/docs/upstream-v.md).

## Hard invariants
- **Acyclic & zero-dep:** never add external dependencies or production `drift_v` imports (`make check-imports`).
- **Fail-closed:** zero values (`Struct{}`, `.unset`) and missing bounds/policies must fail explicitly.
- **Manual-memory safety (`-gc none`):** owned heap types expose idempotent `destroy()`; release `IError` via `errors.destroy_error(err)`; avoid allocating closures; set `V_C_ERROR_BUG_REPORT_DISABLED=1`.
- **Honest evidence & human ownership:** never weaken checks/oracles, fabricate receipts, or run `drift approve` / edit trust roots or workflows without explicit owner approval.
- **PR hygiene:** update `CHANGELOG.md` under `## [Unreleased]` for code/build/contract PRs (or apply `skip-changelog`). On green code PRs, consider a [Countergreen](https://github.com/rad-ox/countergreen) test-adequacy check before merge and an [Assertide](https://github.com/rad-ox/assertide) evidence-bound check on completion/release handoffs.

## Verification commands
- Targeted: `make check-imports`, `make check-docs`, `make fmt`, `make vet`, `make test`, `make lsan`, `make tsan`, `make lint`
- Full gate: `make check` (includes `drift-check`, `drift-gate` with mutants, and `bridge-provenance`)
