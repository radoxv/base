module main

import base.files

$if !windows {
	#include <stdlib.h>
	fn C.mkdtemp(&char) &char
}

fn main() {
	$if windows {
		assert files.err_unsupported_os != 0
	} $else {
		probe_files() or { panic(err) }
	}
}

$if !windows {
	fn probe_files() ! {
		template := './base-files-probe-XXXXXX\x00'.bytes()
		defer { unsafe { template.free() } }
		raw_dir := C.mkdtemp(&char(template.data))
		assert raw_dir != unsafe { nil }
		defer { assert C.rmdir(raw_dir) == 0 }

		dir := unsafe { tos2(&u8(raw_dir)) }
		path := '${dir}/state'
		lock_path := '${dir}/state.lock'
		defer {
			C.unlink(&char(lock_path.str))
			C.unlink(&char(path.str))
			unsafe {
				lock_path.free()
				path.free()
			}
		}
		initial := [u8(1)]!
		replacement := [u8(2), 3]!
		files.write_new_immutable(path, unsafe { initial[..] }, files.WriteOptions{})!
		mut file := files.open_regular_readonly(path, max_bytes: 4096)!
		defer { file.close() }
		assert file.is_valid()
		assert file.size() == u64(initial.len)
		files.write_atomic_replace(path, unsafe { replacement[..] }, files.WriteOptions{})!
		actual := files.read_regular(path, max_bytes: 4096)!
		defer { unsafe { actual.free() } }
		assert actual.len == replacement.len
		assert actual[0] == replacement[0] && actual[1] == replacement[1]
		mut handle := files.acquire_exclusive_lock(lock_path)!
		defer { handle.release() }
		assert handle.is_valid()
	}
}
