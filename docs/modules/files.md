# Module `base.files`

`import base.files`

Zero-dependency, fail-closed, `-gc none`-safe regular file I/O, pinned
read-only handles, exclusive immutable creation, atomic same-directory
replacement, and non-blocking exclusive advisory file locking.

- **Runtime imports:** `base.errors` (internal), `sync.stdatomic` (vlib, POSIX temp-file sequence counter)
- **Error Code Range:** `9000..9999`

## Error Codes

| Constant | Code | Category | Trigger |
| --- | --- | --- | --- |
| `err_invalid_path` | `9001` | `invalid_input` | Empty path, interior NUL byte, trailing separator, or `.`/`..` target |
| `err_invalid_limits` | `9002` | `invalid_input` | `ReadLimits.max_bytes == 0` or exceeding managed array ceiling |
| `err_invalid_options` | `9003` | `invalid_input` | `WriteOptions.mode` outside `0o001..0o777` or negative length |
| `err_uninitialized` | `9004` | `invalid_input` | Operation on zero-value or closed `RegularFile` / `FileLock` |
| `err_not_found` | `9005` | `not_found` | Missing file or parent directory |
| `err_not_regular_file` | `9006` | `invalid_input` | Directory, FIFO, socket, or device node |
| `err_symlink_rejected` | `9007` | `invalid_input` | Symlink target rejected by `O_NOFOLLOW` |
| `err_writable_mode` | `9008` | `invalid_input` | Writable permission bits (`0o222`) rejected when `forbid_writable_mode` is set |
| `err_multiple_links` | `9009` | `invalid_input` | `st_nlink != 1` rejected when `require_single_link` is set |
| `err_limit_exceeded` | `9010` | `limit_exceeded` | File or write payload exceeds `max_bytes`, or `dst` smaller than pinned size |
| `err_already_exists` | `9011` | `conflict` | Target already exists in `write_new_immutable` (or temp-file collision exhaustion) |
| `err_file_changed` | `9012` | `conflict` | File truncated, grew, or changed `(dev, ino, size)` during read |
| `err_lock_busy` | `9013` | `conflict` | Advisory lock already held under `LOCK_EX | LOCK_NB` |
| `err_io_failed` | `9014` | `unavailable` | Syscall failure (`open`, `fstat`, `read`, `write`, `fsync`, `rename`, `flock`) |
| `err_unsupported_os` | `9015` | `unsupported` | Platform stub invoked on Windows |

## Types & Functions

- `ReadLimits{ max_bytes u64, require_single_link bool, forbid_writable_mode bool }` (`validate() !`)
- `WriteOptions{ mode u32 = 0o400, sync_parent bool = true, max_bytes u64 }` (`validate(data_len int) !`; `max_bytes == 0` applies only the managed array ceiling `max_int - 32`, while `> 0` enforces an explicit upper bound on `data.len`)
- `RegularFile` (`is_valid()`, `dev()`, `ino()`, `size()`, `read_exact_into(mut dst []u8) !int`, idempotent `close()` / `destroy()`; pins `dev`, `ino`, `size`, and second-resolution POSIX `mtime`/`ctime` — sub-second same-size rewrites are not detected via coarse second timestamps)
- `FileLock` (`is_valid()`, idempotent `release()` / `close()` / `destroy()`)
- `open_regular_readonly(path string, limits ReadLimits) !RegularFile` — opens with `O_RDONLY|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK`, validates `fstat`/`S_ISREG` and optional `require_single_link`/`forbid_writable_mode`, pins `(dev, ino, size, mtime_sec, ctime_sec)`.
- `read_regular(path string, limits ReadLimits) ![]u8` — returns owned `[]u8` (caller frees under `-gc none`).
- `read_regular_into(path string, limits ReadLimits, mut dst []u8) !int` — error-atomic copy into `dst`.
- `write_new_immutable(path string, data []u8, opts WriteOptions) !` — crash-atomic creation via unique same-directory temp file (`O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC|O_NOFOLLOW`), `EINTR` loops + 1 GiB I/O chunking, `fchmod(opts.mode)`, `fsync`, `close`, non-overwriting `link(tmp, path)` (`EEXIST` -> `err_already_exists`), `unlink(tmp)`, and optional parent directory `fsync`.
- `write_atomic_replace(path string, data []u8, opts WriteOptions) !` — unique same-directory temp file (`O_EXCL|O_NOFOLLOW`), write (1 GiB chunking) + `fchmod(opts.mode)` + `fsync` + `close`, atomic `rename`, optional parent directory `fsync`.
- `acquire_exclusive_lock(path string) !FileLock` — `O_RDWR|O_CREAT|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK` (`0o600`), `fstat`/`S_ISREG` (rejects FIFOs/devices), `flock(LOCK_EX|LOCK_NB)` on POSIX.

## Portability & Lifetime

- POSIX (`files_nix.c.v`): full implementation with `EINTR` retry loops, 1 GiB `read`/`write` chunking (macOS `INT_MAX` portability), `CLOCK_REALTIME`-mixed PID+seq temp filenames, and explicit NUL-terminated path copies (`dup_c_path`, freed before returning).
- Windows (`files_windows.c.v`): compiles cleanly with identical signatures and fails closed with `err_unsupported_os`.
- All handles (`RegularFile`, `FileLock`) expose idempotent `close()` / `destroy()` safe under `-gc none`.
