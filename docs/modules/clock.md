# Module `base.clock` (P1 — Layer 2)

- **Import:** `import base.clock`
- **Directory:** `clock/` (`module clock`)
- **Runtime imports:** `base.errors`, `base.context`, `sync`, `time` (vlib).
- **Canonical owner of:** `TimeSource`, `OffsetKind`, `Instant`, `Timestamp`, `SystemClock`, `MonotonicClock`, `ManualClock`, RFC3339 `parse`/`format`, context-aware `sleep`/`wait_until`.

Strictly separates civil wall time (`Timestamp`) from domain-tagged monotonic ticks (`Instant`) and deterministic virtual time (`ManualClock`), with explicit timezone/source tagging and 0-leak RFC3339 offset and fractional-precision preservation.

## Error Codes (`6000..6099`)

Context termination during `sleep`/`wait_until` propagates `context.err_canceled` (`5001`), `context.err_deadline_exceeded` (`5002`), and `context.err_uninitialized` (`5006`) directly without re-coding.

| Constant | Code | Meaning |
|---|---|---|
| `err_invalid_timestamp` | `6001` | Malformed RFC3339 syntax, invalid calendar date/time, leap second `60`, year outside `0000..9999`, or zero-value `Timestamp{}` |
| `err_invalid_offset` | `6002` | Offset outside `-23:59..+23:59` or invalid offset/`OffsetKind` combination |
| `err_negative_advance` | `6003` | Negative `delta` (including `min_i64`) passed to `ManualClock.advance(delta)` |
| `err_overflow` | `6004` | Arithmetic overflow advancing monotonic/wall timestamp or computing `sleep` monotonic target |
| `err_invalid_duration` | `6007` | Negative duration or non-positive `poll_step` |
| `err_invalid_source` | `6008` | `.unset` or mismatched `TimeSource`, or uninitialized `SystemClock`/`ManualClock` |
| `err_clock_domain_mismatch` | `6009` | `Instant` passed to a clock from a different monotonic `domain_id` |

## Public Types & Operations

### Value Time Types (private fields, 0 heap allocation)
- `TimeSource { unset, system_utc, system_local, manual }` — fail-closed on `.unset`.
- `OffsetKind { utc_z, fixed_offset, unknown_local }` — distinguishes `'Z'`, `'+HH:MM'`/`'-HH:MM'` (including `'+00:00'`), and `'-00:00'` (RFC3339 unknown local offset).
- `Instant` — private `ticks_ns`, `dom_id` (`0` = system monotonic, unique `>0` per `ManualClock`), `valid`; accessors `nanos()`, `domain_id()`, `is_valid()`.
- `Timestamp` — private `sec`, `nsec`, `off_m`, `off_k`, `fdig` (`0..9`), `src`; zero value fails closed (`is_valid() == false`).
  - `new_timestamp(unix_sec, nanosecond, offset_minutes, offset_kind, frac_digits, source)!`
  - `parse(text string) !Timestamp` — strict byte-level RFC3339 parser (`YYYY-MM-DD(T|t)HH:MM:SS[.f{1..9}](Z|z|+HH:MM|-HH:MM)`), years `0000..9999`, Gregorian leap years, rejects leap second `60`; preserves exact `offset_minutes`, `offset_kind` (including `-00:00`), and `frac_digits`.
  - `format_rfc3339() !string`, `format_rfc3339_utc() !string` — canonical uppercase `T`/`Z`, preserving `offset_kind`, `offset_minutes`, and `frac_digits`; fails closed on invalid `Timestamp`.
  - `to_utc() !Timestamp`, `to_v_time() !time.Time`, `from_v_time(t, source) !Timestamp`, `equals_instant(other) bool`.

### Clocks & Context-Aware Waiting
- `SystemClock`: `new_system_clock(.system_utc | .system_local)!`, `now() !Timestamp` (reads real local offset via `time.offset() / 60` for `.system_local`), `now_utc() Timestamp`.
- `MonotonicClock`: `new_monotonic_clock()`, `monotonic_source() context.MonotonicClockRef`, `now() Instant`, `elapsed(start Instant) !time.Duration` (rejects cross-domain `Instant`).
- `ManualClock`: `new_manual_clock(initial_wall, initial_mono_ns)!`, `domain_id()`, `monotonic_source() !context.MonotonicClockRef`, `now() !Timestamp`, `monotonic_now() !Instant`, `monotonic_now_ns() u64`, `elapsed(start) !time.Duration`, `advance(delta)!` (atomic preflight of both monotonic & wall), `set_wall(wall)!`, `destroy()`.
- `sleep(ctx &context.Context, dur, poll_step)!`, `wait_until(ctx &context.Context, src context.MonotonicClockRef, target Instant, poll_step)!`.
