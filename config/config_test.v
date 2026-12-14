module config

import os
import time
import base.context
import base.errors

struct CustomSource {
	src_name string
	entries  []EntryView
}

fn (s CustomSource) name() string {
	return s.src_name
}

fn (s CustomSource) kind() SourceKind {
	return .memory
}

fn (s CustomSource) read_all() !RawEntries {
	return MemorySource{
		source_name: s.src_name
		pairs:       s.entries
	}.read_all()
}

fn make_test_temp_path(tag string) string {
	tmp := os.temp_dir()
	pid := os.getpid()
	clean := if tmp.len > 1 && (tmp[tmp.len - 1] == `/` || tmp[tmp.len - 1] == `\\`) {
		tmp[..tmp.len - 1]
	} else {
		tmp
	}
	res := '${clean}/types_cfg_${tag}_${pid}.cfg'
	if tmp.len > 0 {
		unsafe { tmp.free() }
	}
	return res
}

fn write_test_file(path string, content string) {
	os.write_file(path, content) or { panic('failed to write test file') }
}

fn test_contract_explicit_source_precedence_and_provenance() {
	path := make_test_temp_path('prec_1')
	defer {
		os.rm(path) or { unsafe { err.free() } }
		unsafe { path.free() }
	}
	write_test_file(path, 'port = 8080\n')
	mappings := [EnvMapping{
		env_name:   'APP_PORT'
		config_key: 'port'
	}]
	overrides := [EnvPair{
		env_name: 'APP_PORT'
		value:    '9090'
	}]
	sources := [
		SourceSpec(FileSource{
			path:        path
			max_bytes:   4096
			max_entries: 16
		}),
		SourceSpec(EnvSource{
			source_name:   'env'
			mappings:      mappings
			override_vals: overrides
			use_os_env:    false
		}),
	]
	schema := Schema{
		fields:         [FieldSpec{
			key:        'port'
			value_type: .int_val
			required:   true
		}]
		max_violations: 8
	}
	mut snap := load_snapshot(sources, schema, LoadOptions{ max_entries: 16 })!
	assert snap.version() == 1
	assert snap.get_int('port')! == 9090
	assert snap.origin_of('port') or { '' } == 'env'
	assert snap.source_kind_of('port') or { SourceKind.memory } == .env
	snap.destroy()

	// Reversed precedence flips winner to file.
	rev_sources := [sources[1], sources[0]]
	mut rev_snap := load_snapshot(rev_sources, schema, LoadOptions{ max_entries: 16 })!
	assert rev_snap.get_int('port')! == 8080
	assert rev_snap.origin_of('port') or { '' } == path
	assert rev_snap.source_kind_of('port') or { SourceKind.memory } == .file
	rev_snap.destroy()
	unsafe {
		mappings.free()
		overrides.free()
		sources.free()
		rev_sources.free()
		schema.fields.free()
	}
}

fn test_contract_fail_closed_schema_and_duplicates() {
	schema := Schema{
		fields:         [FieldSpec{
			key:        'port'
			value_type: .int_val
			required:   true
		}]
		max_violations: 8
	}
	// Missing required key -> 7004
	s_empty := [SourceSpec(MemorySource{
		source_name: 'mem'
		pairs:       []
	})]
	if mut snap := load_snapshot(s_empty, schema, LoadOptions{ max_entries: 8 }) {
		snap.destroy()
		assert false
	} else {
		assert err.code() == err_missing_key
		errors.destroy_error(err)
	}

	// Unknown key rejected by default -> 7003
	s_unk := [
		SourceSpec(MemorySource{
			source_name: 'mem'
			pairs:       [
				EntryView{
					key:       'port'
					raw_value: '8080'
				},
				EntryView{
					key:       'extra_key'
					raw_value: 'x'
				},
			]
		}),
	]
	if mut snap := load_snapshot(s_unk, schema, LoadOptions{ max_entries: 8 }) {
		snap.destroy()
		assert false
	} else {
		assert err.code() == err_unknown_key
		errors.destroy_error(err)
	}

	// Duplicate key in single source -> 7006
	s_dup := [
		SourceSpec(MemorySource{
			source_name: 'mem'
			pairs:       [
				EntryView{
					key:       'port'
					raw_value: '8080'
				},
				EntryView{
					key:       'port'
					raw_value: '9090'
				},
			]
		}),
	]
	if mut snap := load_snapshot(s_dup, schema, LoadOptions{ max_entries: 8 }) {
		snap.destroy()
		assert false
	} else {
		assert err.code() == err_ambiguous_key
		errors.destroy_error(err)
	}
	unsafe {
		schema.fields.free()
		s_empty.free()
		for sp in s_unk {
			if sp is MemorySource {
				sp.pairs.free()
			}
		}
		s_unk.free()
		for sp in s_dup {
			if sp is MemorySource {
				sp.pairs.free()
			}
		}
		s_dup.free()
	}
}

fn test_contract_sensitive_redaction_and_empty_policy_rejected() {
	schema := Schema{
		fields:         [
			FieldSpec{
				key:        'api_key'
				value_type: .str_val
				required:   true
				sensitive:  true
			},
		]
		max_violations: 4
	}
	sources := [
		SourceSpec(MemorySource{
			source_name: 'mem'
			pairs:       [
				EntryView{
					key:       'api_key'
					raw_value: 'secret-value-123'
				},
			]
		}),
	]
	mut snap := load_snapshot(sources, schema, LoadOptions{ max_entries: 8 })!
	redacted := snap.format_redacted('[MASKED]')!
	assert redacted == 'api_key=[MASKED]'
	assert !redacted.contains('secret-value-123')
	if redacted.len > 0 {
		unsafe { redacted.free() }
	}

	if empty_res := snap.format_redacted('') {
		if empty_res.len > 0 {
			unsafe { empty_res.free() }
		}
		assert false
	} else {
		assert err.code() == err_invalid_input
		errors.destroy_error(err)
	}
	snap.destroy()
	unsafe {
		schema.fields.free()
		for sp in sources {
			if sp is MemorySource {
				sp.pairs.free()
			}
		}
		sources.free()
	}
}

fn test_file_source_parser_and_limits() {
	path := make_test_temp_path('parser')
	defer {
		os.rm(path) or { unsafe { err.free() } }
		unsafe { path.free() }
	}
	write_test_file(path, '# top comment\r\nhost = "localhost" # trailing comment\r\n[db]\r\nport = 5432\r\ntls = true\r\nempty = ""\r\nesc = "a\\"b\\\\c\\nd\\te\\rf"\r\n')
	mut snap := load_file_parser_snap(path) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert snap.find_string('host') or { '' } == 'localhost'
	assert snap.find_int('db.port') or { 0 } == 5432
	assert snap.find_bool('db.tls') or { false } == true
	assert snap.find_string('db.empty') or { 'x' } == ''
	assert snap.find_string('db.esc') or { '' } == 'a"b\\c\nd\te\rf'
	snap.destroy()
}

fn load_file_parser_snap(path string) !Snapshot {
	fs := FileSource{
		path:        path
		max_bytes:   4096
		max_entries: 16
	}
	schema := Schema{
		fields:         [
			FieldSpec{
				key:        'host'
				value_type: .str_val
				required:   true
				non_empty:  true
			},
			FieldSpec{
				key:        'db.port'
				value_type: .int_val
				required:   true
				has_min:    true
				min_val:    1
				has_max:    true
				max_val:    65535
			},
			FieldSpec{
				key:        'db.tls'
				value_type: .bool_val
				required:   true
			},
			FieldSpec{
				key:        'db.empty'
				value_type: .str_val
				required:   true
			},
			FieldSpec{
				key:        'db.esc'
				value_type: .str_val
				required:   true
			},
		]
		max_violations: 8
	}
	fs_sources := [SourceSpec(fs)]
	defer {
		unsafe {
			fs_sources.free()
			schema.fields.free()
		}
	}
	return load_snapshot(fs_sources, schema, LoadOptions{ max_entries: 16 })
}

fn test_file_source_parser_errors_and_limits() {
	path := make_test_temp_path('parser_err')
	missing_path := make_test_temp_path('nonexistent_cfg')
	tmp_dir := os.temp_dir()
	defer {
		os.rm(path) or { unsafe { err.free() } }
		unsafe {
			path.free()
			missing_path.free()
			tmp_dir.free()
		}
	}
	payload := 'host = "localhost"\nport = 5432\ntls = true\n'
	write_test_file(path, payload)
	fs := FileSource{
		path:        path
		max_bytes:   4096
		max_entries: 16
	}

	// Missing file -> err_missing_source
	if mut bad_raw := (FileSource{
		path:        missing_path
		max_bytes:   1024
		max_entries: 8
	}).read_all()
	{
		bad_raw.destroy()
		assert false
	} else {
		assert err.code() == err_missing_source
		errors.destroy_error(err)
	}

	// NUL byte in path -> err_missing_source
	if mut nul_path_raw := (FileSource{
		path:        'bad\x00.cfg'
		max_bytes:   1024
		max_entries: 8
	}).read_all()
	{
		nul_path_raw.destroy()
		assert false
	} else {
		assert err.code() == err_missing_source
		errors.destroy_error(err)
	}

	// Directory path -> err_missing_source
	if mut dir_raw := (FileSource{
		path:        tmp_dir
		max_bytes:   1024
		max_entries: 8
	}).read_all()
	{
		dir_raw.destroy()
		assert false
	} else {
		assert err.code() == err_missing_source
		errors.destroy_error(err)
	}

	// Exact max_bytes succeeds; max_bytes - 1 -> err_limit_exceeded
	mut exact_raw := (FileSource{
		path:        path
		max_bytes:   payload.len
		max_entries: 8
	}).read_all()!
	assert exact_raw.len() == 3
	exact_raw.destroy()

	// Oversized file -> err_limit_exceeded (7011)
	if mut big_raw := (FileSource{
		path:        path
		max_bytes:   payload.len - 1
		max_entries: 8
	}).read_all()
	{
		big_raw.destroy()
		assert false
	} else {
		assert err.code() == err_limit_exceeded
		errors.destroy_error(err)
	}

	// Embedded NUL byte in file -> err_parse_failed (7002)
	write_test_file(path, 'port = 8080\x00\n')
	if mut nul_raw := fs.read_all() {
		nul_raw.destroy()
		assert false
	} else {
		assert err.code() == err_parse_failed
		errors.destroy_error(err)
	}

	// Restore valid payload for max_entries test
	write_test_file(path, payload)

	// Max entries exceeded -> err_limit_exceeded
	if mut many_raw := (FileSource{
		path:        path
		max_bytes:   4096
		max_entries: 2
	}).read_all()
	{
		many_raw.destroy()
		assert false
	} else {
		assert err.code() == err_limit_exceeded
		errors.destroy_error(err)
	}

	// Malformed syntax cases
	check_bad_file_syntax(fs, path)

	// Duplicate canonical key across section and dotted key -> err_ambiguous_key
	write_test_file(path, 'db.port = 1\n[db]\nport = 2\n')
	if mut r := fs.read_all() {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_ambiguous_key
		errors.destroy_error(err)
	}
}

fn check_bad_file_syntax(fs FileSource, path string) {
	bad_cases := [
		'[unterminated\n',
		'[sec] stray\n',
		'no_equals\n',
		'k =\n',
		'k = "unterminated\n',
		'k = "bad\\q"\n',
		'k = "ok" stray\n',
		'.bad = 1\n',
		'k = 1 2\n',
	]
	for bc in bad_cases {
		write_test_file(path, bc)
		if mut r := fs.read_all() {
			r.destroy()
			assert false
		} else {
			assert err.code() == err_parse_failed
			errors.destroy_error(err)
		}
	}
	unsafe { (&array(&bad_cases)).free() }
}

fn test_env_args_and_custom_sources() {
	os.setenv('TYPES_TEST_HOST', 'env-host', true)
	mut snap := load_env_args_custom_snap() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert snap.find_string('host') or { '' } == 'env-host'
	assert snap.find_int('port') or { 0 } == 8081
	assert snap.find_string('url') or { '' } == 'https://a.example/x=1'
	assert snap.find_bool('debug') or { true } == false
	snap.destroy()
	os.unsetenv('TYPES_TEST_HOST')
}

fn load_env_args_custom_snap() !Snapshot {
	env_mappings := [EnvMapping{
		env_name:   'TYPES_TEST_HOST'
		config_key: 'host'
	}]
	env_src := &EnvSource{
		source_name: 'os-env'
		mappings:    env_mappings
		use_os_env:  true
	}
	args_list := ['--port=8081', '--url=https://a.example/x=1']
	args_src := &ArgsSource{
		source_name: 'cli'
		args:        args_list
	}
	custom_entries := [EntryView{
		key:       'debug'
		raw_value: 'false'
	}]
	custom_src := &CustomSource{
		src_name: 'custom'
		entries:  custom_entries
	}
	schema := Schema{
		fields:         [
			FieldSpec{
				key:        'host'
				value_type: .str_val
				required:   true
			},
			FieldSpec{
				key:        'port'
				value_type: .int_val
				required:   true
			},
			FieldSpec{
				key:        'url'
				value_type: .str_val
				required:   true
			},
			FieldSpec{
				key:        'debug'
				value_type: .bool_val
				required:   true
			},
		]
		max_violations: 8
	}
	custom_sources := [Source(env_src), Source(args_src), Source(custom_src)]
	defer {
		unsafe {
			custom_sources.free()
			schema.fields.free()
			env_mappings.free()
			(&array(&args_list)).free()
			custom_entries.free()
			free(env_src)
			free(args_src)
			free(custom_src)
		}
	}
	return load_from_sources(custom_sources, schema, LoadOptions{ max_entries: 16 })
}

fn test_args_source_errors() {
	// ArgsSource invalid tokens
	bad_arg1 := ['-p=1']
	if mut r := (ArgsSource{
		source_name: 'cli'
		args:        bad_arg1
	}).read_all()
	{
		r.destroy()
		assert false
	} else {
		assert err.code() == err_parse_failed
		errors.destroy_error(err)
	}
	unsafe { (&array(&bad_arg1)).free() }
	bad_arg2 := ['--a=1', '--a=2']
	if mut r := (ArgsSource{
		source_name: 'cli'
		args:        bad_arg2
	}).read_all()
	{
		r.destroy()
		assert false
	} else {
		assert err.code() == err_ambiguous_key
		errors.destroy_error(err)
	}
	unsafe { (&array(&bad_arg2)).free() }
}

fn assert_invalid_schema(sc Schema) {
	if _ := sc.validate() {
		assert false
	} else {
		assert err.code() == err_invalid_schema
		errors.destroy_error(err)
	}
	unsafe { sc.fields.free() }
}

fn test_schema_validation_and_strict_scalars() {
	// Invalid schemas
	assert_invalid_schema(Schema{
		fields:         []
		max_violations: 0
	})
	assert_invalid_schema(Schema{
		fields:         [FieldSpec{
			key:        'a'
			value_type: .unset
		}]
		max_violations: 4
	})
	assert_invalid_schema(Schema{
		fields:         [FieldSpec{
			key:        ''
			value_type: .str_val
		}]
		max_violations: 4
	})
	assert_invalid_schema(Schema{
		fields:         [
			FieldSpec{
				key:        'a'
				value_type: .int_val
				has_min:    true
				min_val:    10
				has_max:    true
				max_val:    5
			},
		]
		max_violations: 4
	})
	assert_invalid_schema(Schema{
		fields:         [
			FieldSpec{
				key:        'a'
				value_type: .str_val
			},
			FieldSpec{
				key:        'a'
				value_type: .int_val
			},
		]
		max_violations: 4
	})

	// i64 boundaries
	assert parse_strict_i64('9223372036854775807')! == max_i64
	assert parse_strict_i64('-9223372036854775808')! == min_i64
	assert parse_strict_i64('+42')! == 42
	bad_nums := ['9223372036854775808', '-9223372036854775809', ' 1', '1 ', '', '-', '12a']
	for bad_num in bad_nums {
		if _ := parse_strict_i64(bad_num) {
			assert false
		} else {
			assert err.code() == err_type_mismatch
			errors.destroy_error(err)
		}
	}
	bad_bools := ['TRUE', '1', 'yes', '']
	for bad_bool in bad_bools {
		if _ := parse_strict_bool(bad_bool) {
			assert false
		} else {
			assert err.code() == err_type_mismatch
			errors.destroy_error(err)
		}
	}
	unsafe {
		(&array(&bad_nums)).free()
		(&array(&bad_bools)).free()
	}

	// validate_entries truncation & safe messages (no secret value echoed)
	sc2 := Schema{
		fields:         [
			FieldSpec{
				key:        'secret_num'
				value_type: .int_val
				required:   true
				sensitive:  true
			},
			FieldSpec{
				key:        'req_missing'
				value_type: .str_val
				required:   true
			},
		]
		max_violations: 1
	}
	entries := [EntryView{
		key:       'secret_num'
		raw_value: 'super-secret-bad-int'
	}]
	mut rep := validate_entries(entries, sc2)!
	assert !rep.is_valid()
	assert rep.is_truncated()
	assert rep.len() == 1
	v0 := rep.at(0) or {
		assert false
		return
	}
	assert v0.code == err_type_mismatch
	assert !v0.message.contains('super-secret-bad-int')
	rep.destroy()
	unsafe {
		sc2.fields.free()
		entries.free()
	}
}

fn test_snapshot_getters_and_clone() {
	schema := Schema{
		fields:         [
			FieldSpec{
				key:        'name'
				value_type: .str_val
				required:   true
			},
			FieldSpec{
				key:        'count'
				value_type: .int_val
				required:   true
			},
		]
		allow_unknown:  true
		max_violations: 8
	}
	sources := [
		SourceSpec(MemorySource{
			source_name: 'mem'
			pairs:       [
				EntryView{
					key:       'name'
					raw_value: 'svc'
				},
				EntryView{
					key:       'count'
					raw_value: '-7'
				},
				EntryView{
					key:       'extra'
					raw_value: 'ok'
				},
			]
		}),
	]
	mut snap := load_snapshot(sources, schema, LoadOptions{ max_entries: 8 })!
	mut cloned := snap.clone()
	snap.destroy()
	snap.destroy() // idempotent
	assert cloned.len() == 3
	assert cloned.has('extra')
	assert cloned.find_string('extra') or { '' } == 'ok'
	assert cloned.find_int('count') or { 0 } == -7
	if _ := cloned.get_int('name') {
		assert false
	} else {
		assert err.code() == err_type_mismatch
		errors.destroy_error(err)
	}
	if _ := cloned.get_string('absent') {
		assert false
	} else {
		assert err.code() == err_missing_key
		errors.destroy_error(err)
	}
	txt := cloned.format_redacted('***')!
	assert txt == 'count=-7\nextra=***\nname=svc'
	if txt.len > 0 {
		unsafe { txt.free() }
	}
	cloned.destroy()
	unsafe {
		schema.fields.free()
		for sp in sources {
			if sp is MemorySource {
				sp.pairs.free()
			}
		}
		sources.free()
	}
}

fn test_snapshot_redacts_unknown_keys_but_preserves_their_values() {
	sources := [
		SourceSpec(MemorySource{
			source_name: 'mem'
			pairs:       [
				EntryView{
					key:       'unlisted_token'
					raw_value: 'private-token'
				},
			]
		}),
	]
	defer {
		for sp in sources {
			if sp is MemorySource {
				unsafe { sp.pairs.free() }
			}
		}
		unsafe { sources.free() }
	}
	mut snap := load_snapshot(sources, Schema{ allow_unknown: true, max_violations: 8 },
		LoadOptions{ max_entries: 8 })!
	defer {
		snap.destroy()
	}
	value := snap.get_string('unlisted_token')!
	assert value == 'private-token'
	redacted := snap.format_redacted('[MASKED]')!
	defer {
		unsafe { redacted.free() }
	}
	assert redacted == 'unlisted_token=[MASKED]'
}

fn test_watcher_atomicity_and_cancellation() {
	path := make_test_temp_path('watcher')
	defer {
		os.rm(path) or { unsafe { err.free() } }
		unsafe { path.free() }
	}
	write_test_file(path, 'port = 8080\n')
	w_sources := [
		SourceSpec(FileSource{
			path:        path
			max_bytes:   4096
			max_entries: 16
		}),
	]
	w_schema := Schema{
		fields:         [FieldSpec{
			key:        'port'
			value_type: .int_val
			required:   true
		}]
		max_violations: 8
	}
	mut w := open_watcher(w_sources, w_schema, LoadOptions{ max_entries: 16 })!

	mut bg := context.background()

	// Reload with identical value -> version stays 1
	mut same_snap := w.reload(bg)!
	assert same_snap.version() == 1
	assert same_snap.get_int('port')! == 8080
	same_snap.destroy()

	// Modify file to invalid int -> reload fails (7005) and preserves v1
	write_test_file(path, 'port = not-an-int\n')
	if mut bad := w.reload(bg) {
		bad.destroy()
		assert false
	} else {
		assert err.code() == err_type_mismatch
		errors.destroy_error(err)
	}
	mut preserved := w.snapshot()!
	assert preserved.version() == 1
	assert preserved.get_int('port')! == 8080
	assert preserved.origin_of('port') or { '' } == path
	preserved.destroy()

	// Canceled context -> propagates 5001 and preserves v1
	write_test_file(path, 'port = 9090\n')
	mut cctx, mut cancel := context.with_cancel(mut bg, context.ContextOptions{
		max_callbacks: 2
		max_children:  2
	})!
	cancel.cancel()
	if mut cs := w.reload(cctx) {
		cs.destroy()
		assert false
	} else {
		assert err.code() == context.err_canceled
		errors.destroy_error(err)
	}
	cctx.destroy()
	cancel.close()

	// Valid reload with changed value -> version becomes 2
	mut v2 := w.reload(bg)!
	assert v2.version() == 2
	assert v2.get_int('port')! == 9090
	v2.destroy()

	// wait_change with non-positive poll_interval -> err_invalid_input
	if mut wc := w.wait_change(bg, 0) {
		wc.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_input
		errors.destroy_error(err)
	}

	// Close watcher -> snapshot and reload fail with err_closed
	w.close()
	if mut s_closed := w.snapshot() {
		s_closed.destroy()
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
	if mut r_closed := w.reload(bg) {
		r_closed.destroy()
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
	w.destroy()
	w.destroy() // idempotent
	bg.destroy()
	unsafe {
		w_sources.free()
		w_schema.fields.free()
	}
	_ = time.millisecond
}

fn reload_worker(w_ptr &Watcher, iters int) {
	mut bg := context.background()
	mut prev_ver := u64(1)
	mut w := unsafe { *w_ptr }
	for _ in 0 .. iters {
		if mut snap := w.reload(bg) {
			ver := snap.version()
			assert ver >= prev_ver
			prev_ver = ver
			snap.destroy()
		} else {
			errors.destroy_error(err)
		}
		time.sleep(1 * time.millisecond)
	}
	bg.destroy()
}

fn snapshot_worker(w &Watcher, iters int) {
	mut prev_ver := u64(1)
	for _ in 0 .. iters {
		if mut snap := w.snapshot() {
			ver := snap.version()
			assert ver >= prev_ver
			prev_ver = ver
			snap.destroy()
		} else {
			errors.destroy_error(err)
		}
		time.sleep(1 * time.millisecond)
	}
}

fn writer_worker(path string, stage_path string, updates int) {
	payloads := [
		'port = 8081\n',
		'port = 8082\n',
		'port = 8083\n',
		'port = 8084\n',
		'port = 8085\n',
	]
	for i in 0 .. updates {
		write_test_file(stage_path, payloads[i % payloads.len])
		$if windows {
			os.rename(stage_path, path) or {
				msg := err.msg()
				unsafe {
					err.free()
					msg.free()
				}
			}
		} $else {
			unsafe {
				C.rename(&char(stage_path.str), &char(path.str))
			}
		}
		time.sleep(2 * time.millisecond)
	}
	unsafe { (&array(&payloads)).free() }
}

fn test_watcher_concurrent_reload_and_snapshot() {
	path := make_test_temp_path('watcher_conc')
	stage_path := make_test_temp_path('watcher_stage')
	defer {
		if os.exists(path) {
			os.rm(path) or {
				msg := err.msg()
				unsafe {
					err.free()
					msg.free()
				}
			}
		}
		if os.exists(stage_path) {
			os.rm(stage_path) or {
				msg := err.msg()
				unsafe {
					err.free()
					msg.free()
				}
			}
		}
		unsafe {
			path.free()
			stage_path.free()
		}
	}
	write_test_file(path, 'port = 8080\n')
	w_sources := [
		SourceSpec(FileSource{
			path:        path
			max_bytes:   4096
			max_entries: 16
		}),
	]
	w_schema := Schema{
		fields:         [FieldSpec{
			key:        'port'
			value_type: .int_val
			required:   true
		}]
		max_violations: 8
	}
	defer {
		unsafe {
			w_sources.free()
			w_schema.fields.free()
		}
	}
	mut w_ptr := unsafe { &Watcher(vcalloc(int(sizeof(Watcher)))) }
	assert w_ptr != unsafe { nil }
	defer {
		w_ptr.destroy()
		unsafe { free(w_ptr) }
	}
	unsafe {
		*w_ptr = open_watcher(w_sources, w_schema, LoadOptions{ max_entries: 16 })!
	}
	mut t_write := spawn writer_worker(path, stage_path, 10)
	mut t_rel1 := spawn reload_worker(w_ptr, 20)
	mut t_rel2 := spawn reload_worker(w_ptr, 20)
	mut t_snap := spawn snapshot_worker(w_ptr, 25)
	t_write.wait()
	t_rel1.wait()
	t_rel2.wait()
	t_snap.wait()
	mut final_snap := w_ptr.snapshot()!
	assert final_snap.version() >= 1
	final_snap.destroy()
	w_ptr.close()
}

fn test_watcher_wait_change_polls_until_deadline_and_detects_update() {
	path := make_test_temp_path('watcher_wait_change')
	defer {
		if os.exists(path) {
			os.rm(path) or {
				msg := err.msg()
				unsafe {
					err.free()
					msg.free()
				}
			}
		}
		unsafe { path.free() }
	}
	write_test_file(path, 'port = 8080\n')
	w_sources := [
		SourceSpec(FileSource{
			path:        path
			max_bytes:   4096
			max_entries: 16
		}),
	]
	w_schema := Schema{
		fields:         [
			FieldSpec{
				key:        'port'
				value_type: .int_val
				required:   true
			},
		]
		allow_unknown:  false
		max_violations: 4
	}
	mut w := open_watcher(w_sources, w_schema, LoadOptions{ max_entries: 16 })!
	defer {
		w.destroy()
		unsafe {
			w_sources.free()
			w_schema.fields.free()
		}
	}

	// Unchanged file must keep polling until context deadline (5002), never returning an unchanged snapshot.
	mut bg := context.background()
	mut t_ctx, mut cancel := context.with_timeout(mut bg, 25 * time.millisecond, context.ContextOptions{
		max_callbacks: 2
		max_children:  2
	})!
	if mut unchanged := w.wait_change(&t_ctx, 5 * time.millisecond) {
		unchanged.destroy()
		t_ctx.destroy()
		cancel.close()
		assert false, 'wait_change returned an unchanged snapshot instead of waiting for deadline'
	} else {
		assert err.code() == context.err_deadline_exceeded
		unsafe { err.free() }
	}
	t_ctx.destroy()
	cancel.close()

	// File update must be detected and returned with incremented version.
	write_test_file(path, 'port = 9090\n')
	mut updated := w.wait_change(&bg, 5 * time.millisecond)!
	assert updated.version() == 2
	assert updated.get_int('port')! == 9090
	updated.destroy()

	// Invalid file during wait_change must fail while preserving the last valid snapshot.
	write_test_file(path, 'port = not_an_int\n')
	if mut bad := w.wait_change(&bg, 5 * time.millisecond) {
		bad.destroy()
		assert false
	} else {
		assert err.code() == err_type_mismatch
		unsafe { err.free() }
	}
	mut preserved := w.snapshot()!
	assert preserved.version() == 2
	assert preserved.get_int('port')! == 9090
	preserved.destroy()

	// Closed watcher must fail wait_change with err_closed.
	w.close()
	if mut closed_snap := w.wait_change(&bg, 5 * time.millisecond) {
		closed_snap.destroy()
		assert false
	} else {
		assert err.code() == err_closed
		unsafe { err.free() }
	}
}

fn test_field_spec_helper_constructors() {
	schema := Schema{
		fields:         [
			string_field('host', true, true),
			secret_string_field('token', true),
			int_field('workers', true),
			int_range_field('port', 1, 65535, true),
			bool_field('tls', true),
		]
		allow_unknown:  false
		max_violations: 8
	}
	sources := [
		SourceSpec(MemorySource{
			source_name: 'mem'
			pairs:       [
				EntryView{
					key:       'host'
					raw_value: 'localhost'
				},
				EntryView{
					key:       'token'
					raw_value: 'top-secret'
				},
				EntryView{
					key:       'workers'
					raw_value: '4'
				},
				EntryView{
					key:       'port'
					raw_value: '8080'
				},
				EntryView{
					key:       'tls'
					raw_value: 'true'
				},
			]
		}),
	]
	mut snap := load_snapshot(sources, schema, LoadOptions{ max_entries: 16 })!
	assert snap.find_string('host') or { '' } == 'localhost'
	assert snap.find_int('workers') or { 0 } == 4
	assert snap.find_int('port') or { 0 } == 8080
	assert snap.find_bool('tls') or { false } == true
	red := snap.format_redacted('[MASKED]')!
	assert !red.contains('top-secret')
	assert red.contains('token=[MASKED]')
	if red.len > 0 {
		unsafe { red.free() }
	}
	snap.destroy()
	unsafe {
		schema.fields.free()
		for sp in sources {
			if sp is MemorySource {
				sp.pairs.free()
			}
		}
		sources.free()
	}

	bad_schema := Schema{
		fields:         [int_range_field('port', 100, 10, true)]
		max_violations: 4
	}
	if _ := bad_schema.validate() {
		assert false
	} else {
		assert err.code() == err_invalid_schema
		errors.destroy_error(err)
	}
	unsafe { bad_schema.fields.free() }
}

fn alloc_test_key(prefix string, idx int) string {
	mut num_buf := [32]u8{}
	n_len := format_i64_buf(i64(idx), mut num_buf)
	total := prefix.len + n_len
	unsafe {
		mut p := malloc_noscan(total + 1)
		if prefix != '' {
			vmemcpy(p, prefix.str, prefix.len)
		}
		vmemcpy(p + prefix.len, &num_buf[0], n_len)
		p[total] = 0
		return tos(p, total)
	}
}

fn test_key_index_collisions_wraparound_and_bounds() {
	assert key_index_cap(0)! == 0
	assert key_index_cap(1)! == 16
	assert key_index_cap(8)! == 16
	assert key_index_cap(9)! == 32
	assert key_index_cap(key_index_max_cap / 2)! == key_index_max_cap
	if _ := key_index_cap((key_index_max_cap / 2) + 1) {
		assert false
	} else {
		assert err.code() == err_limit_exceeded
		errors.destroy_error(err)
	}

	// Force all keys to collide at the last bucket so linear probing wraps around to 0.
	n := 24
	mut entries := []Entry{cap: n}
	defer {
		destroy_entries(mut entries)
	}
	mut idx := new_key_index(n)!
	defer {
		idx.destroy()
	}
	assert idx.slots.len == 64
	forced_hash := u64(idx.slots.len - 1)
	for i in 0 .. n {
		k := alloc_test_key('coll_', i)
		entries << Entry{
			k:   k
			val: own_str('v')
			org: own_str('o')
			knd: .memory
		}
		idx.put_new_hash(forced_hash, i)!
	}
	for i in 0 .. n {
		assert idx.find_entry_hashed(entries, entries[i].k, forced_hash) == i
	}
	assert idx.find_entry_hashed(entries, 'coll_missing', forced_hash) == -1
	// Ensure fail-closed put_new_hash on destroyed/empty index and idempotent destroy.
	idx.destroy()
	idx.destroy()
	if _ := idx.put_new_hash(forced_hash, 0) {
		assert false
	} else {
		assert err.code() == err_limit_exceeded
		errors.destroy_error(err)
	}
}

fn test_fnv1a_section_key_and_span_parity() {
	// Streaming section/span hashing must match fnv1a_str of the joined canonical key bit-for-bit.
	assert fnv1a_section_key('', '  alpha.beta  ', 2, 12) == fnv1a_str('alpha.beta')
	assert fnv1a_section_key('db', '  port = 5432', 2, 6) == fnv1a_str('db.port')
	assert fnv1a_section_key('a.b', 'c.d=1', 0, 3) == fnv1a_str('a.b.c.d')
	assert fnv1a_span('--service.port=8080', 2, 14) == fnv1a_str('service.port')
}

fn test_key_index_dynamic_growth_rehashes_all_entries() {
	n := 70
	mut entries := []Entry{cap: n}
	defer {
		destroy_entries(mut entries)
	}
	mut idx := KeyIndex{}
	defer {
		idx.destroy()
	}
	for i in 0 .. n {
		k := alloc_test_key('grow_', i)
		h := fnv1a_str(k)
		assert idx.find_entry_hashed(entries, k, h) == -1
		idx.ensure_entries(entries, entries.len + 1)!
		new_i := entries.len
		entries << Entry{
			k:   k
			val: own_str('x')
			org: own_str('src')
			knd: .memory
		}
		idx.put_new_hash(h, new_i)!
	}
	assert idx.count == n
	assert idx.slots.len == 256
	for i in 0 .. n {
		assert idx.find_entry(entries, entries[i].k) == i
	}
	assert idx.find_entry(entries, 'grow_999') == -1
}

fn test_load_snapshot_multi_source_scale_2k() {
	// Deterministic 2k-key multi-source scale test verifying expected-linear load and O(N log N) sort.
	n := 2000
	q1 := n / 4
	q3 := (3 * n) / 4
	mut keys := []string{cap: n}
	mut vals_a := []string{cap: n}
	mut vals_b := []string{cap: n}
	mut fields := []FieldSpec{cap: n}
	mut pairs_a := []EntryView{cap: q3}
	mut pairs_b := []EntryView{cap: n - q1}
	defer {
		for i in 0 .. keys.len {
			if keys[i].len > 0 {
				unsafe { keys[i].free() }
			}
		}
		for i in 0 .. vals_a.len {
			if vals_a[i].len > 0 {
				unsafe { vals_a[i].free() }
			}
		}
		for i in 0 .. vals_b.len {
			if vals_b[i].len > 0 {
				unsafe { vals_b[i].free() }
			}
		}
		unsafe {
			(&array(&keys)).free()
			(&array(&vals_a)).free()
			(&array(&vals_b)).free()
			fields.free()
			pairs_a.free()
			pairs_b.free()
		}
	}
	for i in 0 .. n {
		id := (i * 997 + 17) % n
		k := alloc_test_key('scale.k_', id + 10000)
		va := alloc_test_key('', id)
		vb := alloc_test_key('', id + 5000)
		keys << k
		vals_a << va
		vals_b << vb
		if i == 0 {
			fields << secret_string_field(k, true)
		} else {
			fields << int_field(k, true)
		}
		if i < q3 {
			pairs_a << EntryView{
				key:       k
				raw_value: va
				origin:    'a'
			}
		}
		if i >= q1 {
			pairs_b << EntryView{
				key:       k
				raw_value: vb
				origin:    'b'
			}
		}
	}
	specs := [
		SourceSpec(MemorySource{
			source_name: 'a'
			pairs:       pairs_a
		}),
		SourceSpec(MemorySource{
			source_name: 'b'
			pairs:       pairs_b
		}),
	]
	defer {
		unsafe { specs.free() }
	}
	schema := Schema{
		fields:         fields
		allow_unknown:  false
		max_violations: 8
	}
	mut snap := load_snapshot(specs, schema, LoadOptions{ max_entries: n })!
	defer {
		snap.destroy()
	}
	assert snap.len() == n
	assert snap.origin_of(keys[0]) or { '' } == 'a'
	assert snap.origin_of(keys[q1]) or { '' } == 'b'
	assert snap.origin_of(keys[n - 1]) or { '' } == 'b'
	assert snap.get_int(keys[q1])! == i64(((q1 * 997 + 17) % n) + 5000)
	red := snap.format_redacted('[MASKED]')!
	defer {
		if red.len > 0 {
			unsafe { red.free() }
		}
	}
	assert red.contains('[MASKED]')
}

fn test_sort_resolved_values_boundaries_and_stability() {
	sizes := [0, 1, 2, 15, 16, 17, 31, 32, 33, 64, 65, 100]
	defer {
		unsafe { sizes.free() }
	}
	for sz in sizes {
		mut items := []ResolvedValue{cap: sz}
		// Reverse order with paired equal keys (i / 2) to verify strict stability.
		for i := sz - 1; i >= 0; i-- {
			items << ResolvedValue{
				key:        alloc_test_key('k_', (i / 2) + 1000)
				value_type: .int_val
				int_val:    i64(sz - 1 - i)
				origin:     own_str('o')
				kind:       .memory
			}
		}
		sort_resolved_values(mut items)
		assert items.len == sz
		for i := 1; i < items.len; i++ {
			assert items[i - 1].key <= items[i].key
			if items[i - 1].key == items[i].key {
				// Earlier insertion index (smaller int_val) must stay first.
				assert items[i - 1].int_val < items[i].int_val
			}
		}
		destroy_resolved_values(mut items)
	}
}
