# Changelog

User-visible changes, newest release first.

## [Unreleased]

- **`base.files`:** fix POSIX standalone builds that import `base.files` without `os`.
- Add a fail-closed Linux CI gate requiring 70% line coverage in each executable library source file.

## 0.4.1

- **Release tooling:** build the `base.errors` sanitizer fixture on demand when the DRIFT release gate starts from a clean checkout.

## 0.4.0

- **Memory and tooling:** pass scratch storage into config validation and reuse the verified file buffer for owned reads, preserving error-atomic `read_exact_into`. Adopt the 96-rule `gc-none-v053` profile with vlint 0.5.4, DRIFT 0.19.0 and shared workflows v1.0.11.
- **`base.config`:** add in-memory INI `TextSource` (reusing the exact `FileSource` grammar, section/escape/duplicate/NUL/max_bytes/max_entries checks without temporary files, supported in `SourceSpec` and `Watcher`) and full-range checked unsigned 64-bit fields (`ValueType.u64_val`, `u64_field`, `u64_range_field`, `Snapshot.get_u64`, `Snapshot.find_u64`, with `format_redacted`, `equals_values`, `clone`, `validate_entries`, and `diff_snapshots` parity).
- **`base.files`:** add zero-dependency, fail-closed, `-gc none`-safe regular file I/O and advisory locking submodule (`files/files.v`, `files/files_nix.c.v`, `files/files_windows.c.v`, error codes `9001..9015`):
  - `open_regular_readonly` / `RegularFile` (`dev`, `ino`, `size`, and second-resolution `mtime`/`ctime` pinned, `read_exact_into`, idempotent `close()`/`destroy()`)
  - `read_regular` / `read_regular_into` (`O_RDONLY|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK`, `fstat`/`S_ISREG`, optional `require_single_link` & `forbid_writable_mode`, `EINTR` loops, 1 GiB I/O chunking, max-byte ceiling)
  - `write_new_immutable` (crash-atomic via unique same-directory `O_EXCL|O_NOFOLLOW` temp file with PID+timestamp+seq naming, `fchmod`, `fsync`, `close`, non-overwriting `link`, `unlink` temp, parent dir `fsync`)
  - `write_atomic_replace` (same-directory `O_EXCL|O_NOFOLLOW` temp file with PID+timestamp+seq naming, write, `fchmod`, `fsync`, `close`, atomic `rename`, parent dir `fsync`)
  - `acquire_exclusive_lock` / `FileLock` (`O_RDWR|O_CREAT|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK`, `0o600`, `fstat`/`S_ISREG`, `flock(LOCK_EX|LOCK_NB)` on POSIX, idempotent `release()`/`close()`/`destroy()`)
  - Portable Windows stub failing closed with `err_unsupported_os`; add unit/policy/FIFO/crash-safe/lock/LSan tests (`files/files_test.v`), module docs (`docs/modules/files.md`), and register `files` in `README.md`, `AGENTS.md`, and `tools/mutation_probe.py`.
- **DRIFT:** Bind owned message error teardown to an actual leak-sanitized test binary in the DRIFT gate.
- **`base.errors`:** add `destroy_owned_message_error` to release a builtin error box and its exclusively owned message under `-gc none`.
- **Tooling (`vlint.toml`):** enable `vlint 0.3.6` rules `mem-spawn-stack-addr-leak = "error"` (`vlang/v#35004`) and `mem-uninit-voidptr-hazard = "warn"` (76/76 rules).

## 0.3.1
- Guard managed-array byte-size allocation bounds (`cap * sizeof(T) + 31 <= max_int`) across `base.errors` (`new_group`), `base.validate` (`new_report`, `check`, `check_all`, `ValidationLimits.validate`), `base.context` (`ContextOptions.validate`), `base.realtime` (`MeasureOptions.validate`, `summarize_samples`), and `base.types` (`NonEmptyArray`), preventing `u64` wrap-around heap overflows and negative-size allocation panics.
- Switch `base.config` `FileSource` reading to a bounded incremental buffer (with checked `max_bytes <= max_int - 32`) and switch `FileSource` / `load_snapshot` / `load_from_sources` / `Watcher` entry slices to bounded dynamic growth, eliminating eager upfront allocations and `[]Entry` capacity overflows on large `max_bytes` / `max_entries` ceilings.
- Fix `base.errors` `format_safe()` decimal formatting on `min_int` (`min_i64` signed-negation UB), align `has_code()`/`has_category()` traversal depth with `root_cause()` at `max_cause_depth`, and make `destroy_error_payload()` idempotent by clearing owned payload fields in place.
- Harden `base.clock.sleep()` to fail closed with `err_overflow` when `now_ns + dur` overflows `u64`, guard `base.context.on_cancel()` against `next_gen == max_u64`, and evaluate finite hard limits before `u64` counter overflow in `base.resources` (`Quota.try_acquire` and `Budget.acquire`/`try_acquire`).

## 0.3.0

- Precompile the immutable root-to-leaf ancestor chain on `base.resources.BudgetState`, replace the linear lease slot scan with an O(1) intrusive free-list, and use atomic reference counting on `BudgetState` teardown while preserving quota conservation, root-to-leaf lock ordering, and `-gc none` safety.
- Add linear single-pass `O(|A| + |B|)` sorted-merge configuration diff API to `base.config` (`DiffKind`, `DiffOptions`, `DiffEntryView`, `SnapshotDiff`, and `diff_snapshots`) with mandatory sensitive-key redaction, contiguous NUL-terminated string arena storage (0 allocations on identical snapshots), exact parity with `Snapshot.equals_values`, fail-closed validation on uninitialized/`.unset` inputs, and idempotent `-gc none` `destroy()`.

## 0.2.4

- Replace linear O(N²) lookup, merge, per-source duplicate detection, schema validation, and `validate_entries` scans in `base.config` with a local non-owning open-addressing `[]int` FNV-1a key index (expected O(1) lookup, zero extra string clones, freed deterministically under `-gc none`) and an iterative worst-case O(N log N) stable bottom-up merge sort for resolved snapshot keys.
- Enable `attach_drift_evidence: true` in `.github/workflows/release.yml` (on shared release workflow `v1.0.5`) and add `bridge-provenance` as an explicit prerequisite of `drift-gate` in `Makefile`.

## 0.2.3

- Categorize errors generated by `base.types` as `.invalid_input` without changing their numeric codes.
- Redact unknown `base.config` keys in `format_redacted()` when `allow_unknown` is enabled; typed reads still return the stored values.
- Add `base.resources.Lease.release()` as an alias for `close()`.
- Enable `vlint` 0.3.2 rules (`ffi-win-proto-conflict`, `mem-vlib-log-leak`) in `vlint.toml` and link `upstream-v.md` and Assertide in `AGENTS.md`.

## 0.2.2 — 2026-12-11

- Fixed a cancellation propagation deadlock in `base.context` (`transition_done`): perform two-phase BFS traversal that marks all descendant contexts `done` with the propagated cause before invoking any registered cancellation callbacks, so parent callbacks waiting on child cancellation cannot deadlock.
- Enabled the 5 new `vlint` `0.3.1` rules in `vlint.toml` (`66/66` enabled, 0 disabled).

## 0.2.1 — 2026-12-11

- Fixed a TSan data race in `base.context` (`release_context_state`): compare `par.children[i]` and `cur` by pointer identity (`voidptr(...)`) instead of struct-pointer `==`, preventing V 0.5.3 from dereferencing sibling `ContextState` values without their mutex during concurrent child teardown.
- Migrated to vlint policy v2 with inherited CI version selection; fixed overflow-prone parser bounds and hardened allocation and error-path cleanup.
- Consolidated DRIFT/CI tooling and secondary pins under `tools/` (`tools/v-commit`, `tools/drift/{cli-version,revision,run-drift.sh,run-pr-tests.sh,bridges,tests}`), removed unused `.v.mod.stop`, fixed the stale `toolchain.lock` comment in `Makefile`, and aligned `.gitattributes` LF rules with `.editorconfig`.

## 0.2.0 — 2026-12-09

- Renamed `rad-ox/types` to `radoxv/base`. The `base.v` root groups eight sibling submodules: `base.types`, `base.errors`, `base.validate`, `base.resources`, `base.context`, `base.clock`, `base.config`, and `base.realtime`. Update import paths and use `import base.context as bctx` when also importing vlib `context`.
- Refined API ergonomics with checked value access (`PositiveInt.checked_value`), `errors.format_safe`/`destroy_fields`, `validate.run_with_context`, bounded context constructors (`with_*_bounded`), explicit `config.*_field` helpers, and zero-closure `realtime.measure_with_data`/`measure_with_budget_and_data`.
- Added `examples/e2e`, which composes all eight submodules in one pipeline, and ADRs `docs/adr/0001`–`0006`.
- Split `config/config.v` internally into `config.v`, `sources.v`, `parser.v`, `snapshot.v`, and `watcher.v` (zero public API change), consolidated `scripts/` into `tools/`, overhauled `README.md`, rewrote `AGENTS.md` with LLM-first progressive disclosure, and centralized organization community defaults in `radoxv/.github`.
- Added `make tsan`, `make check-docs` (`tools/check_docs.py` for version/link/snippet/CHANGELOG parity), and migrated PR CI to the smart org-wide reusable workflow in `radoxv/.github` (skipping heavy native/sanitizer jobs on docs-only PRs, gated by `ci / ci-gate`).

## 0.1.0 — 2026-12-08

Initial open-source release under the MIT License, before the rename above. Domain value types were exposed by the root module; the remaining seven modules were submodules of that root.

- `types`: verified domain value types (`TypedId[T]`, `PositiveInt`, `NonEmptyString`, `NonEmptyArray[T]`, `Range[T]`, `Bounded[T]`, `Validated[T]`).
- `errors`: structured `IError` values, semantic `Code` categories, policy-driven field redaction, causal wrapping, and bounded `ErrorGroup`.
- `validate`: boundary `Violation`/`ViolationView`, fail-closed bounded `Report`, `Rule[T]`, metered `ValidationContext`, and `CrossFieldRule[T]`.
- `resources`: explicit `Limit`/`Limits`, `Cost`, atomic `Quota`, hierarchical `Budget` with rollback, and single-owner `Lease`.
- `context`: zero-allocation monotonic `Context`, idempotent `Cancel`, `MonotonicClockRef`, and reentrancy-safe `CancellationRegistration`.
- `clock`: civil `SystemClock`, domain-tagged `MonotonicClock`, non-regressing `ManualClock`, offset/precision-preserving RFC3339 `Timestamp`, and context-aware `sleep`/`wait_until`.
- `config`: explicit-precedence `SourceSpec`/`Source` (`memory`, `file`, `env`, `args`), fail-closed `Schema`, redacted immutable `Snapshot`, and atomic `Watcher` (`open_watcher`, `reload`, `wait_change`).
- `realtime`: fail-closed `ExecutionProfile`, domain-checked `Deadline`, bounded `TimingReport`, and `measure`/`measure_with_budget`.
- Verified under V 0.5.3 (GC default and `-gc none` with 0 leaks under ASan/LSan/UBSan), `vlint` policy checks, and 8 DRIFT behaviour contracts.
