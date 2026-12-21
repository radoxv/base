// Module files provides zero-dependency, fail-closed, -gc none-safe regular
// file I/O, pinned read-only handles, immutable exclusive creation, atomic
// same-directory replacement, and non-blocking exclusive advisory file locking.
module files

import base.errors

// Stable error codes for base.files (9000..9999).
pub const err_invalid_path = 9001 // .invalid_input
pub const err_invalid_limits = 9002 // .invalid_input
pub const err_invalid_options = 9003 // .invalid_input
pub const err_uninitialized = 9004 // .invalid_input
pub const err_not_found = 9005 // .not_found
pub const err_not_regular_file = 9006 // .invalid_input
pub const err_symlink_rejected = 9007 // .invalid_input
pub const err_writable_mode = 9008 // .invalid_input
pub const err_multiple_links = 9009 // .invalid_input
pub const err_limit_exceeded = 9010 // .limit_exceeded
pub const err_already_exists = 9011 // .conflict
pub const err_file_changed = 9012 // .conflict
pub const err_lock_busy = 9013 // .conflict
pub const err_io_failed = 9014 // .unavailable
pub const err_unsupported_os = 9015 // .unsupported

// Reserved headroom matching V's managed-array header/alignment rounding.
const array_header_overhead = u64(32)

// ReadLimits specifies explicit bounds and hardening checks for reading regular files.
// Zero value ReadLimits{} fails closed with err_invalid_limits (max_bytes must be > 0).
pub struct ReadLimits {
pub:
	max_bytes            u64
	require_single_link  bool
	forbid_writable_mode bool
}

// validate verifies that l specifies a valid positive max_bytes ceiling that
// fits safely inside a V managed []u8 allocation.
pub fn (l ReadLimits) validate() ! {
	max_alloc := u64(max_int) - array_header_overhead
	if l.max_bytes == 0 || l.max_bytes > max_alloc {
		return errors.new_literal(err_invalid_limits, .invalid_input, 'max_bytes must be > 0 and fit in managed array')
	}
}

// WriteOptions specifies creation mode, parent-directory fsync behavior, and an
// optional maximum payload size for write_new_immutable and write_atomic_replace.
// Mode defaults to 0o400 (owner read-only) and sync_parent defaults to true.
// When max_bytes is 0, no additional cap is applied beyond the managed array
// ceiling (max_int - 32); when > 0, payloads larger than max_bytes fail closed
// with err_limit_exceeded.
pub struct WriteOptions {
pub:
	mode        u32  = 0o400
	sync_parent bool = true
	max_bytes   u64
}

// validate verifies that o.mode is a valid non-zero POSIX permission bitmask
// (<= 0o777) and that max_bytes, if set, fits in a managed []u8 allocation.
pub fn (o WriteOptions) validate(data_len int) ! {
	if o.mode == 0 || o.mode > 0o777 {
		return errors.new_literal(err_invalid_options, .invalid_input, 'write mode must be in 0o001..0o777')
	}
	if data_len < 0 {
		return errors.new_literal(err_invalid_options, .invalid_input, 'data length must be non-negative')
	}
	max_alloc := u64(max_int) - array_header_overhead
	if o.max_bytes > max_alloc {
		return errors.new_literal(err_invalid_limits, .invalid_input, 'max_bytes exceeds managed array ceiling')
	}
	if o.max_bytes > 0 && u64(data_len) > o.max_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'write payload exceeds max_bytes')
	}
}

// RegularFile is a single-owner read-only handle to a validated regular file
// with pinned device id, inode number, byte size, and coarse POSIX mtime/ctime
// timestamps (second resolution; sub-second in-place rewrites with identical
// size are not distinguishable via second-resolution fields).
// Call close() or destroy() idempotently under -gc none.
pub struct RegularFile {
mut:
	fd          i32 = -1
	dev_id      u64
	ino_id      u64
	size_bytes  u64
	mtime_sec   i64
	ctime_sec   i64
	initialized bool
}

// is_valid reports whether rf holds an open regular file descriptor.
pub fn (rf &RegularFile) is_valid() bool {
	return rf.initialized && rf.fd >= 0
}

// dev returns the pinned device identifier recorded at open time.
pub fn (rf &RegularFile) dev() u64 {
	return rf.dev_id
}

// ino returns the pinned inode number recorded at open time.
pub fn (rf &RegularFile) ino() u64 {
	return rf.ino_id
}

// size returns the pinned byte size recorded at open time.
pub fn (rf &RegularFile) size() u64 {
	return rf.size_bytes
}

// read_exact_into verifies that the open file still matches its pinned
// (dev, ino, size) metadata, reads all bytes from offset 0 (retrying EINTR),
// probes for unexpected growth past EOF, and copies atomically into dst[..size].
pub fn (rf &RegularFile) read_exact_into(mut dst []u8) !int {
	if !rf.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized regular file')
	}
	if u64(dst.len) < rf.size_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'destination buffer smaller than pinned file size')
	}
	return sys_read_exact_into(rf, mut dst)
}

// close releases the underlying file descriptor idempotently.
pub fn (mut rf RegularFile) close() {
	if !rf.initialized {
		return
	}
	sys_close_fd(rf.fd)
	rf.fd = -1
	rf.dev_id = 0
	rf.ino_id = 0
	rf.size_bytes = 0
	rf.mtime_sec = 0
	rf.ctime_sec = 0
	rf.initialized = false
}

// destroy is an idempotent alias for close() under -gc none.
pub fn (mut rf RegularFile) destroy() {
	rf.close()
}

// FileLock is a single-owner non-blocking exclusive advisory file lock.
// Call release(), close(), or destroy() idempotently under -gc none.
pub struct FileLock {
mut:
	fd          i32 = -1
	initialized bool
}

// is_valid reports whether l holds an active exclusive lock descriptor.
pub fn (l &FileLock) is_valid() bool {
	return l.initialized && l.fd >= 0
}

// release unlocks and closes the underlying descriptor idempotently.
pub fn (mut l FileLock) release() {
	if !l.initialized {
		return
	}
	sys_close_fd(l.fd)
	l.fd = -1
	l.initialized = false
}

// close is an idempotent alias for release().
pub fn (mut l FileLock) close() {
	l.release()
}

// destroy is an idempotent alias for release() under -gc none.
pub fn (mut l FileLock) destroy() {
	l.release()
}

fn validate_path(path string) ! {
	if path == '' {
		return errors.new_literal(err_invalid_path, .invalid_input, 'file path must not be empty')
	}
	for i := 0; i < path.len; i++ {
		if path[i] == 0 {
			return errors.new_literal(err_invalid_path, .invalid_input, 'file path contains embedded NUL byte')
		}
	}
}

fn validate_target_file_path(path string) ! {
	validate_path(path)!
	if path[path.len - 1] == `/` {
		return errors.new_literal(err_invalid_path, .invalid_input, 'file path must not end with separator')
	}
	mut last_slash := -1
	for i := path.len - 1; i >= 0; i-- {
		if path[i] == `/` {
			last_slash = i
			break
		}
	}
	base_start := last_slash + 1
	base_len := path.len - base_start
	if base_len == 0 || (base_len == 1 && path[base_start] == `.`)
		|| (base_len == 2 && path[base_start] == `.` && path[base_start + 1] == `.`) {
		return errors.new_literal(err_invalid_path, .invalid_input, 'file path must name a file entry')
	}
}

// open_regular_readonly opens path without following symlinks or blocking,
// validates it is a regular file satisfying limits, and pins its (dev, ino, size).
pub fn open_regular_readonly(path string, limits ReadLimits) !RegularFile {
	validate_path(path)!
	limits.validate()!
	return sys_open_regular_readonly(path, limits)
}

// read_regular opens path as a validated regular file and returns an owned []u8
// containing its exact contents. Caller must free the returned slice under -gc none.
pub fn read_regular(path string, limits ReadLimits) ![]u8 {
	mut rf := open_regular_readonly(path, limits)!
	defer {
		rf.close()
	}
	size := int(rf.size())
	if size == 0 {
		mut probe := []u8{}
		_ = rf.read_exact_into(mut probe)!
		return probe
	}
	mut buf := []u8{len: size}
	_ = rf.read_exact_into(mut buf) or {
		unsafe { buf.free() }
		return err
	}
	return buf
}

// read_regular_into opens path as a validated regular file and copies its exact
// contents into dst[..n] error-atomically (leaves dst unchanged on any error).
pub fn read_regular_into(path string, limits ReadLimits, mut dst []u8) !int {
	mut rf := open_regular_readonly(path, limits)!
	defer {
		rf.close()
	}
	return rf.read_exact_into(mut dst)
}

// write_new_immutable writes data crash-atomically to a unique same-directory
// temporary file (O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC|O_NOFOLLOW), applies the
// exact target mode via fchmod, fsyncs and closes the temp file, publishes it
// without overwriting via hard-link (EEXIST fails closed with err_already_exists),
// unlinks the temp name, and (by default) fsyncs the parent directory.
// On any error before publish, the temporary file is unlinked so no truncated
// file ever appears at path.
pub fn write_new_immutable(path string, data []u8, opts WriteOptions) ! {
	validate_target_file_path(path)!
	opts.validate(data.len)!
	sys_write_new_immutable(path, data, opts)!
}

// write_atomic_replace writes data to a unique same-directory temporary file
// created with O_EXCL|O_NOFOLLOW, fsyncs the temp file, closes it, atomically
// renames it over path, and (by default) fsyncs the parent directory.
pub fn write_atomic_replace(path string, data []u8, opts WriteOptions) ! {
	validate_target_file_path(path)!
	opts.validate(data.len)!
	sys_write_atomic_replace(path, data, opts)!
}

// acquire_exclusive_lock opens/creates lock file path with
// O_RDWR|O_CREAT|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK (mode 0o600), verifies via
// fstat/S_ISREG that the target is a regular file (rejecting FIFOs/devices),
// and acquires a non-blocking exclusive advisory lock (flock LOCK_EX|LOCK_NB on
// POSIX). Returns err_lock_busy when another holder owns the lock.
pub fn acquire_exclusive_lock(path string) !FileLock {
	validate_target_file_path(path)!
	return sys_acquire_exclusive_lock(path)
}
