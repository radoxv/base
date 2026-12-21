module main

import base.errors
import base.files
import drift_v
import os
import x.json2

#include <sys/stat.h>
#include <unistd.h>

fn C.mkdir(&char, u32) i32
fn C.rmdir(&char) i32
fn C.unlink(&char) i32
fn C.symlink(&char, &char) i32
fn C.link(&char, &char) i32
fn C.stat(&char, &C.stat) i32
fn C.truncate(&char, i64) i32

$if darwin {
	fn C.mkfifo(&char, u16) i32
} $else {
	fn C.mkfifo(&char, u32) i32
}

const drift_file_limits = files.ReadLimits{ max_bytes: 64 }

struct DriftFileStatus {
	code     int
	category string
}

fn drift_file_status(err IError) DriftFileStatus {
	status := DriftFileStatus{
		code:     errors.code_of(err)
		category: errors.code_name(errors.category_of(err))
	}
	errors.destroy_error(err)
	return status
}

fn drift_read_status(path string, limits files.ReadLimits) DriftFileStatus {
	if data := files.read_regular(path, limits) {
		unsafe { data.free() }
		return DriftFileStatus{}
	} else {
		return drift_file_status(err)
	}
}

fn drift_lock_status(path string) DriftFileStatus {
	if mut holder := files.acquire_exclusive_lock(path) {
		holder.destroy()
		return DriftFileStatus{}
	} else {
		return drift_file_status(err)
	}
}

fn drift_read_text(path string) !string {
	data := files.read_regular(path, drift_file_limits)!
	defer {
		unsafe { data.free() }
	}
	return data.bytestr()
}

fn run_base_files_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	dir := '.base-files-drift-${os.getpid()}'
	defer {
		unsafe { dir.free() }
	}
	if C.mkdir(&char(dir.str), 0o700) != 0 {
		return error('could not create private base.files fixture directory')
	}
	path := '${dir}${os.path_separator}fixture'
	alias := '${dir}${os.path_separator}alias'
	fifo := '${dir}${os.path_separator}fifo'
	defer {
		C.unlink(&char(fifo.str))
		C.unlink(&char(alias.str))
		C.unlink(&char(path.str))
		C.rmdir(&char(dir.str))
		unsafe {
			path.free()
			alias.free()
			fifo.free()
		}
	}

	mut status := DriftFileStatus{}
	mut int_out := 0
	mut bool_out := false
	mut bool_secondary := false
	mut text_out := ''
	mut text_secondary := ''
	defer {
		unsafe {
			text_out.free()
			text_secondary.free()
		}
	}

	match op {
		'read_regular_and_into', 'write_new_immutable_exclusive', 'regular_file_pinned_read',
		'write_atomic_replace_and_bounds' {
			input := ctx.when_str(case_id, 'input')!
			raw := input.bytes()
			defer {
				unsafe { raw.free() }
			}
			match op {
				'read_regular_and_into' {
					files.write_atomic_replace(path, raw, files.WriteOptions{})!
					data := files.read_regular(path, drift_file_limits)!
					mut dst := []u8{len: raw.len + 1, init: 0xa5}
					defer {
						unsafe {
							data.free()
							dst.free()
						}
					}
					int_out = files.read_regular_into(path, drift_file_limits, mut dst)!
					if int_out != raw.len || data.len != raw.len
						|| unsafe { dst[..int_out] } != data || dst[raw.len] != 0xa5 {
						return error('read_regular_into did not match read_regular or preserve the destination tail')
					}
					text_out = data.bytestr()
				}
				'write_new_immutable_exclusive' {
					files.write_new_immutable(path, raw, files.WriteOptions{})!
					mut st := C.stat{}
					if C.stat(&char(path.str), &st) != 0 {
						return error('could not stat immutable file')
					}
					bool_out = u32(st.st_mode) & 0o7777 == 0o400
					alternate := 'replacement'.bytes()
					defer {
						unsafe { alternate.free() }
					}
					files.write_new_immutable(path, alternate, files.WriteOptions{}) or {
						status = drift_file_status(err)
					}
					text_out = drift_read_text(path)!
				}
				'regular_file_pinned_read' {
					files.write_atomic_replace(path, raw, files.WriteOptions{ mode: 0o600 })!
					mut st := C.stat{}
					if C.stat(&char(path.str), &st) != 0 {
						return error('could not stat pinned file')
					}
					mut file := files.open_regular_readonly(path, drift_file_limits)!
					mut dst := []u8{len: raw.len}
					defer {
						file.destroy()
						unsafe { dst.free() }
					}
					int_out = file.read_exact_into(mut dst)!
					text_out = unsafe { dst[..int_out] }.bytestr()
					if C.truncate(&char(path.str), 0) != 0 {
						return error('could not truncate pinned file')
					}
					mut changed := DriftFileStatus{}
					file.read_exact_into(mut dst) or { changed = drift_file_status(err) }
					bool_out = file.is_valid() && file.dev() == u64(st.st_dev)
						&& file.ino() == u64(st.st_ino) && file.size() == u64(st.st_size)
						&& changed.code == files.err_file_changed && dst == raw
				}
				else {
					replacement := ctx.when_str(case_id, 'text_arg')!
					limit := u64(ctx.when_int(case_id, 'int_limit')!)
					updated := replacement.bytes()
					defer {
						unsafe { updated.free() }
					}
					files.write_atomic_replace(path, raw, files.WriteOptions{})!
					mut max_status := DriftFileStatus{}
					mut mode_status := DriftFileStatus{}
					files.write_atomic_replace(path, updated, files.WriteOptions{ max_bytes: limit }) or {
						max_status = drift_file_status(err)
					}
					files.write_atomic_replace(path, updated, files.WriteOptions{ mode: 0 }) or {
						mode_status = drift_file_status(err)
					}
					original := drift_read_text(path)!
					defer {
						unsafe { original.free() }
					}
					if original != input {
						return error('a rejected write_atomic_replace changed the original file')
					}
					files.write_atomic_replace(path, updated, files.WriteOptions{})!
					text_out = drift_read_text(path)!
					text_secondary = 'max=${max_status.code}|mode=${mode_status.code}'
				}
			}
		}
		'read_zero_limits_and_path' {
			path_status := drift_read_status('', drift_file_limits)
			status = drift_read_status(path, files.ReadLimits{})
			text_out = 'path=${path_status.code}|limits=${status.code}'
		}
		'read_reject_symlink_dir_oversize', 'read_hardening_checks' {
			raw := 'regular fixture'.bytes()
			defer {
				unsafe { raw.free() }
			}
			if op == 'read_reject_symlink_dir_oversize' {
				limit := u64(ctx.when_int(case_id, 'int_limit')!)
				files.write_new_immutable(path, raw, files.WriteOptions{})!
				if C.symlink(c'fixture', &char(alias.str)) != 0 {
					return error('could not create symlink fixture')
				}
				status = drift_read_status(alias, drift_file_limits)
				dir_status := drift_read_status(dir, drift_file_limits)
				size_status := drift_read_status(path, files.ReadLimits{ max_bytes: limit })
				text_out = 'symlink=${status.code}|dir=${dir_status.code}|oversize=${size_status.code}'
			} else {
				files.write_atomic_replace(path, raw, files.WriteOptions{ mode: 0o600 })!
				limits := files.ReadLimits{
					max_bytes:            64
					forbid_writable_mode: true
					require_single_link:  true
				}
				status = drift_read_status(path, limits)
				files.write_atomic_replace(path, raw, files.WriteOptions{})!
				if C.link(&char(path.str), &char(alias.str)) != 0 {
					return error('could not create hard link fixture')
				}
				link_status := drift_read_status(path, limits)
				text_out = 'writable=${status.code}|links=${link_status.code}'
			}
		}
		'exclusive_lock_contention' {
			mut first := files.acquire_exclusive_lock(path)!
			defer {
				first.destroy()
			}
			status = drift_lock_status(path)
			bool_out = first.is_valid()
			first.release()
			first.release()
			mut second := files.acquire_exclusive_lock(path)!
			defer {
				second.destroy()
			}
			bool_secondary = !first.is_valid() && second.is_valid()
		}
		'exclusive_lock_rejects_non_regular' {
			rc := $if darwin {
				C.mkfifo(&char(fifo.str), u16(0o600))
			} $else {
				C.mkfifo(&char(fifo.str), u32(0o600))
			}
			if rc != 0 || C.symlink(c'fifo', &char(alias.str)) != 0 {
				return error('could not create FIFO and symlink fixtures')
			}
			status = drift_lock_status(alias)
			fifo_status := drift_lock_status(fifo)
			text_out = 'symlink=${status.code}|fifo=${fifo_status.code}'
		}
		'uninitialized_handles' {
			mut file := files.RegularFile{}
			mut holder := files.FileLock{}
			mut dst := [u8(0xa5)]
			defer {
				unsafe { dst.free() }
			}
			initially_invalid := !file.is_valid() && !holder.is_valid()
			file.read_exact_into(mut dst) or { status = drift_file_status(err) }
			file.destroy()
			file.destroy()
			holder.destroy()
			holder.destroy()
			bool_out = initially_invalid && !file.is_valid() && !holder.is_valid() && dst[0] == 0xa5
		}
		else {
			return error('unsupported base-files operation: ${op}')
		}
	}

	code := if status.code == 0 { '' } else { '${status.code}' }
	mut obs := {
		'ok':             json2.Any(status.code == 0)
		'error_code':     json2.Any(code)
		'category':       json2.Any(status.category)
		'int_output':     json2.Any(i64(int_out))
		'bool_output':    json2.Any(bool_out)
		'bool_secondary': json2.Any(bool_secondary)
		'text_output':    json2.Any(text_out)
		'text_secondary': json2.Any(text_secondary)
	}
	projection := json2.Any(obs).json_str()
	defer {
		unsafe {
			projection.free()
			obs.free()
			code.free()
		}
	}
	ctx.check_projection(case_id, projection)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](projection)!
		ctx.record_observation_with_writes(case_id, payload, []string{})
	}
}

fn test_base_files_contract() ! {
	cases := [
		'read-regular-and-into-roundtrip-exact-bytes',
		'read-regular-rejects-zero-limits-and-invalid-path',
		'read-regular-rejects-symlink-directory-and-oversize',
		'read-regular-enforces-forbid-writable-and-single-link',
		'write-new-immutable-creates-readonly-and-rejects-existing',
		'write-atomic-replace-swaps-payload-and-validates-bounds',
		'open-regular-readonly-pins-identity-and-detects-change',
		'acquire-exclusive-lock-rejects-contention-and-reacquires-after-release',
		'acquire-exclusive-lock-rejects-symlink-and-fifo',
		'uninitialized-handles-fail-closed-and-destroy-idempotently',
	]
	defer {
		unsafe { cases.free() }
	}
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'base-files'
		test:     'tools.drift.tests.base_files_drift_test#test_base_files_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for case_id in ctx.cases {
			run_base_files_case(mut ctx, case_id)!
		}
	})!
	assert outcome == 'passed'
}
