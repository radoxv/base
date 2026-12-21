module files

import base.errors
import os

$if !windows {
	fn C.mkdir(&char, u32) i32
	fn C.rmdir(&char) i32
	fn C.symlink(&char, &char) i32
	fn C.link(&char, &char) i32
	fn C.access(&char, i32) i32

	$if darwin {
		fn C.mkfifo(&char, u16) i32
	} $else {
		fn C.mkfifo(&char, u32) i32
	}
}

fn make_fifo_raw(path string) ! {
	$if !windows {
		c := dup_c_path(path)!
		defer {
			unsafe { free(c) }
		}
		$if darwin {
			if C.mkfifo(c, u16(0o600)) != 0 {
				return errors.new_literal(err_io_failed, .unavailable, 'mkfifo failed')
			}
		} $else {
			if C.mkfifo(c, u32(0o600)) != 0 {
				return errors.new_literal(err_io_failed, .unavailable, 'mkfifo failed')
			}
		}
	} $else {
		_ = path
		return errors.new_literal(err_unsupported_os, .unsupported, 'mkfifo unavailable on Windows')
	}
}

fn remove_file_quiet(path string) {
	$if !windows {
		c := dup_c_path(path) or {
			errors.destroy_error(err)
			return
		}
		C.unlink(c)
		unsafe { free(c) }
	} $else {
		_ = path
	}
}

fn remove_dir_quiet(path string) {
	$if !windows {
		c := dup_c_path(path) or {
			errors.destroy_error(err)
			return
		}
		C.rmdir(c)
		unsafe { free(c) }
	} $else {
		_ = path
	}
}

fn path_exists_raw(path string) bool {
	$if !windows {
		c := dup_c_path(path) or {
			errors.destroy_error(err)
			return false
		}
		rc := C.access(c, i32(0))
		unsafe { free(c) }
		return rc == 0
	} $else {
		_ = path
		return false
	}
}

fn make_symlink_raw(target string, link_path string) ! {
	$if !windows {
		c_target := dup_c_path(target)!
		defer {
			unsafe { free(c_target) }
		}
		c_link := dup_c_path(link_path)!
		defer {
			unsafe { free(c_link) }
		}
		if C.symlink(c_target, c_link) != 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'symlink failed')
		}
	} $else {
		_ = target
		_ = link_path
		return errors.new_literal(err_unsupported_os, .unsupported, 'symlink unavailable on Windows')
	}
}

fn make_hardlink_raw(old_path string, new_path string) ! {
	$if !windows {
		c_old := dup_c_path(old_path)!
		defer {
			unsafe { free(c_old) }
		}
		c_new := dup_c_path(new_path)!
		defer {
			unsafe { free(c_new) }
		}
		if C.link(c_old, c_new) != 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'hardlink failed')
		}
	} $else {
		_ = old_path
		_ = new_path
		return errors.new_literal(err_unsupported_os, .unsupported, 'link unavailable on Windows')
	}
}

fn make_temp_dir(tag string) !string {
	$if !windows {
		tmp := os.temp_dir()
		dir := '${tmp}${os.path_separator}base_files_${tag}_${os.getpid()}'
		unsafe { tmp.free() }
		c_dir := dup_c_path(dir)!
		defer {
			unsafe { free(c_dir) }
		}
		C.rmdir(c_dir)
		if C.mkdir(c_dir, u32(0o700)) != 0 {
			unsafe { dir.free() }
			return errors.new_literal(err_io_failed, .unavailable, 'mkdir failed')
		}
		return dir
	} $else {
		_ = tag
		return errors.new_literal(err_unsupported_os, .unsupported, 'POSIX temp dir helper unavailable on Windows')
	}
}

fn cleanup_temp_dir(dir string) {
	remove_dir_quiet(dir)
	unsafe { dir.free() }
}

fn test_validation_zero_values_and_paths() {
	zero_lim := ReadLimits{}
	if _ := zero_lim.validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_limits
		errors.destroy_error(err)
	}
	bad_opts := WriteOptions{
		mode: 0
	}
	if _ := bad_opts.validate(0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_options
		errors.destroy_error(err)
	}
	bad_mode_hi := WriteOptions{
		mode: 0o1777
	}
	if _ := bad_mode_hi.validate(0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_options
		errors.destroy_error(err)
	}
	empty_path := ''
	if _ := read_regular(empty_path, ReadLimits{ max_bytes: 16 }) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_path
		errors.destroy_error(err)
	}
	nul_path := 'abc\x00def'
	if _ := read_regular(nul_path, ReadLimits{ max_bytes: 16 }) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_path
		errors.destroy_error(err)
	}
	mut zero_rf := RegularFile{}
	assert !zero_rf.is_valid()
	mut dst := [u8(1), 2, 3]
	defer {
		unsafe { dst.free() }
	}
	if _ := zero_rf.read_exact_into(mut dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	zero_rf.close()
	zero_rf.destroy()
	mut zero_lock := FileLock{}
	assert !zero_lock.is_valid()
	zero_lock.release()
	zero_lock.close()
	zero_lock.destroy()
}

fn test_write_read_immutable_atomic_and_policies() ! {
	$if windows {
		return
	}
	dir := make_temp_dir('rw')!
	defer {
		cleanup_temp_dir(dir)
	}
	imm_path := '${dir}/immutable.bin'
	defer {
		remove_file_quiet(imm_path)
		unsafe { imm_path.free() }
	}
	payload := [u8(`h`), `e`, `l`, `l`, `o`, `!`]
	defer {
		unsafe { payload.free() }
	}
	write_new_immutable(imm_path, payload, WriteOptions{})!

	// Second write_new_immutable must fail closed with err_already_exists
	// without overwriting target or leaving temp files behind.
	alt_payload := [u8(`X`), `Y`, `Z`]
	defer {
		unsafe { alt_payload.free() }
	}
	if _ := write_new_immutable(imm_path, alt_payload, WriteOptions{}) {
		assert false
	} else {
		assert errors.code_of(err) == err_already_exists
		errors.destroy_error(err)
	}
	// Verify original content is intact after failed write_new_immutable
	after_coll := read_regular(imm_path, ReadLimits{
		max_bytes:            64
		require_single_link:  true
		forbid_writable_mode: true
	})!
	defer {
		unsafe { after_coll.free() }
	}
	assert after_coll.len == payload.len && after_coll[0] == `h`

	// Read with strict single-link + non-writable mode
	strict_lim := ReadLimits{
		max_bytes:            64
		require_single_link:  true
		forbid_writable_mode: true
	}
	data := read_regular(imm_path, strict_lim)!
	defer {
		unsafe { data.free() }
	}
	assert data.len == payload.len
	for i := 0; i < payload.len; i++ {
		assert data[i] == payload[i]
	}

	// Oversize limit rejects atomically on read_regular_into
	mut dst := [u8(0xaa), 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa]
	defer {
		unsafe { dst.free() }
	}
	if _ := read_regular_into(imm_path, ReadLimits{ max_bytes: 5 }, mut dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	assert dst[0] == 0xaa && dst[5] == 0xaa

	// Successful read_regular_into
	n := read_regular_into(imm_path, strict_lim, mut dst)!
	assert n == payload.len
	for i := 0; i < payload.len; i++ {
		assert dst[i] == payload[i]
	}
	assert dst[6] == 0xaa

	// Pinned RegularFile handle metadata & repeated read_exact_into
	mut rf := open_regular_readonly(imm_path, strict_lim)!
	assert rf.is_valid()
	assert rf.size() == u64(payload.len)
	assert rf.ino() != 0
	n2 := rf.read_exact_into(mut dst)!
	assert n2 == payload.len
	rf.close()
	rf.close() // idempotent
	assert !rf.is_valid()

	// Reject directory as non-regular file
	if _ := read_regular(dir, strict_lim) {
		assert false
	} else {
		assert errors.code_of(err) == err_not_regular_file
		errors.destroy_error(err)
	}

	// Reject symlink via O_NOFOLLOW
	link_path := '${dir}/sym.bin'
	defer {
		remove_file_quiet(link_path)
		unsafe { link_path.free() }
	}
	make_symlink_raw(imm_path, link_path)!
	if _ := read_regular(link_path, strict_lim) {
		assert false
	} else {
		assert errors.code_of(err) == err_symlink_rejected
		errors.destroy_error(err)
	}

	// Reject writable file when forbid_writable_mode is set
	rw_path := '${dir}/writable.bin'
	defer {
		remove_file_quiet(rw_path)
		unsafe { rw_path.free() }
	}
	write_atomic_replace(rw_path, payload, WriteOptions{ mode: 0o600 })!
	if _ := read_regular(rw_path, strict_lim) {
		assert false
	} else {
		assert errors.code_of(err) == err_writable_mode
		errors.destroy_error(err)
	}

	// Atomic replace overwrites target cleanly
	updated := [u8(`o`), `k`, `2`]
	defer {
		unsafe { updated.free() }
	}
	write_atomic_replace(rw_path, updated, WriteOptions{ mode: 0o400 })!
	got := read_regular(rw_path, strict_lim)!
	defer {
		unsafe { got.free() }
	}
	assert got.len == 3 && got[0] == `o` && got[1] == `k` && got[2] == `2`

	// Reject multiple hard links when require_single_link is set
	hl_path := '${dir}/hardlink.bin'
	defer {
		remove_file_quiet(hl_path)
		unsafe { hl_path.free() }
	}
	make_hardlink_raw(imm_path, hl_path)!
	if _ := read_regular(imm_path, strict_lim) {
		assert false
	} else {
		assert errors.code_of(err) == err_multiple_links
		errors.destroy_error(err)
	}
}

fn test_write_max_bytes_and_empty_file() ! {
	$if windows {
		return
	}
	dir := make_temp_dir('empty')!
	defer {
		cleanup_temp_dir(dir)
	}
	empty_path := '${dir}/empty.bin'
	defer {
		remove_file_quiet(empty_path)
		unsafe { empty_path.free() }
	}
	empty_data := []u8{}
	too_big := [u8(1), 2, 3]
	defer {
		unsafe { too_big.free() }
	}
	if _ := write_new_immutable(empty_path, too_big, WriteOptions{ max_bytes: 2 }) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	assert !path_exists_raw(empty_path)

	write_new_immutable(empty_path, empty_data, WriteOptions{})!
	got := read_regular(empty_path, ReadLimits{
		max_bytes:            16
		require_single_link:  true
		forbid_writable_mode: true
	})!
	defer {
		unsafe { got.free() }
	}
	assert got.len == 0
}

fn test_exclusive_lock_contention_and_idempotent_release() ! {
	$if windows {
		return
	}
	dir := make_temp_dir('lock')!
	defer {
		cleanup_temp_dir(dir)
	}
	lock_path := '${dir}/state.lock'
	defer {
		remove_file_quiet(lock_path)
		unsafe { lock_path.free() }
	}
	mut l1 := acquire_exclusive_lock(lock_path)!
	assert l1.is_valid()
	if _ := acquire_exclusive_lock(lock_path) {
		assert false
	} else {
		assert errors.code_of(err) == err_lock_busy
		errors.destroy_error(err)
	}
	l1.release()
	l1.release() // idempotent
	assert !l1.is_valid()

	mut l2 := acquire_exclusive_lock(lock_path)!
	assert l2.is_valid()
	l2.destroy()
	assert !l2.is_valid()

	// Reject FIFO non-blockingly in acquire_exclusive_lock and read_regular
	fifo_path := '${dir}/pipe.fifo'
	defer {
		remove_file_quiet(fifo_path)
		unsafe { fifo_path.free() }
	}
	make_fifo_raw(fifo_path)!
	if _ := acquire_exclusive_lock(fifo_path) {
		assert false
	} else {
		assert errors.code_of(err) == err_not_regular_file
		errors.destroy_error(err)
	}
	if _ := read_regular(fifo_path, ReadLimits{ max_bytes: 16 }) {
		assert false
	} else {
		assert errors.code_of(err) == err_not_regular_file
		errors.destroy_error(err)
	}
}

fn test_windows_unsupported_fail_closed() {
	$if windows {
		tmp := os.temp_dir()
		defer {
			unsafe { tmp.free() }
		}
		path := '${tmp}${os.path_separator}base_files_win_probe.bin'
		defer {
			unsafe { path.free() }
		}
		lim := ReadLimits{
			max_bytes: 16
		}
		if _ := read_regular(path, lim) {
			assert false
		} else {
			assert errors.code_of(err) == err_unsupported_os
			assert errors.category_of(err) == .unsupported
			errors.destroy_error(err)
		}
		if mut rf := open_regular_readonly(path, lim) {
			rf.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_unsupported_os
			errors.destroy_error(err)
		}
		if _ := write_new_immutable(path, []u8{}, WriteOptions{}) {
			assert false
		} else {
			assert errors.code_of(err) == err_unsupported_os
			errors.destroy_error(err)
		}
		if _ := write_atomic_replace(path, []u8{}, WriteOptions{}) {
			assert false
		} else {
			assert errors.code_of(err) == err_unsupported_os
			errors.destroy_error(err)
		}
		if mut lk := acquire_exclusive_lock(path) {
			lk.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_unsupported_os
			errors.destroy_error(err)
		}
	}
}
