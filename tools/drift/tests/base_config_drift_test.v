module main

import drift_v
import os
import base.config
import base.context as bctx
import base.errors
import x.json2

fn observe_case(mut ctx drift_v.DriftContext, case_id string, obs_map map[string]json2.Any) ! {
	obs := json2.Any(obs_map).json_str()
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, []string{})
	}
}

fn source_kind_str(kind config.SourceKind) string {
	return match kind {
		.memory { 'memory' }
		.file { 'file' }
		.env { 'env' }
		.args { 'args' }
	}
}

fn run_config_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	match op {
		'load_two_sources' {
			file_val := ctx.when_str(case_id, 'input')!
			env_val := ctx.when_str(case_id, 'text_arg')!
			env_first := (ctx.when_any(case_id, 'flag')!).bool()
			tmp_path := os.join_path(os.temp_dir(), 'base_config_drift_${os.getpid()}_${case_id}.cfg')
			os.write_file(tmp_path, 'port = ${file_val}\n')!
			defer {
				os.rm(tmp_path) or {}
			}
			file_src := config.FileSource{
				path:        tmp_path
				max_bytes:   4096
				max_entries: 16
			}
			env_src := config.EnvSource{
				source_name:   'env'
				mappings:      [
					config.EnvMapping{
						env_name:   'APP_PORT'
						config_key: 'port'
					},
				]
				override_vals: [
					config.EnvPair{
						env_name: 'APP_PORT'
						value:    env_val
					},
				]
				use_os_env:    false
			}
			sources := if env_first {
				[config.SourceSpec(env_src), config.SourceSpec(file_src)]
			} else {
				[config.SourceSpec(file_src), config.SourceSpec(env_src)]
			}
			schema := config.Schema{
				fields:         [
					config.FieldSpec{
						key:        'port'
						value_type: .int_val
						required:   true
					},
				]
				max_violations: 8
			}
			opts := config.LoadOptions{
				max_entries: 16
			}
			mut snap := config.load_snapshot(sources, schema, opts)!
			defer {
				snap.destroy()
			}
			port := snap.get_int('port')!
			kind := snap.source_kind_of('port') or { config.SourceKind.memory }
			observe_case(mut ctx, case_id, {
				'ok':          json2.Any(true)
				'error_code':  json2.Any('')
				'int_output':  json2.Any(port)
				'text_output': json2.Any(source_kind_str(kind))
			})!
		}
		'load_missing_required' {
			req_key := ctx.when_str(case_id, 'input')!
			mem_src := config.MemorySource{
				source_name: 'mem'
				pairs:       []config.EntryView{}
			}
			schema := config.Schema{
				fields:         [
					config.FieldSpec{
						key:        req_key
						value_type: .int_val
						required:   true
					},
				]
				max_violations: 8
			}
			opts := config.LoadOptions{
				max_entries: 16
			}
			mut ok := true
			mut err_code := ''
			mut snap := config.load_snapshot([config.SourceSpec(mem_src)], schema, opts) or {
				ok = false
				err_code = '${errors.code_of(err)}'
				errors.destroy_error(err)
				config.Snapshot{}
			}
			snap.destroy()
			observe_case(mut ctx, case_id, {
				'ok':         json2.Any(ok)
				'error_code': json2.Any(err_code)
			})!
		}
		'load_unknown_key' {
			unk_key := ctx.when_str(case_id, 'input')!
			mem_src := config.MemorySource{
				source_name: 'mem'
				pairs:       [
					config.EntryView{
						key:       unk_key
						raw_value: '123'
						origin:    'mem'
						kind:      .memory
					},
				]
			}
			schema := config.Schema{
				fields:         [
					config.FieldSpec{
						key:        'port'
						value_type: .int_val
						required:   false
					},
				]
				max_violations: 8
			}
			opts := config.LoadOptions{
				max_entries: 16
			}
			mut ok := true
			mut err_code := ''
			mut snap := config.load_snapshot([config.SourceSpec(mem_src)], schema, opts) or {
				ok = false
				err_code = '${errors.code_of(err)}'
				errors.destroy_error(err)
				config.Snapshot{}
			}
			snap.destroy()
			observe_case(mut ctx, case_id, {
				'ok':         json2.Any(ok)
				'error_code': json2.Any(err_code)
			})!
		}
		'duplicate_in_source' {
			dup_key := ctx.when_str(case_id, 'input')!
			mem_src := config.MemorySource{
				source_name: 'mem'
				pairs:       [
					config.EntryView{
						key:       dup_key
						raw_value: '8080'
						origin:    'mem'
						kind:      .memory
					},
					config.EntryView{
						key:       dup_key
						raw_value: '9090'
						origin:    'mem'
						kind:      .memory
					},
				]
			}
			schema := config.Schema{
				fields:         [
					config.FieldSpec{
						key:        dup_key
						value_type: .int_val
						required:   true
					},
				]
				max_violations: 8
			}
			opts := config.LoadOptions{
				max_entries: 16
			}
			mut ok := true
			mut err_code := ''
			mut snap := config.load_snapshot([config.SourceSpec(mem_src)], schema, opts) or {
				ok = false
				err_code = '${errors.code_of(err)}'
				errors.destroy_error(err)
				config.Snapshot{}
			}
			snap.destroy()
			observe_case(mut ctx, case_id, {
				'ok':         json2.Any(ok)
				'error_code': json2.Any(err_code)
			})!
		}
		'format_redacted_secret' {
			secret_val := ctx.when_str(case_id, 'input')!
			repl := ctx.when_str(case_id, 'policy_replacement')!
			mem_src := config.MemorySource{
				source_name: 'mem'
				pairs:       [
					config.EntryView{
						key:       'api_key'
						raw_value: secret_val
						origin:    'mem'
						kind:      .memory
					},
				]
			}
			schema := config.Schema{
				fields:         [
					config.FieldSpec{
						key:        'api_key'
						value_type: .str_val
						required:   true
						sensitive:  true
					},
				]
				max_violations: 8
			}
			opts := config.LoadOptions{
				max_entries: 16
			}
			mut snap := config.load_snapshot([config.SourceSpec(mem_src)], schema, opts)!
			defer {
				snap.destroy()
			}
			redacted := snap.format_redacted(repl)!
			defer {
				if redacted.len > 0 {
					unsafe { redacted.free() }
				}
			}
			contains_secret := redacted.contains(secret_val)
			contains_repl := redacted.contains(repl)
			observe_case(mut ctx, case_id, {
				'ok':             json2.Any(true)
				'error_code':     json2.Any('')
				'bool_output':    json2.Any(contains_secret)
				'bool_secondary': json2.Any(contains_repl)
				'text_output':    json2.Any(redacted)
			})!
		}
		'watcher_failed_reload' {
			init_port := ctx.when_int(case_id, 'int_arg')!
			bad_val := ctx.when_str(case_id, 'input')!
			tmp_path := os.join_path(os.temp_dir(), 'base_config_drift_${os.getpid()}_${case_id}.cfg')
			os.write_file(tmp_path, 'port = ${init_port}\n')!
			defer {
				os.rm(tmp_path) or {}
			}
			file_src := config.FileSource{
				path:        tmp_path
				max_bytes:   4096
				max_entries: 16
			}
			schema := config.Schema{
				fields:         [
					config.FieldSpec{
						key:        'port'
						value_type: .int_val
						required:   true
					},
				]
				max_violations: 8
			}
			opts := config.LoadOptions{
				max_entries: 16
			}
			mut w := config.open_watcher([config.SourceSpec(file_src)], schema, opts)!
			defer {
				w.close()
				w.destroy()
			}
			os.write_file(tmp_path, 'port = ${bad_val}\n')!
			mut root := bctx.background()
			mut ok := true
			mut err_code := ''
			mut reloaded := w.reload(&root) or {
				ok = false
				err_code = '${errors.code_of(err)}'
				errors.destroy_error(err)
				config.Snapshot{}
			}
			reloaded.destroy()
			mut snap := w.snapshot()!
			defer {
				snap.destroy()
			}
			port := snap.get_int('port')!
			ver := i64(snap.version())
			kind := snap.source_kind_of('port') or { config.SourceKind.memory }
			observe_case(mut ctx, case_id, {
				'ok':            json2.Any(ok)
				'error_code':    json2.Any(err_code)
				'int_output':    json2.Any(port)
				'int_secondary': json2.Any(ver)
				'text_output':   json2.Any(source_kind_str(kind))
			})!
		}
		'watcher_reload_canceled' {
			init_port := ctx.when_int(case_id, 'int_arg')!
			tmp_path := os.join_path(os.temp_dir(), 'base_config_drift_${os.getpid()}_${case_id}.cfg')
			os.write_file(tmp_path, 'port = ${init_port}\n')!
			defer {
				os.rm(tmp_path) or {}
			}
			file_src := config.FileSource{
				path:        tmp_path
				max_bytes:   4096
				max_entries: 16
			}
			schema := config.Schema{
				fields:         [
					config.FieldSpec{
						key:        'port'
						value_type: .int_val
						required:   true
					},
				]
				max_violations: 8
			}
			opts := config.LoadOptions{
				max_entries: 16
			}
			mut w := config.open_watcher([config.SourceSpec(file_src)], schema, opts)!
			defer {
				w.close()
				w.destroy()
			}
			mut root := bctx.background()
			c_opts := bctx.ContextOptions{
				max_callbacks: 2
				max_children:  2
			}
			mut cctx, mut cancel := bctx.with_cancel(mut root, c_opts)!
			defer {
				cancel.close()
				cctx.destroy()
			}
			cancel.cancel()
			mut ok := true
			mut err_code := ''
			mut reloaded := w.reload(&cctx) or {
				ok = false
				err_code = '${errors.code_of(err)}'
				errors.destroy_error(err)
				config.Snapshot{}
			}
			reloaded.destroy()
			mut snap := w.snapshot()!
			defer {
				snap.destroy()
			}
			port := snap.get_int('port')!
			ver := i64(snap.version())
			observe_case(mut ctx, case_id, {
				'ok':            json2.Any(ok)
				'error_code':    json2.Any(err_code)
				'int_output':    json2.Any(port)
				'int_secondary': json2.Any(ver)
			})!
		}
		'field_helpers_load' {
			port_str := ctx.when_str(case_id, 'input')!
			secret_val := ctx.when_str(case_id, 'text_arg')!
			repl := ctx.when_str(case_id, 'policy_replacement')!
			schema := config.Schema{
				fields:         [
					config.int_range_field('port', 1, 65535, true),
					config.secret_string_field('api_token', true),
				]
				max_violations: 8
			}
			mem := config.MemorySource{
				source_name: 'mem'
				pairs:       [
					config.EntryView{
						key:       'port'
						raw_value: port_str
					},
					config.EntryView{
						key:       'api_token'
						raw_value: secret_val
					},
				]
			}
			mut snap := config.load_snapshot([config.SourceSpec(mem)], schema, config.LoadOptions{
				max_entries: 8
			})!
			defer {
				snap.destroy()
			}
			port := snap.get_int('port')!
			redacted := snap.format_redacted(repl)!
			defer {
				unsafe { redacted.free() }
			}
			observe_case(mut ctx, case_id, {
				'ok':             json2.Any(true)
				'error_code':     json2.Any('')
				'int_output':     json2.Any(port)
				'bool_output':    json2.Any(redacted.contains(secret_val))
				'bool_secondary': json2.Any(redacted.contains(repl))
			})!
		}
		'int_range_field_inverted' {
			min_v := ctx.when_int(case_id, 'int_input')!
			max_v := ctx.when_int(case_id, 'int_arg')!
			schema := config.Schema{
				fields:         [config.int_range_field('port', min_v, max_v, true)]
				max_violations: 4
			}
			mut ok := true
			mut err_code := ''
			schema.validate() or {
				ok = false
				err_code = '${errors.code_of(err)}'
				errors.destroy_error(err)
			}
			observe_case(mut ctx, case_id, {
				'ok':         json2.Any(ok)
				'error_code': json2.Any(err_code)
			})!
		}
		'diff_snapshots_mixed' {
			sec_old := ctx.when_str(case_id, 'input')!
			sec_new := ctx.when_str(case_id, 'text_arg')!
			repl := ctx.when_str(case_id, 'policy_replacement')!
			max_chg := int(ctx.when_int(case_id, 'int_limit')!)
			fields := [
				config.secret_string_field('api_key', true),
				config.bool_field('debug', false),
				config.string_field('host', false, true),
				config.int_field('port', true),
				config.bool_field('same', true),
			]
			pairs_a := [
				config.EntryView{
					key:       'api_key'
					raw_value: sec_old
				},
				config.EntryView{
					key:       'host'
					raw_value: 'old.local'
				},
				config.EntryView{
					key:       'port'
					raw_value: '8080'
				},
				config.EntryView{
					key:       'same'
					raw_value: 'true'
				},
			]
			pairs_b := [
				config.EntryView{
					key:       'api_key'
					raw_value: sec_new
				},
				config.EntryView{
					key:       'debug'
					raw_value: 'true'
				},
				config.EntryView{
					key:       'port'
					raw_value: '9090'
				},
				config.EntryView{
					key:       'same'
					raw_value: 'true'
				},
			]
			specs_a := [
				config.SourceSpec(config.MemorySource{
					source_name: 'a'
					pairs:       pairs_a
				}),
			]
			specs_b := [
				config.SourceSpec(config.MemorySource{
					source_name: 'b'
					pairs:       pairs_b
				}),
			]
			defer {
				unsafe {
					specs_a.free()
					specs_b.free()
					pairs_a.free()
					pairs_b.free()
					fields.free()
				}
			}
			schema := config.Schema{
				fields:         fields
				max_violations: 8
			}
			mut snap_a := config.load_snapshot(specs_a, schema, config.LoadOptions{
				max_entries: 16
			})!
			defer {
				snap_a.destroy()
			}
			mut snap_b := config.load_snapshot(specs_b, schema, config.LoadOptions{
				max_entries: 16
			})!
			defer {
				snap_b.destroy()
			}
			mut diff := config.diff_snapshots(&snap_a, &snap_b, config.DiffOptions{
				redaction_replacement: repl
				max_changes:           max_chg
			})!
			defer {
				diff.destroy()
			}
			formatted := diff.format_redacted()!
			defer {
				if formatted.len > 0 {
					unsafe { formatted.free() }
				}
			}
			leaked := formatted.contains(sec_old) || formatted.contains(sec_new)
			has_repl := formatted.contains(repl) && diff.removed_count() == 1
			observe_case(mut ctx, case_id, {
				'ok':             json2.Any(true)
				'error_code':     json2.Any('')
				'int_output':     json2.Any(i64(diff.len()))
				'int_secondary':  json2.Any(i64(diff.added_count()))
				'int_tertiary':   json2.Any(i64(diff.changed_count()))
				'bool_output':    json2.Any(leaked)
				'bool_secondary': json2.Any(has_repl)
				'text_output':    json2.Any(formatted)
			})!
		}
		'diff_snapshots_identical' {
			port_str := ctx.when_str(case_id, 'input')!
			repl := ctx.when_str(case_id, 'policy_replacement')!
			max_chg := int(ctx.when_int(case_id, 'int_limit')!)
			fields := [config.int_field('port', true)]
			pairs := [
				config.EntryView{
					key:       'port'
					raw_value: port_str
				},
			]
			specs := [
				config.SourceSpec(config.MemorySource{
					source_name: 'mem'
					pairs:       pairs
				}),
			]
			defer {
				unsafe {
					specs.free()
					pairs.free()
					fields.free()
				}
			}
			schema := config.Schema{
				fields:         fields
				max_violations: 4
			}
			mut snap_a := config.load_snapshot(specs, schema, config.LoadOptions{
				max_entries: 8
			})!
			defer {
				snap_a.destroy()
			}
			mut snap_b := config.load_snapshot(specs, schema, config.LoadOptions{
				max_entries: 8
			})!
			defer {
				snap_b.destroy()
			}
			mut diff := config.diff_snapshots(&snap_a, &snap_b, config.DiffOptions{
				redaction_replacement: repl
				max_changes:           max_chg
			})!
			defer {
				diff.destroy()
			}
			parity := diff.is_empty() && snap_a.equals_values(snap_b)
			observe_case(mut ctx, case_id, {
				'ok':          json2.Any(true)
				'error_code':  json2.Any('')
				'int_output':  json2.Any(i64(diff.len()))
				'bool_output': json2.Any(parity)
			})!
		}
		'diff_snapshots_uninitialized' {
			repl := ctx.when_str(case_id, 'policy_replacement')!
			max_chg := int(ctx.when_int(case_id, 'int_limit')!)
			fields := [config.int_field('port', true)]
			pairs := [
				config.EntryView{
					key:       'port'
					raw_value: '8080'
				},
			]
			specs := [
				config.SourceSpec(config.MemorySource{
					source_name: 'mem'
					pairs:       pairs
				}),
			]
			defer {
				unsafe {
					specs.free()
					pairs.free()
					fields.free()
				}
			}
			schema := config.Schema{
				fields:         fields
				max_violations: 4
			}
			mut snap_b := config.load_snapshot(specs, schema, config.LoadOptions{
				max_entries: 8
			})!
			defer {
				snap_b.destroy()
			}
			uninit := config.Snapshot{}
			mut ok := true
			mut err_code := ''
			mut diff := config.diff_snapshots(&uninit, &snap_b, config.DiffOptions{
				redaction_replacement: repl
				max_changes:           max_chg
			}) or {
				ok = false
				err_code = '${errors.code_of(err)}'
				errors.destroy_error(err)
				config.SnapshotDiff{}
			}
			diff.destroy()
			observe_case(mut ctx, case_id, {
				'ok':         json2.Any(ok)
				'error_code': json2.Any(err_code)
			})!
		}
		'diff_snapshots_invalid_options' {
			repl := ctx.when_str(case_id, 'policy_replacement')!
			max_chg := int(ctx.when_int(case_id, 'int_limit')!)
			fields := [config.int_field('port', true)]
			pairs := [
				config.EntryView{
					key:       'port'
					raw_value: '8080'
				},
			]
			specs := [
				config.SourceSpec(config.MemorySource{
					source_name: 'mem'
					pairs:       pairs
				}),
			]
			defer {
				unsafe {
					specs.free()
					pairs.free()
					fields.free()
				}
			}
			schema := config.Schema{
				fields:         fields
				max_violations: 4
			}
			mut snap_a := config.load_snapshot(specs, schema, config.LoadOptions{
				max_entries: 8
			})!
			defer {
				snap_a.destroy()
			}
			mut ok := true
			mut err_code := ''
			mut diff := config.diff_snapshots(&snap_a, &snap_a, config.DiffOptions{
				redaction_replacement: repl
				max_changes:           max_chg
			}) or {
				ok = false
				err_code = '${errors.code_of(err)}'
				errors.destroy_error(err)
				config.SnapshotDiff{}
			}
			diff.destroy()
			observe_case(mut ctx, case_id, {
				'ok':         json2.Any(ok)
				'error_code': json2.Any(err_code)
			})!
		}
		'diff_snapshots_max_changes' {
			repl := ctx.when_str(case_id, 'policy_replacement')!
			max_chg := int(ctx.when_int(case_id, 'int_limit')!)
			fields := [
				config.int_field('a', true),
				config.int_field('b', true),
			]
			pairs_a := [
				config.EntryView{
					key:       'a'
					raw_value: '1'
				},
				config.EntryView{
					key:       'b'
					raw_value: '2'
				},
			]
			pairs_b := [
				config.EntryView{
					key:       'a'
					raw_value: '10'
				},
				config.EntryView{
					key:       'b'
					raw_value: '20'
				},
			]
			specs_a := [
				config.SourceSpec(config.MemorySource{
					source_name: 'a'
					pairs:       pairs_a
				}),
			]
			specs_b := [
				config.SourceSpec(config.MemorySource{
					source_name: 'b'
					pairs:       pairs_b
				}),
			]
			defer {
				unsafe {
					specs_a.free()
					specs_b.free()
					pairs_a.free()
					pairs_b.free()
					fields.free()
				}
			}
			schema := config.Schema{
				fields:         fields
				max_violations: 4
			}
			mut snap_a := config.load_snapshot(specs_a, schema, config.LoadOptions{
				max_entries: 8
			})!
			defer {
				snap_a.destroy()
			}
			mut snap_b := config.load_snapshot(specs_b, schema, config.LoadOptions{
				max_entries: 8
			})!
			defer {
				snap_b.destroy()
			}
			mut ok := true
			mut err_code := ''
			mut diff := config.diff_snapshots(&snap_a, &snap_b, config.DiffOptions{
				redaction_replacement: repl
				max_changes:           max_chg
			}) or {
				ok = false
				err_code = '${errors.code_of(err)}'
				errors.destroy_error(err)
				config.SnapshotDiff{}
			}
			diff.destroy()
			observe_case(mut ctx, case_id, {
				'ok':         json2.Any(ok)
				'error_code': json2.Any(err_code)
			})!
		}
		else {
			return error('unsupported operation: ${op}')
		}
	}
}

fn test_base_config_contract() {
	cases := [
		'explicit-source-precedence-and-provenance',
		'reversed-source-precedence-flips-winner',
		'missing-required-key-fails-closed',
		'unknown-key-rejected-by-default',
		'duplicate-key-in-single-source-rejected',
		'sensitive-key-redacted-with-explicit-policy',
		'watcher-preserves-last-valid-snapshot-and-provenance-on-failed-reload',
		'watcher-reload-propagates-context-canceled',
		'field-spec-helpers-enforce-bounds-and-redaction',
		'int-range-field-helper-rejects-inverted-bounds',
		'diff-snapshots-sorted-added-removed-changed-and-redacted',
		'diff-snapshots-identical-matches-equals-values',
		'diff-snapshots-rejects-uninitialized-snapshot',
		'diff-snapshots-rejects-empty-redaction-policy',
		'diff-snapshots-enforces-max-changes-bound',
	]
	drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'base-config'
		test:     'tools.drift.tests.base_config_drift_test#test_base_config_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for case_id in ctx.cases {
			run_config_case(mut ctx, case_id)!
		}
	}) or {
		panic(err.msg())
	}
}
