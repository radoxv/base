# Module `base.context` (P1 — Layer 1)

- **Import:** `import base.context` (use `import base.context as bctx` when co-importing vlib `context`)
- **Directory:** `context/` (`module context`)
- **Runtime imports:** `base.errors`, `sync`, `time` (vlib). Zero dependency on `base.clock` or `vlib/context`.
- **Canonical owner of:** `MonotonicNowFn`, `MonotonicClockRef`, `ContextOptions`, `Context`, `Cancel`, `CancellationRegistration`, `CancelCallback`.

Provides cooperative cancellation, monotonic deadlines, parent-to-child deadline clamping, non-negative `remaining()`, and reentrancy-safe callback registration — with **0 background threads**, **0 heap allocation on `background()`**, and **0 leaks under `-gc none`**. Explicitly **not** a service locator.

## Error Codes (`5000..5099`)

| Constant | Code | Meaning |
|---|---|---|
| `err_canceled` | `5001` | Context canceled explicitly or via parent cancellation |
| `err_deadline_exceeded` | `5002` | Monotonic deadline reached or elapsed |
| `err_invalid_timeout` | `5003` | Negative timeout or `u64` monotonic deadline overflow |
| `err_closed` | `5004` | Operation attempted on a destroyed handle |
| `err_limit_exceeded` | `5005` | Explicit `max_callbacks` or `max_children` capacity reached, or callback generation counter exhausted |
| `err_uninitialized` | `5006` | Operation attempted on zero-value `Context{}` (fail closed!) |
| `err_invalid_options` | `5007` | Non-positive or allocation-overflowing `max_callbacks` or `max_children` in `ContextOptions` |
| `err_invalid_input` | `5008` | Nil `MonotonicNowFn` or nil `CancelCallback` |

## Public Types & Operations

### Zero-Allocation Clock Boundary
- `MonotonicNowFn = fn (voidptr) u64`
- `MonotonicClockRef` (private fields, built via `new_monotonic_source(now_fn, user_data, domain_id)!` or `system_monotonic_source()`): avoids V 0.5.3 interface boxing (`memdup`) leaks. **Lifetime contract:** the backing clock behind `user_data` must outlive every derived `Context` and `Cancel`.

### `Context`, `Cancel`, `CancellationRegistration`
- `ContextOptions { max_callbacks int, max_children int }` — both must be `> 0` (fail closed with `err_invalid_options`; zero hidden defaults!).
- `background() Context` — inline OS monotonic root; **0 heap allocations**, requires no `destroy()`.
- `background_with_clock(src MonotonicClockRef) !Context` — borrowed monotonic root; 0 heap allocations.
- `with_cancel(mut parent Context, opts ContextOptions) !(Context, Cancel)` · `with_cancel_bounded(mut parent, max_callbacks, max_children)!`
- `with_deadline(mut parent Context, deadline_ns u64, opts ContextOptions) !(Context, Cancel)` · `with_deadline_bounded(mut parent, deadline_ns, max_callbacks, max_children)!` — invariant: child never extends parent's deadline.
- `with_timeout(mut parent Context, timeout time.Duration, opts ContextOptions) !(Context, Cancel)` · `with_timeout_bounded(mut parent, timeout, max_callbacks, max_children)!` — rejects `timeout < 0` or `u64` overflow (`err_invalid_timeout`).
- Immutable read methods on `(ctx &Context)`:
  - `is_initialized() bool`, `clock_source() MonotonicClockRef`, `deadline_ns() ?u64`
  - `remaining() ?time.Duration` — returns `none` when no deadline is set (even if canceled); when a deadline is set, returns remaining duration clamped to `[0, max_i64]` (`0` if expired or canceled).
  - `is_done() bool`, `cause_code() int` (`0`, `5001`, `5002`, or `5006` on zero value), `check() !`.
- `on_cancel(cb CancelCallback, user_data voidptr) !CancellationRegistration` — rejects nil `cb` (`err_invalid_input`); runs immediately outside locks if already done; inert on `background()`.
- `Cancel.cancel()` / `Cancel.close()` — idempotent cooperative cancellation invoking callbacks outside locks.
- `CancellationRegistration.close()` — idempotently unregisters `.registered`/`.queued` callbacks; if called reentrantly from inside its own `.executing` callback, unregisters and returns immediately without deadlocking.
- `Context.destroy()` — drops handle reference without breaking propagation for live `Cancel` or living child contexts; frees `ContextState` + mutex when `ref_count == 0`.

## Cooperative Deadline Semantics (Honest Contract)
No hidden background timer threads are spawned. Deadlines are evaluated cooperatively against `MonotonicSource` whenever `is_done()`, `cause_code()`, `check()`, `remaining()`, or child creation is called. Callbacks registered on a deadline-only context fire upon explicit `cancel()`, parent cancellation, or the first cooperative check after `now_ns >= deadline_ns`.
