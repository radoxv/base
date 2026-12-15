# Module `base.config` (P2 — Layer 3)

- **Import:** `import base.config`
- **Directory:** `config/` (`module config`)
- **Runtime imports:** `base.errors`, `base.validate`, `base.context`, `os`, `sync`, `time` (vlib).
- **Canonical owner of:** `SourceKind`, `Entry`, `EntryView`, `RawEntries`, `Source`, `SourceSpec`, `MemorySource`, `EnvMapping`, `EnvPair`, `EnvSource`, `FileSource`, `ArgsSource`, `ValueType`, `FieldSpec`, `Schema`, `LoadOptions`, `Snapshot`, `DiffKind`, `DiffOptions`, `DiffEntryView`, `SnapshotDiff`, `diff_snapshots`, `Watcher`.

Provides typed, validated configuration with explicit source precedence, origin tracking, fail-closed schema validation (zero hidden defaults), policy-driven secret redaction, immutable `Snapshot`, and atomic `Watcher` reload preserving the last valid configuration on error.

## Error Codes (`7000..7099`)

Context termination during `Watcher.reload`/`wait_change` propagates `context.err_canceled` (`5001`), `context.err_deadline_exceeded` (`5002`), and `context.err_uninitialized` (`5006`) directly.

| Constant | Code | Meaning |
|---|---|---|
| `err_missing_source` | `7001` | Empty source list or missing file |
| `err_parse_failed` | `7002` | Syntax error in config file or CLI arguments |
| `err_unknown_key` | `7003` | Key not declared in `Schema` when `allow_unknown == false` |
| `err_missing_key` | `7004` | Required key missing from all sources, or strict `get_*` lookup of absent key |
| `err_type_mismatch` | `7005` | Value cannot be parsed as declared `ValueType`, or typed getter mismatch |
| `err_ambiguous_key` | `7006` | Duplicate key within the same source |
| `err_validation_failed` | `7007` | Schema/bound validation failed (details via `validate_entries`) |
| `err_closed` | `7008` | Operation attempted on a closed or uninitialized `Watcher` |
| `err_invalid_schema` | `7009` | Invalid `Schema` (duplicate/empty key, `.unset` `ValueType`, `min > max`, non-positive `max_violations`) or `LoadOptions` |
| `err_limit_exceeded` | `7011` | File size `> max_bytes`, entry count `> max_entries`, or diff count `> max_changes` |
| `err_io_failed` | `7012` | File read I/O failure |
| `err_invalid_input` | `7013` | Empty redaction replacement, non-positive `poll_interval` or `max_changes`, or uninitialized/`.unset` `Snapshot` in `diff_snapshots` |

## Public Types & Operations

### Explicit Sources & Precedence
- `Source` interface (`name()`, `kind()`, `read_all() !RawEntries`) for custom one-shot sources (`load_from_sources`).
- `SourceSpec = MemorySource | FileSource | EnvSource | ArgsSource` sum type enabling deep ownership and zero-interface-box cloning inside `load_snapshot` and `open_watcher`.
- `MemorySource { source_name string, pairs []EntryView }`.
- `FileSource { path string, max_bytes int, max_entries int }` — strict bounded zero-leak parser (`[section]`, `key = "str" | int | bool`, `# comments`).
- `EnvSource { source_name string, mappings []EnvMapping, override_vals []EnvPair, use_os_env bool }` — exact environment-variable-to-key mappings.
- `ArgsSource { source_name string, args []string }` — strict `--key=value` parser.
- `RawEntries` owns private `[]Entry` exposing `len()`, `at(i) ?EntryView`, `destroy()`.

### Schema & Strict Validation (Fail-Closed)
- `ValueType { unset, str_val, int_val, bool_val }` — zero value `.unset` fails `Schema.validate()` closed!
- `FieldSpec { key, value_type, required, sensitive, has_min, min_val, has_max, max_val, non_empty }` — no fallback defaults. Explicit constructors: `string_field(key, required, non_empty)`, `secret_string_field(key, required)`, `int_field(key, required)`, `int_range_field(key, min_val, max_val, required)`, `bool_field(key, required)`.
- `Schema { fields []FieldSpec, allow_unknown bool, max_violations int }` — `allow_unknown` defaults to `false`; `max_violations > 0`. If enabled, undeclared keys are stored as sensitive strings: `format_redacted()` hides their values, while `get_string()` and `find_string()` still return them.
- `validate_entries(entries []EntryView, schema Schema) !validate.Report`.

### Immutable `Snapshot`
- Ordinary optional lookups: `find_string(key) ?string`, `find_int(key) ?i64`, `find_bool(key) ?bool`.
- Strict typed lookups (distinguishing missing vs type mismatch): `get_string(key) !string`, `get_int(key) !i64`, `get_bool(key) !bool`.
- Metadata & formatting: `has(key)`, `origin_of(key) ?string`, `source_kind_of(key) ?SourceKind`, `version() u64`, `len() int`, `equals_values(other) bool`, `clone() Snapshot`, `format_redacted(replacement string) !string` (explicit non-empty replacement required!), `destroy()`.

### Linear `SnapshotDiff` (`diff_snapshots`)
- `DiffKind { unset, added, removed, changed }` — zero value is `.unset`.
- `DiffOptions { redaction_replacement string, max_changes int }` — `validate() !` fails closed on empty `redaction_replacement` or `max_changes <= 0`.
- `diff_snapshots(a &Snapshot, b &Snapshot, opts DiffOptions) !SnapshotDiff` — single-pass `O(|a| + |b|)` sorted merge producing deterministic ascending key order. Fails closed with `err_invalid_input` on `nil`/uninitialized (`version() == 0`) snapshots, `.unset` value types, or invalid `DiffOptions`, and with `err_limit_exceeded` when differences exceed `opts.max_changes` (error-atomic, 0 leaks).
- **Mandatory redaction:** keys marked `sensitive` in either `a` or `b` (including undeclared `allow_unknown` keys) never store raw secret values inside `SnapshotDiff`; present sides carry `opts.redaction_replacement` and `sensitive == true`.
- **Parity:** `diff.is_empty() == a.equals_values(*b)` for all valid loaded snapshots; `Watcher.reload` remains on `equals_values` with zero regression.
- `SnapshotDiff` owns a contiguous NUL-terminated string arena (0 heap allocations when empty; exact-sized on `clone()`) and exposes `len()`, `is_empty()`, `added_count()`, `removed_count()`, `changed_count()`, `at(index) ?DiffEntryView`, `find(key) ?DiffEntryView` (`O(log |diff|)`), `clone() SnapshotDiff`, `format_redacted() !string`, and idempotent `destroy()`.

### `Watcher` (Atomic Reload, Single Heap State)
- `open_watcher(sources []SourceSpec, schema Schema, opts LoadOptions) !Watcher` — performs initial strict I/O load and deep-copies `sources` and `schema` into a single `&WatcherState` (no copy-fork, no dangling borrows).
- `snapshot() !Snapshot` (immutable `(w &Watcher)` receiver) — returns independent cloned `Snapshot`.
- `reload(ctx &context.Context) !Snapshot` — performs source I/O outside state lock; commits `version++` **only when values change**; on any failure preserves previous valid `Snapshot` and `version` untouched.
- `wait_change(ctx &context.Context, poll_interval time.Duration) !Snapshot` — polls `reload` every `poll_interval > 0` until values change, context ends (`5001`/`5002`/`5006`), watcher closes (`7008`), or reload fails (preserving last valid snapshot!).
- `close()`, `destroy()`.
