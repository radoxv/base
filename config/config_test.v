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

fn test_diff_snapshots_validation_and_error_atomicity() {
	// Zero-value DiffOptions fails closed.
	if _ := (DiffOptions{}).validate() {
		assert false
	} else {
		assert err.code() == err_invalid_input
		errors.destroy_error(err)
	}
	if _ := (DiffOptions{
		redaction_replacement: '[MASKED]'
		max_changes:           0
	}).validate() {
		assert false
	} else {
		assert err.code() == err_invalid_input
		errors.destroy_error(err)
	}

	schema := Schema{
		fields:         [
			int_field('a', false),
			int_field('b', false),
			int_field('c', false),
		]
		max_violations: 8
	}
	s_a := [
		SourceSpec(MemorySource{
			source_name: 'a'
			pairs:       [
				EntryView{
					key:       'a'
					raw_value: '1'
				},
				EntryView{
					key:       'b'
					raw_value: '2'
				},
			]
		}),
	]
	s_b := [
		SourceSpec(MemorySource{
			source_name: 'b'
			pairs:       [
				EntryView{
					key:       'a'
					raw_value: '10'
				},
				EntryView{
					key:       'c'
					raw_value: '3'
				},
			]
		}),
	]
	mut snap_a := load_snapshot(s_a, schema, LoadOptions{ max_entries: 8 })!
	mut snap_b := load_snapshot(s_b, schema, LoadOptions{ max_entries: 8 })!
	defer {
		snap_a.destroy()
		snap_b.destroy()
		unsafe {
			schema.fields.free()
			for sp in s_a {
				if sp is MemorySource {
					sp.pairs.free()
				}
			}
			for sp in s_b {
				if sp is MemorySource {
					sp.pairs.free()
				}
			}
			s_a.free()
			s_b.free()
		}
	}

	good_opts := DiffOptions{
		redaction_replacement: '[MASKED]'
		max_changes:           16
	}
	uninit := Snapshot{}
	// Zero-value / uninitialized snapshots fail closed on either side or nil.
	if mut d := diff_snapshots(&uninit, &snap_b, good_opts) {
		d.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_input
		errors.destroy_error(err)
	}
	if mut d := diff_snapshots(&snap_a, &uninit, good_opts) {
		d.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_input
		errors.destroy_error(err)
	}
	if mut d := diff_snapshots(unsafe { nil }, &snap_b, good_opts) {
		d.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_input
		errors.destroy_error(err)
	}

	// Exceeding max_changes fails closed with err_limit_exceeded and 0 leaks (partial DiffBuilder cleaned up).
	if mut d := diff_snapshots(&snap_a, &snap_b, DiffOptions{
		redaction_replacement: '[MASKED]'
		max_changes:           2
	}) {
		d.destroy()
		assert false
	} else {
		assert err.code() == err_limit_exceeded
		errors.destroy_error(err)
	}

	// Malformed internal snapshot with .unset value_type fails closed atomically across all 4 branches:
	// main-loop b, main-loop a, unmatched tail b, and unmatched tail a.
	mut bad_b_vals := []ResolvedValue{cap: 2}
	bad_b_vals << ResolvedValue{
		key:        own_str('a')
		value_type: .int_val
		int_val:    99
		origin:     own_str('m')
		kind:       .memory
	}
	bad_b_vals << ResolvedValue{
		key:        own_str('b')
		value_type: .unset
		origin:     own_str('m')
		kind:       .memory
	}
	mut malformed_main := Snapshot{
		ver:    1
		values: bad_b_vals
	}
	defer {
		malformed_main.destroy()
	}
	if mut d := diff_snapshots(&snap_a, &malformed_main, good_opts) {
		d.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_input
		errors.destroy_error(err)
	}
	if mut d := diff_snapshots(&malformed_main, &snap_a, good_opts) {
		d.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_input
		errors.destroy_error(err)
	}

	mut bad_tail_vals := []ResolvedValue{cap: 2}
	bad_tail_vals << ResolvedValue{
		key:        own_str('a')
		value_type: .int_val
		int_val:    99
		origin:     own_str('m')
		kind:       .memory
	}
	bad_tail_vals << ResolvedValue{
		key:        own_str('zzz_tail')
		value_type: .unset
		origin:     own_str('m')
		kind:       .memory
	}
	mut malformed_tail := Snapshot{
		ver:    1
		values: bad_tail_vals
	}
	defer {
		malformed_tail.destroy()
	}
	if mut d := diff_snapshots(&snap_a, &malformed_tail, good_opts) {
		d.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_input
		errors.destroy_error(err)
	}
	if mut d := diff_snapshots(&malformed_tail, &snap_a, good_opts) {
		d.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_input
		errors.destroy_error(err)
	}
}

fn test_diff_snapshots_exact_max_changes_and_prefix_utf8_keys() {
	// 1. Exact max_changes boundary (>16, non-power-of-2: 20 changes) + max_changes == max_int.
	n := 20
	mut keys := []string{cap: n}
	mut vals := []string{cap: n}
	mut fields := []FieldSpec{cap: n}
	mut pairs_b := []EntryView{cap: n}
	defer {
		for i := 0; i < keys.len; i++ {
			unsafe { keys[i].free() }
		}
		for i := 0; i < vals.len; i++ {
			unsafe { vals[i].free() }
		}
		unsafe {
			(&array(&keys)).free()
			(&array(&vals)).free()
			fields.free()
			pairs_b.free()
		}
	}
	for i := 0; i < n; i++ {
		k := alloc_test_key('bnd_', 100 + i)
		v := alloc_test_key('', i + 1)
		keys << k
		vals << v
		fields << int_field(k, false)
		pairs_b << EntryView{
			key:       k
			raw_value: v
			origin:    'b'
		}
	}
	s_empty := [SourceSpec(MemorySource{
		source_name: 'a'
		pairs:       []
	})]
	s_full := [SourceSpec(MemorySource{
		source_name: 'b'
		pairs:       pairs_b
	})]
	defer {
		unsafe {
			s_empty.free()
			s_full.free()
		}
	}
	sch := Schema{
		fields:         fields
		max_violations: 8
	}
	mut snap_empty := load_snapshot(s_empty, sch, LoadOptions{ max_entries: 32 })!
	mut snap_full := load_snapshot(s_full, sch, LoadOptions{ max_entries: 32 })!
	defer {
		snap_empty.destroy()
		snap_full.destroy()
	}

	// Exact fit (20 == 20) must succeed and exercise growth clamping to eff_limit.
	mut exact_d := diff_snapshots(&snap_empty, &snap_full, DiffOptions{
		redaction_replacement: '[MASKED]'
		max_changes:           20
	})!
	assert exact_d.len() == 20 && exact_d.added_count() == 20
	exact_d.destroy()

	// N-1 (19 < 20) must fail closed with err_limit_exceeded and 0 leaks.
	if mut d := diff_snapshots(&snap_empty, &snap_full, DiffOptions{
		redaction_replacement: '[MASKED]'
		max_changes:           19
	}) {
		d.destroy()
		assert false
	} else {
		assert err.code() == err_limit_exceeded
		errors.destroy_error(err)
	}

	// max_changes == max_int must not overflow entry capacity math.
	mut huge_cap_d := diff_snapshots(&snap_empty, &snap_full, DiffOptions{
		redaction_replacement: '[MASKED]'
		max_changes:           max_int
	})!
	assert huge_cap_d.len() == 20
	huge_cap_d.destroy()

	// 2. Prefix, mixed-length, and high-bit UTF-8 (>= 0x80) keys + caller-owned replacement freed early.
	pfx_fields := [
		string_field('a', false, false),
		string_field('a.b', false, false),
		string_field('aa', false, false),
		string_field('ab', false, false),
		string_field('db', false, false),
		string_field('db.host', false, false),
		string_field('db_host', false, false),
		secret_string_field('é', false),
		string_field('éz', false, false),
	]
	pfx_a := [
		SourceSpec(MemorySource{
			source_name: 'a'
			pairs:       [
				EntryView{
					key:       'a'
					raw_value: '1'
				},
				EntryView{
					key:       'a.b'
					raw_value: 'same'
				},
				EntryView{
					key:       'db'
					raw_value: 'old'
				},
				EntryView{
					key:       'db_host'
					raw_value: 'h1'
				},
				EntryView{
					key:       'é'
					raw_value: 'RAW_UTF8_OLD'
				},
			]
		}),
	]
	pfx_b := [
		SourceSpec(MemorySource{
			source_name: 'b'
			pairs:       [
				EntryView{
					key:       'a.b'
					raw_value: 'same'
				},
				EntryView{
					key:       'aa'
					raw_value: '2'
				},
				EntryView{
					key:       'ab'
					raw_value: '3'
				},
				EntryView{
					key:       'db'
					raw_value: 'new'
				},
				EntryView{
					key:       'db.host'
					raw_value: 'h0'
				},
				EntryView{
					key:       'é'
					raw_value: 'RAW_UTF8_NEW'
				},
				EntryView{
					key:       'éz'
					raw_value: 'z1'
				},
			]
		}),
	]
	mut pa := load_snapshot(pfx_a, Schema{
		fields:         pfx_fields
		max_violations: 8
	}, LoadOptions{ max_entries: 16 })!
	mut pb := load_snapshot(pfx_b, Schema{
		fields:         pfx_fields
		max_violations: 8
	}, LoadOptions{ max_entries: 16 })!
	defer {
		pa.destroy()
		pb.destroy()
		unsafe {
			pfx_fields.free()
			for sp in pfx_a {
				if sp is MemorySource {
					sp.pairs.free()
				}
			}
			for sp in pfx_b {
				if sp is MemorySource {
					sp.pairs.free()
				}
			}
			pfx_a.free()
			pfx_b.free()
		}
	}

	mut owned_repl := own_str('[OWNED_MASK]')
	mut pfx_diff := diff_snapshots(&pa, &pb, DiffOptions{
		redaction_replacement: owned_repl
		max_changes:           16
	})!
	// Free caller's replacement string immediately to prove SnapshotDiff owns its copy.
	unsafe { owned_repl.free() }
	defer {
		pfx_diff.destroy()
	}

	// Expected strict byte-lexicographic order:
	// a (-), aa (+), ab (+), db (~), db.host (+), db_host (-), é (~, sensitive), éz (+)
	want_keys := ['a', 'aa', 'ab', 'db', 'db.host', 'db_host', 'é', 'éz']!
	assert pfx_diff.len() == want_keys.len
	for idx := 0; idx < want_keys.len; idx++ {
		ev := pfx_diff.at(idx) or {
			assert false
			return
		}
		assert ev.key == want_keys[idx]
		found := pfx_diff.find(want_keys[idx]) or {
			assert false
			return
		}
		assert found.key == ev.key && found.kind == ev.kind
	}
	ev_u := pfx_diff.find('é') or {
		assert false
		return
	}
	assert ev_u.sensitive && ev_u.old_value == '[OWNED_MASK]' && ev_u.new_value == '[OWNED_MASK]'
	if _ := pfx_diff.find('a.b') {
		assert false
	}
}

fn test_diff_snapshots_mixed_types_redaction_and_lifecycle() {
	schema_a := Schema{
		fields:         [
			secret_string_field('api_key', true),
			bool_field('flag', true),
			string_field('flip_to_plain', false, false),
			string_field('flip_to_secret', false, false),
			int_field('max_v', true),
			int_field('min_v', true),
			string_field('removed_plain', false, false),
			secret_string_field('removed_secret', false),
			string_field('same_plain', true, false),
			secret_string_field('same_secret', true),
			int_field('type_shift', true),
		]
		allow_unknown:  true
		max_violations: 16
	}
	// Flip sensitivity on flip_to_plain (true in A -> false in B) and flip_to_secret (false -> true).
	mut fields_a := schema_a.fields.clone()
	fields_a[2] = FieldSpec{
		key:        'flip_to_plain'
		value_type: .str_val
		sensitive:  true
	}
	sch_a := Schema{
		fields:         fields_a
		allow_unknown:  true
		max_violations: 16
	}
	schema_b := Schema{
		fields:         [
			string_field('added_empty', false, false),
			secret_string_field('added_secret', false),
			secret_string_field('api_key', true),
			bool_field('flag', true),
			string_field('flip_to_plain', false, false),
			secret_string_field('flip_to_secret', false),
			int_field('max_v', true),
			int_field('min_v', true),
			string_field('same_plain', true, false),
			secret_string_field('same_secret', true),
			string_field('type_shift', true, true),
		]
		allow_unknown:  true
		max_violations: 16
	}
	s_a := [
		SourceSpec(MemorySource{
			source_name: 'a'
			pairs:       [
				EntryView{
					key:       'api_key'
					raw_value: 'RAW_SECRET_OLD'
				},
				EntryView{
					key:       'flag'
					raw_value: 'true'
				},
				EntryView{
					key:       'flip_to_plain'
					raw_value: 'RAW_SECRET_WAS_SENS'
				},
				EntryView{
					key:       'flip_to_secret'
					raw_value: 'RAW_PLAIN_NOW_SENS'
				},
				EntryView{
					key:       'max_v'
					raw_value: '0'
				},
				EntryView{
					key:       'min_v'
					raw_value: '-9223372036854775808'
				},
				EntryView{
					key:       'removed_plain'
					raw_value: 'bye'
				},
				EntryView{
					key:       'removed_secret'
					raw_value: 'RAW_SECRET_GONE'
				},
				EntryView{
					key:       'same_plain'
					raw_value: ''
				},
				EntryView{
					key:       'same_secret'
					raw_value: 'RAW_SECRET_SAME'
				},
				EntryView{
					key:       'type_shift'
					raw_value: '42'
				},
				EntryView{
					key:       'unk_key'
					raw_value: 'RAW_UNK_OLD'
				},
			]
		}),
	]
	s_b := [
		SourceSpec(MemorySource{
			source_name: 'b'
			pairs:       [
				EntryView{
					key:       'added_empty'
					raw_value: ''
				},
				EntryView{
					key:       'added_secret'
					raw_value: 'RAW_SECRET_ADDED'
				},
				EntryView{
					key:       'api_key'
					raw_value: 'RAW_SECRET_NEW'
				},
				EntryView{
					key:       'flag'
					raw_value: 'false'
				},
				EntryView{
					key:       'flip_to_plain'
					raw_value: 'plain_now'
				},
				EntryView{
					key:       'flip_to_secret'
					raw_value: 'RAW_SECRET_NOW'
				},
				EntryView{
					key:       'max_v'
					raw_value: '9223372036854775807'
				},
				EntryView{
					key:       'min_v'
					raw_value: '-1'
				},
				EntryView{
					key:       'same_plain'
					raw_value: ''
				},
				EntryView{
					key:       'same_secret'
					raw_value: 'RAW_SECRET_SAME'
				},
				EntryView{
					key:       'type_shift'
					raw_value: '42'
				},
				EntryView{
					key:       'unk_key'
					raw_value: 'RAW_UNK_NEW'
				},
			]
		}),
	]
	mut snap_a := load_snapshot(s_a, sch_a, LoadOptions{ max_entries: 32 })!
	mut snap_b := load_snapshot(s_b, schema_b, LoadOptions{ max_entries: 32 })!
	defer {
		unsafe {
			schema_a.fields.free()
			fields_a.free()
			schema_b.fields.free()
			for sp in s_a {
				if sp is MemorySource {
					sp.pairs.free()
				}
			}
			for sp in s_b {
				if sp is MemorySource {
					sp.pairs.free()
				}
			}
			s_a.free()
			s_b.free()
		}
	}

	opts := DiffOptions{
		redaction_replacement: '[MASKED]'
		max_changes:           32
	}
	mut diff := diff_snapshots(&snap_a, &snap_b, opts)!
	assert !diff.is_empty()
	assert !snap_a.equals_values(snap_b)

	// Destroy both source snapshots before reading diff to prove complete ownership independence.
	snap_a.destroy()
	snap_b.destroy()

	// Expected sorted entries (12):
	// added: added_empty, added_secret (2)
	// removed: removed_plain, removed_secret (2)
	// changed: api_key, flag, flip_to_plain, flip_to_secret, max_v, min_v, type_shift, unk_key (8)
	// omitted (unchanged): same_plain, same_secret
	assert diff.len() == 12
	assert diff.added_count() == 2
	assert diff.removed_count() == 2
	assert diff.changed_count() == 8
	if _ := diff.at(-1) {
		assert false
	}
	if _ := diff.at(12) {
		assert false
	}
	if _ := diff.find('same_secret') {
		assert false
	}

	// Verify strict ascending key order.
	for i := 1; i < diff.len(); i++ {
		prev := diff.at(i - 1) or {
			assert false
			return
		}
		cur := diff.at(i) or {
			assert false
			return
		}
		assert prev.key < cur.key
	}

	// Verify exact views on edge cases.
	ev_ts := diff.find('type_shift') or {
		assert false
		return
	}
	assert ev_ts.kind == .changed && ev_ts.old_type == .int_val && ev_ts.new_type == .str_val
	assert ev_ts.old_value == '42' && ev_ts.new_value == '42' && !ev_ts.sensitive

	ev_min := diff.find('min_v') or {
		assert false
		return
	}
	assert ev_min.old_value == '-9223372036854775808' && ev_min.new_value == '-1'

	ev_max := diff.find('max_v') or {
		assert false
		return
	}
	assert ev_max.old_value == '0' && ev_max.new_value == '9223372036854775807'

	ev_flag := diff.find('flag') or {
		assert false
		return
	}
	assert ev_flag.old_value == 'true' && ev_flag.new_value == 'false'

	ev_empty := diff.find('added_empty') or {
		assert false
		return
	}
	assert ev_empty.kind == .added && ev_empty.old_type == .unset && ev_empty.new_type == .str_val
	assert ev_empty.old_value == '' && ev_empty.new_value == ''

	// Sensitivity flips and unknown keys must redact BOTH sides.
	sens_keys := ['api_key', 'flip_to_plain', 'flip_to_secret', 'unk_key']!
	for k in sens_keys {
		ev := diff.find(k) or {
			assert false
			return
		}
		assert ev.sensitive
		assert ev.old_value == '[MASKED]' && ev.new_value == '[MASKED]'
	}
	ev_rs := diff.find('removed_secret') or {
		assert false
		return
	}
	assert ev_rs.sensitive && ev_rs.old_value == '[MASKED]' && ev_rs.new_value == ''
	ev_as := diff.find('added_secret') or {
		assert false
		return
	}
	assert ev_as.sensitive && ev_as.old_value == '' && ev_as.new_value == '[MASKED]'

	// Verify ZERO raw secret bytes appear in format_redacted() or even in internal arena buf.
	formatted := diff.format_redacted()!
	defer {
		if formatted.len > 0 {
			unsafe { formatted.free() }
		}
	}
	raw_arena := unsafe { tos(diff.buf.data, diff.buf_used) }
	assert !formatted.contains('RAW_')
	assert !raw_arena.contains('RAW_')
	assert formatted.contains('~ api_key=[MASKED] -> [MASKED]')
	assert formatted.contains('+ added_secret=[MASKED]')
	assert formatted.contains('- removed_secret=[MASKED]')

	// Clone deep independence + idempotent destroy.
	mut cloned := diff.clone()
	diff.destroy()
	diff.destroy()
	assert diff.len() == 0 && diff.is_empty()
	assert cloned.len() == 12
	cloned_fmt := cloned.format_redacted()!
	assert cloned_fmt == formatted
	unsafe { cloned_fmt.free() }
	cloned.destroy()
	cloned.destroy()
}

fn test_file_source_and_load_options_resource_limit_bounds() {
	path := make_test_temp_path('limit_bounds')
	defer {
		os.rm(path) or { unsafe { err.free() } }
		unsafe { path.free() }
	}
	write_test_file(path, 'port = 8080\n')

	// Exact max_bytes boundary: max_int - 31 (and max_int - 1) fail closed cleanly; max_int - 32 succeeds lazily.
	for bad_mb in [max_int - 1, max_int - 31]! {
		if mut raw := (FileSource{
			path:        path
			max_bytes:   bad_mb
			max_entries: 8
		}).read_all()
		{
			raw.destroy()
			assert false
		} else {
			assert err.code() == err_invalid_schema
			errors.destroy_error(err)
		}
	}

	// Exact upper ceiling (max_int - 32) on a tiny file reads cleanly without eager multi-GiB allocation.
	mut small_raw := (FileSource{
		path:        path
		max_bytes:   max_int - 32
		max_entries: max_int
	}).read_all()!
	assert small_raw.len() == 1
	small_raw.destroy()

	// Multi-chunk file (> 10 KiB across multiple 4 KiB buffer doublings) parses cleanly and enforces exact max_bytes.
	mut big_buf := []u8{cap: 16_000}
	defer {
		unsafe { big_buf.free() }
	}
	for i in 0 .. 500 {
		k := alloc_test_key('k_', i)
		for b in 0 .. k.len {
			big_buf << k[b]
		}
		unsafe { k.free() }
		v_part := ' = 123456789012345678\n'
		for b in 0 .. v_part.len {
			big_buf << v_part[b]
		}
	}
	big_str := unsafe { tos(big_buf.data, big_buf.len) }
	write_test_file(path, big_str)

	mut big_raw := (FileSource{
		path:        path
		max_bytes:   big_buf.len
		max_entries: 500
	}).read_all()!
	assert big_raw.len() == 500
	big_raw.destroy()

	if mut over_raw := (FileSource{
		path:        path
		max_bytes:   big_buf.len - 1
		max_entries: 500
	}).read_all()
	{
		over_raw.destroy()
		assert false
	} else {
		assert err.code() == err_limit_exceeded
		errors.destroy_error(err)
	}

	// LoadOptions with huge max_entries (max_int and u64-wrap threshold) succeeds on small configs without overflow.
	s_mem := [
		SourceSpec(MemorySource{
			source_name: 'm'
			pairs:       [
				EntryView{
					key:       'a'
					raw_value: '1'
				},
				EntryView{
					key:       'b'
					raw_value: '2'
				},
			]
		}),
	]
	sch := Schema{
		fields:         [
			int_field('a', true),
			int_field('b', true),
		]
		max_violations: 4
	}
	defer {
		unsafe {
			sch.fields.free()
			for sp in s_mem {
				if sp is MemorySource {
					sp.pairs.free()
				}
			}
			s_mem.free()
		}
	}
	mut snap1 := load_snapshot(s_mem, sch, LoadOptions{ max_entries: max_int })!
	assert snap1.get_int('a')! == 1 && snap1.get_int('b')! == 2
	snap1.destroy()

	if sizeof(int) == 8 {
		wrap_entries := int((max_u64 / u64(sizeof(Entry))) + u64(1))
		mut snap2 := load_snapshot(s_mem, sch, LoadOptions{ max_entries: wrap_entries })!
		assert snap2.get_int('a')! == 1 && snap2.get_int('b')! == 2
		snap2.destroy()
	}

	// Verify load_from_sources and open_watcher accept generous max_entries without eager overflow.
	mem_custom := &MemorySource{
		source_name: 'm'
		pairs:       [
			EntryView{
				key:       'a'
				raw_value: '1'
			},
			EntryView{
				key:       'b'
				raw_value: '2'
			},
		]
	}
	iface_srcs := [Source(mem_custom)]
	mut snap_if := load_from_sources(iface_srcs, sch, LoadOptions{ max_entries: max_int })!
	assert snap_if.get_int('a')! == 1 && snap_if.get_int('b')! == 2
	snap_if.destroy()
	unsafe {
		iface_srcs.free()
		mem_custom.pairs.free()
		free(mem_custom)
	}

	mut w_huge := open_watcher(s_mem, sch, LoadOptions{ max_entries: max_int })!
	mut ws := w_huge.snapshot()!
	assert ws.get_int('a')! == 1 && ws.get_int('b')! == 2
	ws.destroy()
	w_huge.destroy()

	// Exercise merged []Entry dynamic growth (initial cap 16 -> 32 -> 64) on both success and unknown-key error paths.
	n_grow := 40
	mut g_keys := []string{cap: n_grow}
	mut g_pairs := []EntryView{cap: n_grow}
	defer {
		for i in 0 .. g_keys.len {
			unsafe { g_keys[i].free() }
		}
		unsafe {
			(&array(&g_keys)).free()
			g_pairs.free()
		}
	}
	for i in 0 .. n_grow {
		k := alloc_test_key('mg_', i)
		g_keys << k
		g_pairs << EntryView{
			key:       k
			raw_value: 'v'
			origin:    'm'
		}
	}
	g_srcs := [
		SourceSpec(MemorySource{
			source_name: 'm'
			pairs:       g_pairs
		}),
	]
	defer {
		unsafe { g_srcs.free() }
	}
	mut grown_snap := load_snapshot(g_srcs, Schema{ allow_unknown: true, max_violations: 4 },
		LoadOptions{ max_entries: 64 })!
	assert grown_snap.len() == n_grow
	assert grown_snap.get_string('mg_39')! == 'v'
	grown_snap.destroy()

	if mut bad_grown := load_snapshot(g_srcs, Schema{ allow_unknown: false, max_violations: 4 },
		LoadOptions{ max_entries: 64 })
	{
		bad_grown.destroy()
		assert false
	} else {
		assert err.code() == err_unknown_key
		errors.destroy_error(err)
	}
}

fn test_diff_snapshots_and_format_embedded_nul_binary_safe() {
	sch := Schema{
		fields:         [
			string_field('blob', true, false),
			secret_string_field('sec_blob', true),
		]
		max_violations: 4
	}
	s_a := [
		SourceSpec(MemorySource{
			source_name: 'a'
			pairs:       [
				EntryView{
					key:       'blob'
					raw_value: 'ab\x00cd'
				},
				EntryView{
					key:       'sec_blob'
					raw_value: 'raw\x00secret1'
				},
			]
		}),
	]
	s_b := [
		SourceSpec(MemorySource{
			source_name: 'b'
			pairs:       [
				EntryView{
					key:       'blob'
					raw_value: 'ab\x00ef'
				},
				EntryView{
					key:       'sec_blob'
					raw_value: 'raw\x00secret2'
				},
			]
		}),
	]
	mut sa := load_snapshot(s_a, sch, LoadOptions{ max_entries: 8 })!
	mut sb := load_snapshot(s_b, sch, LoadOptions{ max_entries: 8 })!
	defer {
		sa.destroy()
		sb.destroy()
		unsafe {
			sch.fields.free()
			for sp in s_a {
				if sp is MemorySource {
					sp.pairs.free()
				}
			}
			for sp in s_b {
				if sp is MemorySource {
					sp.pairs.free()
				}
			}
			s_a.free()
			s_b.free()
		}
	}
	assert !sa.equals_values(sb)
	mut diff := diff_snapshots(&sa, &sb, DiffOptions{
		redaction_replacement: '[MASKED]'
		max_changes:           8
	})!
	defer {
		diff.destroy()
	}
	assert diff.len() == 2
	ev_blob := diff.find('blob') or {
		assert false
		return
	}
	assert ev_blob.old_value == 'ab\x00cd'
	assert ev_blob.new_value == 'ab\x00ef'
	ev_sec := diff.find('sec_blob') or {
		assert false
		return
	}
	assert ev_sec.sensitive
	assert ev_sec.old_value == '[MASKED]'
	assert ev_sec.new_value == '[MASKED]'
	raw_arena := unsafe { tos(diff.buf.data, diff.buf_used) }
	assert !raw_arena.contains('secret1')
	assert !raw_arena.contains('secret2')
}

fn test_text_source_and_u64_fields() {
	ini := '# in-memory INI\n[memory]\nram_cap_bytes = 18446744073709551615\nmin_cap = 0\n[app]\nname = "infer"\nenabled = true\n'
	u64_schema := Schema{
		fields:         [
			u64_range_field('memory.ram_cap_bytes', u64(1024), max_u64, true),
			u64_field('memory.min_cap', true),
			string_field('app.name', true, true),
			bool_field('app.enabled', true),
		]
		allow_unknown:  false
		max_violations: 8
	}
	u64_sources := [
		SourceSpec(TextSource{
			source_name: 'inline-ini'
			content:     ini
			max_bytes:   4096
			max_entries: 16
		}),
	]
	mut u64_snap := load_snapshot(u64_sources, u64_schema, LoadOptions{
		max_entries: 16
	})!
	assert u64_snap.get_u64('memory.ram_cap_bytes')! == max_u64
	assert u64_snap.find_u64('memory.min_cap') or { u64(1) } == u64(0)
	assert u64_snap.get_string('app.name')! == 'infer'
	if enabled := u64_snap.get_bool('app.enabled') {
		assert enabled
	} else {
		errors.destroy_error(err)
		assert false
	}
	assert u64_snap.origin_of('memory.ram_cap_bytes') or { '' } == 'inline-ini'
	assert u64_snap.source_kind_of('memory.ram_cap_bytes') or { SourceKind.file } == .memory
	if _ := u64_snap.get_int('memory.ram_cap_bytes') {
		assert false
	} else {
		assert err.code() == err_type_mismatch
		errors.destroy_error(err)
	}
	u64_fmt := u64_snap.format_redacted('[MASKED]')!
	assert u64_fmt.contains('memory.ram_cap_bytes=18446744073709551615')
	if u64_fmt.len > 0 {
		unsafe { u64_fmt.free() }
	}

	mut u64_cloned := u64_snap.clone()
	assert u64_snap.equals_values(u64_cloned)
	u64_cloned.destroy()

	// Diff u64 changes.
	ini2 := '[memory]\nram_cap_bytes = 2147483648\nmin_cap = 0\n[app]\nname = "infer"\nenabled = true\n'
	u64_sources2 := [
		SourceSpec(TextSource{
			source_name: 'inline-ini-2'
			content:     ini2
			max_bytes:   4096
			max_entries: 16
		}),
	]
	mut u64_snap2 := load_snapshot(u64_sources2, u64_schema, LoadOptions{
		max_entries: 16
	})!
	mut u64_diff := diff_snapshots(&u64_snap, &u64_snap2, DiffOptions{
		redaction_replacement: '[MASKED]'
		max_changes:           8
	})!
	assert u64_diff.len() == 1
	if ev := u64_diff.find('memory.ram_cap_bytes') {
		assert ev.kind == .changed
		assert ev.old_type == .u64_val
		assert ev.new_type == .u64_val
		assert ev.old_value == '18446744073709551615'
		assert ev.new_value == '2147483648'
	} else {
		assert false
	}
	u64_diff.destroy()
	u64_snap2.destroy()

	// Watcher deep-clones and releases TextSource cleanly under -gc none.
	mut u64_watcher := open_watcher(u64_sources, u64_schema, LoadOptions{
		max_entries: 16
	})!
	mut u64_ws := u64_watcher.snapshot()!
	assert u64_ws.get_u64('memory.ram_cap_bytes')! == max_u64
	u64_ws.destroy()
	u64_watcher.close()
	u64_watcher.destroy()
	u64_snap.destroy()
	unsafe {
		u64_schema.fields.free()
		u64_sources.free()
		u64_sources2.free()
	}
}

fn test_text_source_and_u64_fail_closed() {
	// Empty source_name fails closed.
	bad_name := TextSource{
		source_name: ''
		content:     'a = 1'
		max_bytes:   64
		max_entries: 4
	}
	if mut r := bad_name.read_all() {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_input
		errors.destroy_error(err)
	}

	// Exceeding max_bytes fails closed.
	too_big := TextSource{
		source_name: 'inline'
		content:     'a = 123456789'
		max_bytes:   4
		max_entries: 4
	}
	if mut r := too_big.read_all() {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_limit_exceeded
		errors.destroy_error(err)
	}

	// Inverted u64 bounds fail closed in Schema.validate().
	bad_schema := Schema{
		fields:         [
			u64_range_field('cap', u64(100), u64(50), true),
		]
		allow_unknown:  false
		max_violations: 4
	}
	defer {
		unsafe { bad_schema.fields.free() }
	}
	if _ := bad_schema.validate() {
		assert false
	} else {
		assert err.code() == err_invalid_schema
		errors.destroy_error(err)
	}

	// Negative and overflowing u64 inputs fail closed with err_type_mismatch.
	ok_schema := Schema{
		fields:         [
			u64_range_field('cap', u64(10), max_u64, true),
		]
		allow_unknown:  false
		max_violations: 4
	}
	defer {
		unsafe { ok_schema.fields.free() }
	}
	neg_src := [
		SourceSpec(TextSource{
			source_name: 'neg'
			content:     'cap = -1'
			max_bytes:   64
			max_entries: 4
		}),
	]
	defer {
		unsafe { neg_src.free() }
	}
	if mut s := load_snapshot(neg_src, ok_schema, LoadOptions{
		max_entries: 4
	}) {
		s.destroy()
		assert false
	} else {
		assert err.code() == err_type_mismatch
		errors.destroy_error(err)
	}
	ovf_src := [
		SourceSpec(TextSource{
			source_name: 'ovf'
			content:     'cap = 18446744073709551616'
			max_bytes:   64
			max_entries: 4
		}),
	]
	defer {
		unsafe { ovf_src.free() }
	}
	if mut s := load_snapshot(ovf_src, ok_schema, LoadOptions{
		max_entries: 4
	}) {
		s.destroy()
		assert false
	} else {
		assert err.code() == err_type_mismatch
		errors.destroy_error(err)
	}
	low_src := [
		SourceSpec(TextSource{
			source_name: 'low'
			content:     'cap = 9'
			max_bytes:   64
			max_entries: 4
		}),
	]
	defer {
		unsafe { low_src.free() }
	}
	if mut s := load_snapshot(low_src, ok_schema, LoadOptions{
		max_entries: 4
	}) {
		s.destroy()
		assert false
	} else {
		assert err.code() == err_validation_failed
		errors.destroy_error(err)
	}
}
