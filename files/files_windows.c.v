module files

import base.errors

fn sys_close_fd(fd i32) {
	_ = fd
}

fn sys_open_regular_readonly(path string, limits ReadLimits) !RegularFile {
	_ = path
	_ = limits
	return errors.new_literal(err_unsupported_os, .unsupported, 'base.files POSIX implementation is unavailable on Windows')
}

fn sys_read_exact_into(rf &RegularFile, mut dst []u8) !int {
	_ = rf
	_ = dst
	return errors.new_literal(err_unsupported_os, .unsupported, 'base.files POSIX implementation is unavailable on Windows')
}

fn sys_write_new_immutable(path string, data []u8, opts WriteOptions) ! {
	_ = path
	_ = data
	_ = opts
	return errors.new_literal(err_unsupported_os, .unsupported, 'base.files POSIX implementation is unavailable on Windows')
}

fn sys_write_atomic_replace(path string, data []u8, opts WriteOptions) ! {
	_ = path
	_ = data
	_ = opts
	return errors.new_literal(err_unsupported_os, .unsupported, 'base.files POSIX implementation is unavailable on Windows')
}

fn sys_acquire_exclusive_lock(path string) !FileLock {
	_ = path
	return errors.new_literal(err_unsupported_os, .unsupported, 'base.files POSIX implementation is unavailable on Windows')
}
