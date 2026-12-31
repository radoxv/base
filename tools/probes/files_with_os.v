module main

import base.files
import os

fn main() {
	assert os.is_file(@FILE)
	$if windows {
		assert files.err_unsupported_os != 0
	} $else {
		mut file := files.open_regular_readonly(@FILE, max_bytes: 4096) or { panic(err) }
		defer { file.close() }
		assert file.is_valid()
		assert file.size() > 0
	}
}
