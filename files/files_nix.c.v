module files

import base.errors
import sync.stdatomic

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

// Name the native POSIX declarations separately in V so they do not depend
// on or collide with declarations in vlib/os and vlib/time.
#define base_files_stat stat
#define base_files_fstat fstat
#define base_files_timespec timespec
#define base_files_clock_gettime clock_gettime

struct C.base_files_stat {
	st_mode  u32
	st_nlink u64
	st_size  i64
	st_dev   u64
	st_ino   u64
	st_mtime i64
	st_ctime i64
}

struct C.base_files_timespec {
	tv_sec  i64
	tv_nsec i64
}

fn C.lseek(i32, i64, i32) i64
fn C.fsync(i32) i32
fn C.base_files_fstat(i32, &C.base_files_stat) i32
fn C.fchmod(i32, u32) i32
fn C.link(&char, &char) i32
fn C.unlink(&char) i32
fn C.flock(i32, i32) i32
fn C.getpid() i32
fn C.base_files_clock_gettime(i32, &C.base_files_timespec) i32
fn C.S_ISREG(u32) i32

// Cap individual POSIX read/write syscalls at 1 GiB so count stays well below
// INT_MAX on macOS/BSD where larger transfers fail with EINVAL.
const max_io_chunk = 1 << 30

struct TempSeqCounter {
mut:
	next u64 = 1
}

const temp_seq_counter = TempSeqCounter{}

fn next_temp_seq() u64 {
	ptr := unsafe { &u64(&temp_seq_counter.next) }
	return stdatomic.fetch_add_u64(ptr, 1)
}

fn temp_entropy_stamp() u64 {
	ts := unsafe { &C.base_files_timespec(vcalloc(int(sizeof(C.base_files_timespec)))) }
	if ts == unsafe { nil } {
		return 0
	}
	defer {
		unsafe { free(ts) }
	}
	if C.base_files_clock_gettime(i32(C.CLOCK_REALTIME), ts) != 0 {
		return 0
	}
	sec := u64(ts.tv_sec)
	nsec := u64(ts.tv_nsec)
	// Mix seconds and nanoseconds to avoid collisions across PID 1 container restarts.
	return (sec << 30) ^ nsec ^ (sec >> 34)
}

fn map_open_errno(e i32) IError {
	if e == C.ELOOP {
		return errors.new_literal(err_symlink_rejected, .invalid_input, 'symlink rejected by O_NOFOLLOW')
	}
	if e == C.ENOENT {
		return errors.new_literal(err_not_found, .not_found, 'file or parent directory not found')
	}
	if e == C.EEXIST {
		return errors.new_literal(err_already_exists, .conflict, 'target file already exists')
	}
	if e == C.EISDIR || e == C.ENOTDIR {
		return errors.new_literal(err_not_regular_file, .invalid_input, 'path is not a regular file')
	}
	return errors.new_literal(err_io_failed, .unavailable, 'failed to open file')
}

fn dup_c_path(path string) !&char {
	ptr := unsafe { vcalloc(path.len + 1) }
	if ptr == unsafe { nil } {
		return errors.new_literal(err_io_failed, .unavailable, 'failed to allocate path buffer')
	}
	if path != '' {
		unsafe { vmemcpy(ptr, path.str, path.len) }
	}
	return &char(ptr)
}

fn dup_parent_c_path(path string) !&char {
	mut last_slash := -1
	for i := path.len - 1; i >= 0; i-- {
		if path[i] == `/` {
			last_slash = i
			break
		}
	}
	if last_slash < 0 {
		ptr := unsafe { &u8(vcalloc(2)) }
		if ptr == unsafe { nil } {
			return errors.new_literal(err_io_failed, .unavailable, 'failed to allocate parent path buffer')
		}
		unsafe {
			ptr[0] = `.`
		}
		return &char(ptr)
	}
	if last_slash == 0 {
		ptr := unsafe { &u8(vcalloc(2)) }
		if ptr == unsafe { nil } {
			return errors.new_literal(err_io_failed, .unavailable, 'failed to allocate parent path buffer')
		}
		unsafe {
			ptr[0] = `/`
		}
		return &char(ptr)
	}
	ptr := unsafe { vcalloc(last_slash + 1) }
	if ptr == unsafe { nil } {
		return errors.new_literal(err_io_failed, .unavailable, 'failed to allocate parent path buffer')
	}
	unsafe { vmemcpy(ptr, path.str, last_slash) }
	return &char(ptr)
}

fn open_c_retry(c_path &char, flags i32, mode i32) i32 {
	for {
		fd := C.open(c_path, flags, mode)
		if fd >= 0 || C.errno != C.EINTR {
			return fd
		}
	}
	return -1
}

fn fstat_retry(fd i32, st &C.base_files_stat) i32 {
	for {
		rc := C.base_files_fstat(fd, st)
		if rc == 0 || C.errno != C.EINTR {
			return rc
		}
	}
	return -1
}

fn fsync_retry(fd i32) i32 {
	for {
		rc := C.fsync(fd)
		if rc == 0 || C.errno != C.EINTR {
			return rc
		}
	}
	return -1
}

fn write_all_retry(fd i32, data []u8) ! {
	mut pos := 0
	for pos < data.len {
		rem := data.len - pos
		chunk := if rem > max_io_chunk { max_io_chunk } else { rem }
		n := unsafe { C.write(fd, &data[pos], uint(chunk)) }
		if n < 0 {
			if C.errno == C.EINTR {
				continue
			}
			return errors.new_literal(err_io_failed, .unavailable, 'write syscall failed')
		}
		if n == 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'write syscall made no progress')
		}
		pos += n
	}
}

fn read_exact_retry(fd i32, buf voidptr, expected int) ! {
	mut pos := 0
	for pos < expected {
		rem := expected - pos
		chunk := if rem > max_io_chunk { max_io_chunk } else { rem }
		n := unsafe { C.read(fd, &u8(buf) + pos, uint(chunk)) }
		if n < 0 {
			if C.errno == C.EINTR {
				continue
			}
			return errors.new_literal(err_io_failed, .unavailable, 'read syscall failed')
		}
		if n == 0 {
			return errors.new_literal(err_file_changed, .conflict, 'file truncated during read')
		}
		pos += n
	}
}

fn probe_eof_retry(fd i32) ! {
	mut extra := u8(0)
	for {
		n := unsafe { C.read(fd, &extra, uint(1)) }
		if n < 0 {
			if C.errno == C.EINTR {
				continue
			}
			return errors.new_literal(err_io_failed, .unavailable, 'eof probe read failed')
		}
		if n > 0 {
			return errors.new_literal(err_file_changed, .conflict, 'file grew during read')
		}
		return
	}
}

fn sync_parent_dir(path string) ! {
	parent_c := dup_parent_c_path(path)!
	defer {
		unsafe { free(parent_c) }
	}
	dfd := open_c_retry(parent_c, i32(C.O_RDONLY | C.O_DIRECTORY | C.O_CLOEXEC), i32(0))
	if dfd < 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'failed to open parent directory for fsync')
	}
	rc := fsync_retry(dfd)
	close_rc := C.close(dfd)
	if rc != 0 || close_rc != 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'failed to fsync parent directory')
	}
}

fn sys_close_fd(fd i32) {
	if fd >= 0 {
		C.close(fd)
	}
}

fn sys_open_regular_readonly(path string, limits ReadLimits) !RegularFile {
	c_path := dup_c_path(path)!
	defer {
		unsafe { free(c_path) }
	}
	flags := i32(C.O_RDONLY | C.O_CLOEXEC | C.O_NOFOLLOW | C.O_NONBLOCK)
	fd := open_c_retry(c_path, flags, i32(0))
	if fd < 0 {
		return map_open_errno(i32(C.errno))
	}
	mut ok := false
	defer {
		if !ok {
			C.close(fd)
		}
	}
	st := unsafe { &C.base_files_stat(vcalloc(int(sizeof(C.base_files_stat)))) }
	if st == unsafe { nil } {
		return errors.new_literal(err_io_failed, .unavailable, 'failed to allocate stat buffer')
	}
	defer {
		unsafe { free(st) }
	}
	if fstat_retry(fd, st) != 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'fstat failed')
	}
	mode := u32(st.st_mode)
	if C.S_ISREG(mode) == 0 {
		return errors.new_literal(err_not_regular_file, .invalid_input, 'path is not a regular file')
	}
	if limits.forbid_writable_mode && (mode & u32(0o222)) != 0 {
		return errors.new_literal(err_writable_mode, .invalid_input, 'regular file has writable permission bits')
	}
	if limits.require_single_link && u64(st.st_nlink) != 1 {
		return errors.new_literal(err_multiple_links, .invalid_input, 'regular file has multiple hard links')
	}
	if st.st_size < 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'regular file reported negative size')
	}
	file_size := u64(st.st_size)
	if file_size > limits.max_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'regular file exceeds max_bytes')
	}
	ok = true
	return RegularFile{
		fd:          fd
		dev_id:      u64(st.st_dev)
		ino_id:      u64(st.st_ino)
		size_bytes:  file_size
		mtime_sec:   i64(st.st_mtime)
		ctime_sec:   i64(st.st_ctime)
		initialized: true
	}
}

fn check_pinned_stat(rf &RegularFile) ! {
	st := unsafe { &C.base_files_stat(vcalloc(int(sizeof(C.base_files_stat)))) }
	if st == unsafe { nil } {
		return errors.new_literal(err_io_failed, .unavailable, 'failed to allocate stat buffer')
	}
	defer {
		unsafe { free(st) }
	}
	if fstat_retry(rf.fd, st) != 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'fstat failed on pinned regular file')
	}
	if C.S_ISREG(u32(st.st_mode)) == 0 || st.st_size < 0 || u64(st.st_dev) != rf.dev_id
		|| u64(st.st_ino) != rf.ino_id || u64(st.st_size) != rf.size_bytes
		|| i64(st.st_mtime) != rf.mtime_sec || i64(st.st_ctime) != rf.ctime_sec {
		return errors.new_literal(err_file_changed, .conflict, 'pinned regular file metadata changed')
	}
}

fn sys_read_exact(rf &RegularFile) ![]u8 {
	check_pinned_stat(rf)!
	if C.lseek(rf.fd, i64(0), i32(C.SEEK_SET)) != 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'lseek failed on regular file')
	}
	if rf.size_bytes == 0 {
		probe_eof_retry(rf.fd)!
		check_pinned_stat(rf)!
		return []u8{}
	}
	n := int(rf.size_bytes)
	buf := []u8{len: n}
	mut ok := false
	defer {
		if !ok {
			unsafe { buf.free() }
		}
	}
	read_exact_retry(rf.fd, buf.data, n)!
	probe_eof_retry(rf.fd)!
	check_pinned_stat(rf)!
	ok = true
	return buf
}

fn format_u64_ascii(v u64, mut out [24]u8) int {
	if v == 0 {
		out[0] = `0`
		return 1
	}
	mut tmp := [24]u8{}
	mut n := 0
	mut cur := v
	for cur > 0 {
		tmp[n] = u8(`0` + (cur % 10))
		cur /= 10
		n++
	}
	for i := 0; i < n; i++ {
		out[i] = tmp[n - 1 - i]
	}
	return n
}

fn format_u64_hex(v u64, mut out [16]u8) int {
	if v == 0 {
		out[0] = `0`
		return 1
	}
	mut tmp := [16]u8{}
	mut n := 0
	mut cur := v
	for cur > 0 {
		d := u8(cur & 0x0f)
		tmp[n] = if d < 10 { u8(`0` + d) } else { u8(`a` + d - 10) }
		cur >>= 4
		n++
	}
	for i := 0; i < n; i++ {
		out[i] = tmp[n - 1 - i]
	}
	return n
}

fn build_temp_c_path(target_path string, pid u64, stamp u64, seq u64) !&char {
	mut last_slash := -1
	for i := target_path.len - 1; i >= 0; i-- {
		if target_path[i] == `/` {
			last_slash = i
			break
		}
	}
	mut pid_buf := [24]u8{}
	pid_len := format_u64_ascii(pid, mut pid_buf)
	mut stamp_buf := [16]u8{}
	stamp_len := format_u64_hex(stamp, mut stamp_buf)
	mut seq_buf := [24]u8{}
	seq_len := format_u64_ascii(seq, mut seq_buf)
	// Prefix length: ".tmp." (5) + pid + "." (1) + stamp_hex + "." (1) + seq + NUL (1)
	prefix_len := if last_slash < 0 { 0 } else { last_slash + 1 }
	total_len := prefix_len + 5 + pid_len + 1 + stamp_len + 1 + seq_len + 1
	ptr := unsafe { &u8(vcalloc(total_len)) }
	if ptr == unsafe { nil } {
		return errors.new_literal(err_io_failed, .unavailable, 'failed to allocate temp path buffer')
	}
	mut pos := 0
	if prefix_len > 0 {
		unsafe { vmemcpy(ptr, target_path.str, prefix_len) }
		pos = prefix_len
	}
	unsafe {
		ptr[pos] = `.`
		ptr[pos + 1] = `t`
		ptr[pos + 2] = `m`
		ptr[pos + 3] = `p`
		ptr[pos + 4] = `.`
		pos += 5
		vmemcpy(ptr + pos, &pid_buf[0], pid_len)
		pos += pid_len
		ptr[pos] = `.`
		pos++
		vmemcpy(ptr + pos, &stamp_buf[0], stamp_len)
		pos += stamp_len
		ptr[pos] = `.`
		pos++
		vmemcpy(ptr + pos, &seq_buf[0], seq_len)
	}
	return &char(ptr)
}

struct OpenTempResult {
	fd    i32
	cpath &char
}

fn open_unique_temp(path string, init_mode i32) !OpenTempResult {
	pid := u64(C.getpid())
	stamp := temp_entropy_stamp()
	flags := i32(C.O_WRONLY | C.O_CREAT | C.O_EXCL | C.O_CLOEXEC | C.O_NOFOLLOW)
	for attempt := 0; attempt < 16; attempt++ {
		seq := next_temp_seq()
		cand := build_temp_c_path(path, pid, stamp, seq)!
		cfd := open_c_retry(cand, flags, init_mode)
		if cfd >= 0 {
			return OpenTempResult{
				fd:    cfd
				cpath: cand
			}
		}
		open_err := i32(C.errno)
		unsafe { free(cand) }
		if open_err != C.EEXIST {
			return map_open_errno(open_err)
		}
	}
	return errors.new_literal(err_already_exists, .conflict, 'could not allocate unique temp file')
}

fn sys_write_new_immutable(path string, data []u8, opts WriteOptions) ! {
	c_path := dup_c_path(path)!
	defer {
		unsafe { free(c_path) }
	}
	tmp := open_unique_temp(path, i32(0o600))!
	mut published := false
	mut fd_open := true
	defer {
		if fd_open {
			C.close(tmp.fd)
		}
		if !published {
			C.unlink(tmp.cpath)
		}
		unsafe { free(tmp.cpath) }
	}
	write_all_retry(tmp.fd, data)!
	if C.fchmod(tmp.fd, opts.mode) != 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'fchmod failed on temp file')
	}
	if fsync_retry(tmp.fd) != 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'fsync failed on temp file')
	}
	fd_open = false
	if C.close(tmp.fd) != 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'close failed on temp file')
	}
	if C.link(tmp.cpath, c_path) != 0 {
		return map_open_errno(i32(C.errno))
	}
	unlink_rc := C.unlink(tmp.cpath)
	published = true
	if unlink_rc != 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'failed to unlink published temp file')
	}
	if opts.sync_parent {
		sync_parent_dir(path)!
	}
}

fn sys_write_atomic_replace(path string, data []u8, opts WriteOptions) ! {
	target_c := dup_c_path(path)!
	defer {
		unsafe { free(target_c) }
	}
	tmp := open_unique_temp(path, i32(0o600))!
	mut renamed := false
	mut fd_open := true
	defer {
		if fd_open {
			C.close(tmp.fd)
		}
		if !renamed {
			C.unlink(tmp.cpath)
		}
		unsafe { free(tmp.cpath) }
	}
	write_all_retry(tmp.fd, data)!
	if C.fchmod(tmp.fd, opts.mode) != 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'fchmod failed on temp file')
	}
	if fsync_retry(tmp.fd) != 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'fsync failed on temp file')
	}
	fd_open = false
	if C.close(tmp.fd) != 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'close failed on temp file')
	}
	if C.rename(tmp.cpath, target_c) != 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'atomic rename failed')
	}
	renamed = true
	if opts.sync_parent {
		sync_parent_dir(path)!
	}
}

fn sys_acquire_exclusive_lock(path string) !FileLock {
	c_path := dup_c_path(path)!
	defer {
		unsafe { free(c_path) }
	}
	flags := i32(C.O_RDWR | C.O_CREAT | C.O_CLOEXEC | C.O_NOFOLLOW | C.O_NONBLOCK)
	fd := open_c_retry(c_path, flags, i32(0o600))
	if fd < 0 {
		return map_open_errno(i32(C.errno))
	}
	mut ok := false
	defer {
		if !ok {
			C.close(fd)
		}
	}
	st := unsafe { &C.base_files_stat(vcalloc(int(sizeof(C.base_files_stat)))) }
	if st == unsafe { nil } {
		return errors.new_literal(err_io_failed, .unavailable, 'failed to allocate stat buffer')
	}
	defer {
		unsafe { free(st) }
	}
	if fstat_retry(fd, st) != 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'fstat failed on lock file')
	}
	if C.S_ISREG(u32(st.st_mode)) == 0 {
		return errors.new_literal(err_not_regular_file, .invalid_input, 'lock path is not a regular file')
	}
	for {
		if C.flock(fd, i32(C.LOCK_EX | C.LOCK_NB)) == 0 {
			ok = true
			return FileLock{
				fd:          fd
				initialized: true
			}
		}
		flock_err := i32(C.errno)
		if flock_err == C.EINTR {
			continue
		}
		if flock_err == C.EWOULDBLOCK || flock_err == C.EAGAIN {
			return errors.new_literal(err_lock_busy, .conflict, 'exclusive file lock is already held')
		}
		return errors.new_literal(err_io_failed, .unavailable, 'flock failed on lock file')
	}
	return errors.new_literal(err_io_failed, .unavailable, 'flock failed on lock file')
}
