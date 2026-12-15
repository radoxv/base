# Module `base.resources` (P0 — Layer 1)

- **Import:** `import base.resources`
- **Directory:** `resources/` (`module resources`)
- **Runtime imports:** `base.errors`, `sync`, `sync.stdatomic` (vlib).
- **Canonical owner of:** `BoundKind`, `Limit`, `Limits`, `CostKind`, `Cost`, `Quota`, `BudgetOptions`, `Budget`, `Lease`.

Provides application-level hierarchical resource budgets, opaque single-owner idempotent leases, explicit soft/hard limits, and atomic quotas. Hard OS-level enforcement (cgroups, `rlimit`) is external; physical energy measurement belongs in downstream `energy`.

## Error Codes (`4000..4099`)

| Constant | Code | Meaning |
|---|---|---|
| `err_invalid_limit` | `4001` | `.unset` limit, non-zero value with `.unlimited`, `soft > hard`, or `max_active_leases <= 0` |
| `err_invalid_amount` | `4002` | `amount == 0` or release exceeding `used` |
| `err_limit_exceeded` | `4003` | Reservation would exceed local or ancestor hard limit, or active lease slot capacity reached |
| `err_closed` | `4004` | Operation attempted on a closed `Budget` (or closed ancestor) |
| `err_overflow` | `4005` | `u64` addition overflow or child depth `>= max_hierarchy_depth (32)` (root is depth `0`, valid depths `0..31`) |
| `err_uninitialized` | `4006` | Operation attempted on zero-value uninitialized `Budget{}` or `Quota{}` |

## Public Types & Operations

### `Limit`, `Limits`, & `Cost`
- `BoundKind { unset, finite, unlimited }` — zero value is `.unset`, failing `validate()` closed.
- `Limit` (private fields, read via `kind()`, `value()`) constructed via `finite_limit(max u64)` or `unlimited_limit()`.
- `Limits { soft Limit, hard Limit }` — `validate() !` rejects `.unset`, rejects `hard == finite && soft == unlimited`, rejects `soft.value() > hard.value()`. Used directly by `BudgetOptions`.
- `CostKind { unavailable, estimated, measured }` and `Cost` (private fields, constructed via `measured_cost`, `estimated_cost`, `unavailable_cost`; `amount() ?u64` returns `none` when unavailable).

### `Quota` (atomic counter)
- Non-copyable by contract (pass by `&Quota` / `mut Quota`; copying forks counter state).
- `new_quota(limit Limit) !Quota`, `try_acquire(amount u64) !bool`, `release(amount u64) !`, `used() u64`, `remaining() ?u64`, `limit() Limit`.
- Zero heap allocation; thread-safe via `sync.stdatomic` CAS on targets supporting 64-bit atomics.

### `Budget` & `Lease` (hierarchical budgets + opaque single-owner handle)
- `BudgetOptions { limits Limits, max_active_leases int }` — fails closed on invalid `limits` or `max_active_leases <= 0`.
- `new_budget(opts)!`, `new_child_budget(mut parent, opts)!` (fails when `parent.depth + 1 >= max_hierarchy_depth`).
- `acquire(amount u64) !Lease` — locks the precompiled immutable root-to-leaf ancestor chain stored on `BudgetState`, verifies open state + hard limits + O(1) free-list lease slot availability across every level, reserves atomically, unlocks leaf-to-root (zero mutation on failure).
- `try_acquire(amount u64) !(Lease, bool)` — never waits for quota availability (acquires brief internal mutexes); returns `(Lease{}, false)` when hard limit or lease slots are full.
- `used()`, `remaining() ?u64`, `is_over_soft_limit() bool`, `active_leases()`, `is_closed()`, `close()`, `destroy()`.
- `Lease`:
  - Single-owner value token with **0 per-lease heap allocation**.
  - Repeated `l.close(); l.close()` on the same variable is strictly idempotent (`l` is zeroed on first close).
  - `l.release()` is an alias for `l.close()` with the same idempotence.
  - Closing an unclosed single-owner `Lease` after `budget.close()` or `budget.destroy()` is safe (lease holds a ref-count on `BudgetState` until `close()` runs).
  - Accidental alias copies closed while `BudgetState` is still alive return quota at most once; closing a stale alias **after** `BudgetState` has already been freed by both `budget.destroy()` and the original `lease.close()` is undefined.
  - `amount() u64`, `is_active() bool`, `close()`.

## Concurrency & Error Atomicity
- `Quota`: atomic thread-safe via `sync.stdatomic` CAS when shared by `&Quota` / `mut Quota` (do not shallow-copy).
- `Budget` & `Lease`: distinct live handles are thread-safe via root-to-leaf mutex ordering with atomic multi-level rollback. Calling `Budget.destroy()` or closing the same `Lease` variable concurrently requires external quiescence against simultaneous operations on that same handle variable.
