# Module `base.errors` (P0 — Layer 0)

- **Import:** `import base.errors`
- **Directory:** `errors/` (`module errors`)
- **Runtime imports:** vlib only. Zero internal imports.
- **Canonical owner of:** `Code`, `Field`, `FieldView`, `RedactionPolicy`, `StructuredError`, `wrap` / causal inspection, `ErrorGroup`.

Interoperates directly with V's native `!T` and `IError` without introducing a competing exception hierarchy.

## Error Codes (`2000..2099`)

Covers all 10 mandatory semantic categories from Design Standard 0.2 Section 04 plus `internal` and `unknown`:

| `Code` enum | Numeric code | Semantic meaning |
|---|---|---|
| `Code.unknown` | `0` | Unclassified / zero value |
| `Code.invalid_input` | `2001` | Caller-supplied input violates preconditions |
| `Code.not_found` | `2002` | Required entity missing (when an error, not ordinary `?T` absence) |
| `Code.closed` | `2003` | Operation attempted on a closed resource/handle |
| `Code.canceled` | `2004` | Cooperative cancellation requested |
| `Code.timeout` | `2005` | Monotonic deadline or timeout exceeded |
| `Code.conflict` | `2006` | Duplicate key, version mismatch, or conflicting state |
| `Code.unavailable` | `2007` | External dependency or capacity temporarily unavailable |
| `Code.limit_exceeded` | `2008` | Explicit capacity, quota, or work bound reached |
| `Code.unsupported` | `2009` | Requested operation or variant is not supported |
| `Code.corrupt` | `2010` | Integrity or format corruption detected |
| `Code.internal` | `2011` | Unexpected internal invariant violation |

Control flow must inspect `err.code()` or `errors.has_code(err, code)` — **never** substring-match `err.msg()`.

## Public Types & Operations

| Type / Operation | Preconditions & Invariants | Ownership & `-gc none` Lifecycle |
|---|---|---|
| `Field` / `FieldView` · `field(key, value)`, `secret_field(key, policy)!`, `field_with_policy(key, value, policy)!`, `destroy_fields(mut fields)` | Private fields prevent forged redaction state. `secret_field(key, policy)!` uses `policy.replacement` without accepting or storing secret bytes (zero hidden `"[REDACTED]"` default!). `RedactionPolicy` requires at least one non-empty pattern and non-empty `replacement` (fail-closed). | `Field` owns cloned `key`/`value` (`destroy()` on single owner; `destroy_fields(mut fields)` destroys a slice after `with_fields`). `FieldView` is a non-owning read view (no `destroy()`). |
| `StructuredError` (implements `IError`) · `new(code, msg)`, `new_categorized(code, category, msg)`, `new_literal(code, category, literal_msg)`, `invalid(field_name, safe_msg)`, `with_fields(code, category, msg, fields)`, `format_safe(err)` | `code()` returns stable local code; `category()` / `category_of(err)` returns cross-module semantic `Code`; `field_count()` / `field_at(i) ?FieldView` expose non-owning field views; `StructuredError.format_safe()` and free helper `errors.format_safe(err)` render code + message + fields into an owned string without exposing redacted secrets (no caller smartcast required). | **CRITICAL `-gc none`:** Always release with `errors.destroy_error(err)` (deep-frees owned message, fields, recursive cause chain, and box; never pass `error_sentinel`). `new_literal` accepts only compile-time string literals. |
| `wrap(cause, msg)`, `wrap_with_code(cause, code, category, msg)` | Preserves original cause (`cause_of(err)`, `root_cause(err)`, `has_code(err, code)`, `has_category(err, category)`). Bounded walk depth (`max_cause_depth = 64`). | **Ownership transfer:** adopts `StructuredError` or static-literal `MessageError`. Calling `errors.destroy_error(outer)` frees the full chain once. |
| `ErrorGroup` · `new_group(max_errors int) !ErrorGroup` | Rejects `max_errors <= 0` with `Code.invalid_input`. `add(err IError) !` preserves insertion order; rejects uninitialized group or `none` (`Code.invalid_input`) and full group (`Code.limit_exceeded`, state unchanged). | On successful `add`, group owns `err`. On failed `add`, **caller retains ownership** of `err`. `code_at(i)` / `msg_at(i)` expose non-owning views. `destroy()` calls `destroy_error` on each stored error. |

Use `destroy_owned_message_error(err)` only when the error producer transfers
both the builtin `MessageError` box and its heap message. Do not infer this
from the type or from the fact that the error comes from `os`; some `os` paths
borrow the message. Use `destroy_error(err)` for a boxed error with a borrowed
or literal message.

## Concurrency
`StructuredError` is immutable once constructed (safe to read concurrently; single owner for `destroy_error`). `ErrorGroup` is single-owner and not thread-safe.
