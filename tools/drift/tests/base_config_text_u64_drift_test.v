module main

import drift_v
import base.config
import base.errors
import x.json2

fn observe_case(mut ctx drift_v.DriftContext, case_id string, obs_map map[string]json2.Any) ! {
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe { obs.free() }
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, []string{})
	}
}

fn run_text_u64_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	match op {
		'load_text_u64' {
			input := ctx.when_str(case_id, 'input')!
			src := config.TextSource{
				source_name: 'inline'
				content:     input
				max_bytes:   4096
				max_entries: 16
			}
			schema := config.Schema{
				fields:         [config.u64_field('memory.ram_cap_bytes', true)]
				max_violations: 8
			}
			mut snap := config.load_snapshot([config.SourceSpec(src)], schema, config.LoadOptions{
				max_entries: 16
			})!
			defer {
				snap.destroy()
			}
			val := snap.get_u64('memory.ram_cap_bytes')!
			found := snap.find_u64('memory.ram_cap_bytes') or { u64(0) }
			if found != val {
				return error('find_u64 mismatch')
			}
			val_str := '${val}'
			defer {
				unsafe { val_str.free() }
			}
			observe_case(mut ctx, case_id, {
				'ok':          json2.Any(true)
				'error_code':  json2.Any('')
				'text_output': json2.Any(val_str)
			})!
		}
		'load_text_max_bytes' {
			input := ctx.when_str(case_id, 'input')!
			limit := int(ctx.when_int(case_id, 'int_limit')!)
			src := config.TextSource{
				source_name: 'inline'
				content:     input
				max_bytes:   limit
				max_entries: 16
			}
			schema := config.Schema{
				fields:         [config.u64_field('ram_cap_bytes', true)]
				max_violations: 8
			}
			mut ok := true
			mut err_code := ''
			mut snap := config.load_snapshot([config.SourceSpec(src)], schema, config.LoadOptions{
				max_entries: 16
			}) or {
				ok = false
				err_code = '${errors.code_of(err)}'
				errors.destroy_error(err)
				config.Snapshot{}
			}
			snap.destroy()
			defer {
				if err_code != '' {
					unsafe { err_code.free() }
				}
			}
			observe_case(mut ctx, case_id, {
				'ok':         json2.Any(ok)
				'error_code': json2.Any(err_code)
			})!
		}
		'u64_range_field_inverted' {
			min_v := u64(ctx.when_int(case_id, 'int_input')!)
			max_v := u64(ctx.when_int(case_id, 'int_arg')!)
			src := config.TextSource{
				source_name: 'inline'
				content:     'cap = 75\n'
				max_bytes:   4096
				max_entries: 16
			}
			schema := config.Schema{
				fields:         [config.u64_range_field('cap', min_v, max_v, true)]
				max_violations: 8
			}
			mut ok := true
			mut err_code := ''
			mut snap := config.load_snapshot([config.SourceSpec(src)], schema, config.LoadOptions{
				max_entries: 16
			}) or {
				ok = false
				err_code = '${errors.code_of(err)}'
				errors.destroy_error(err)
				config.Snapshot{}
			}
			snap.destroy()
			defer {
				if err_code != '' {
					unsafe { err_code.free() }
				}
			}
			observe_case(mut ctx, case_id, {
				'ok':         json2.Any(ok)
				'error_code': json2.Any(err_code)
			})!
		}
		'parse_u64_overflow' {
			input := ctx.when_str(case_id, 'input')!
			doc := 'cap = ${input}\n'
			defer {
				unsafe { doc.free() }
			}
			src := config.TextSource{
				source_name: 'inline'
				content:     doc
				max_bytes:   4096
				max_entries: 16
			}
			schema := config.Schema{
				fields:         [config.u64_field('cap', true)]
				max_violations: 8
			}
			mut ok := true
			mut err_code := ''
			mut snap := config.load_snapshot([config.SourceSpec(src)], schema, config.LoadOptions{
				max_entries: 16
			}) or {
				ok = false
				err_code = '${errors.code_of(err)}'
				errors.destroy_error(err)
				config.Snapshot{}
			}
			snap.destroy()
			// Also confirm negative inputs are rejected with err_type_mismatch.
			neg_src := config.TextSource{
				source_name: 'inline'
				content:     'cap = -1\n'
				max_bytes:   4096
				max_entries: 16
			}
			mut neg_ok := true
			mut neg_snap := config.load_snapshot([config.SourceSpec(neg_src)], schema,
				config.LoadOptions{
					max_entries: 16
				}) or {
				neg_ok = false
				if errors.code_of(err) != config.err_type_mismatch {
					errors.destroy_error(err)
					return error('negative u64 did not fail with err_type_mismatch')
				}
				errors.destroy_error(err)
				config.Snapshot{}
			}
			neg_snap.destroy()
			if neg_ok {
				return error('negative u64 unexpectedly succeeded')
			}
			defer {
				if err_code != '' {
					unsafe { err_code.free() }
				}
			}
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

fn test_base_config_text_u64_contract() ! {
	cases := [
		'text-source-parses-sectioned-ini-and-u64',
		'text-source-rejects-oversized-content',
		'u64-range-field-rejects-inverted-bounds',
		'u64-rejects-negative-and-overflow',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'base-config-text-u64'
		test:     'tools.drift.tests.base_config_text_u64_drift_test#test_base_config_text_u64_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for case_id in ctx.cases {
			run_text_u64_case(mut ctx, case_id)!
		}
	})!
	assert outcome == 'passed'
}
