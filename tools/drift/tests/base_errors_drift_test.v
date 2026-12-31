module main

import drift_v
import os
import base.errors
import x.json2

fn decode_int_samples(any_val json2.Any) ![]int {
	arr := any_val as []json2.Any
	mut out := []int{cap: arr.len}
	for item in arr {
		match item {
			i64 { out << int(item) }
			int { out << item }
			f64 { out << int(item) }
			else { return error('sample item is not an integer') }
		}
	}
	return out
}

fn owned_message_error_lsan(mut ctx drift_v.DriftContext) !int {
	if !os.exists('.build/drift-errors-lsan') {
		os.mkdir_all('.build')!
		v_bin := os.getenv_opt('V') or { 'v' }
		build_args := [v_bin, '-nocache', '-skip-running', '-gc', 'none', '-cc', 'gcc', '-cflags',
			'-O0 -fsanitize=address,leak,undefined', '-o', '.build/drift-errors-lsan',
			'errors/errors_test.v']
		build := os.exec(build_args)
		defer {
			unsafe {
				(&array(&build_args)).free()
				build.output.free()
			}
		}
		if build.exit_code != 0 {
			eprintln(build.output)
			return error('failed to build the owned-message-error sanitizer fixture')
		}
	}
	if !ctx.in_mutation {
		for path in ['Makefile', 'errors/errors.v', 'errors/errors_test.v', '.build/drift-errors-lsan'] {
			raw := os.read_bytes(path)!
			defer {
				unsafe { raw.free() }
			}
			ctx.record_input(path, drift_v.hash_fixture_bytes(raw))
		}
	}
	args := ['env', 'ASAN_OPTIONS=detect_leaks=1:halt_on_error=1', 'LSAN_OPTIONS=exitcode=23',
		'UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1', '.build/drift-errors-lsan']
	result := os.exec(args)
	defer {
		unsafe {
			(&array(&args)).free()
			result.output.free()
		}
	}
	if result.exit_code != 0 {
		eprintln(result.output)
	}
	return result.exit_code
}

fn run_errors_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut int_ter := i64(0)
	mut bool_out := false
	mut bool_sec := false
	mut text_out := ''
	mut items_out := []json2.Any{}

	match op {
		'owned_message_error_lsan' {
			int_out = owned_message_error_lsan(mut ctx)!
		}
		'invalid' {
			input := ctx.when_str(case_id, 'input')!
			text_arg := ctx.when_str(case_id, 'text_arg')!
			err := errors.invalid(input, text_arg)
			ok = false
			err_code = '${errors.code_of(err)}'
			category = errors.code_name(errors.category_of(err))
			if fv := errors.field_at_of(err, 0) {
				text_out = fv.value.clone()
			}
			errors.destroy_error(err)
		}
		'secret_field' {
			input := ctx.when_str(case_id, 'input')!
			rep := ctx.when_str(case_id, 'policy_replacement')!
			policy := errors.RedactionPolicy{
				sensitive_keys: ['token', 'password', 'secret']
				replacement:    rep
			}
			if mut f := errors.secret_field(input, policy) {
				bool_out = f.is_redacted()
				text_out = f.value().clone()
				f.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				errors.destroy_error(err)
			}
		}
		'field_with_policy' {
			input := ctx.when_str(case_id, 'input')!
			text_arg := ctx.when_str(case_id, 'text_arg')!
			rep := ctx.when_str(case_id, 'policy_replacement')!
			policy := errors.RedactionPolicy{
				sensitive_keys: ['token', 'password', 'secret']
				replacement:    rep
			}
			if mut f := errors.field_with_policy(input, text_arg, policy) {
				bool_out = f.is_redacted()
				text_out = f.value().clone()
				bool_sec = text_out.contains(text_arg)
				f.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				errors.destroy_error(err)
			}
		}
		'wrap_three_levels' {
			c1 := int(ctx.when_int(case_id, 'int_input')!)
			c2 := int(ctx.when_int(case_id, 'int_arg')!)
			c3 := int(ctx.when_int(case_id, 'int_limit')!)
			e1 := errors.new(c1, 'root cause')
			e2 := errors.wrap_with_code(e1, c2, errors.code_from_int(c2), 'middle cause')
			e3 := errors.wrap_with_code(e2, c3, errors.code_from_int(c3), 'outer cause')
			int_out = i64(errors.code_of(e3))
			if mid := errors.cause_of(e3) {
				int_sec = i64(errors.code_of(mid))
			}
			root := errors.root_cause(e3)
			int_ter = i64(errors.code_of(root))
			bool_out = errors.has_code(e3, c1) && errors.has_code(e3, c2)
				&& errors.has_code(e3, c3)
			errors.destroy_error(e3)
		}
		'new_group' {
			lim := int(ctx.when_int(case_id, 'int_limit')!)
			if mut g := errors.new_group(lim) {
				int_out = i64(g.cap())
				g.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				errors.destroy_error(err)
			}
		}
		'group_add_overflow' {
			lim := int(ctx.when_int(case_id, 'int_limit')!)
			samples_any := ctx.when_any(case_id, 'samples')!
			samples := decode_int_samples(samples_any)!
			defer {
				unsafe { samples.free() }
			}
			mut g := errors.new_group(lim)!
			for code in samples {
				e := errors.new(code, 'group item')
				g.add(e) or {
					ok = false
					err_code = '${errors.code_of(err)}'
					errors.destroy_error(err)
					errors.destroy_error(e)
					break
				}
			}
			int_out = i64(g.len())
			items_out = []json2.Any{cap: g.len()}
			for i in 0 .. g.len() {
				if c := g.code_at(i) {
					items_out << json2.Any(i64(c))
				}
			}
			g.destroy()
		}
		'format_safe_free' {
			key := ctx.when_str(case_id, 'input')!
			repl := ctx.when_str(case_id, 'policy_replacement')!
			policy := errors.RedactionPolicy{
				sensitive_keys: ['token']
				replacement:    repl
			}
			mut fields := []errors.Field{cap: 1}
			fields << errors.secret_field(key, policy)!
			se := errors.with_fields(2001, .invalid_input, 'bad auth', fields)
			errors.destroy_fields(mut fields)
			s1 := errors.format_safe(se)
			errors.destroy_error(se)
			plain := error_with_code('plain failure', 2002)
			s2 := errors.format_safe(plain)
			errors.destroy_error(plain)
			bool_out = s1.contains('[2001] bad auth') && s1.contains(repl) && fields.len == 0
			bool_sec = s2 == '[2002] plain failure'
			unsafe {
				s1.free()
				s2.free()
			}
		}
		else {
			return error('unsupported operation: ${op}')
		}
	}

	mut obs_map := map[string]json2.Any{}
	obs_map['ok'] = json2.Any(ok)
	obs_map['error_code'] = json2.Any(err_code)
	obs_map['category'] = json2.Any(category)
	obs_map['int_output'] = json2.Any(int_out)
	obs_map['int_secondary'] = json2.Any(int_sec)
	obs_map['int_tertiary'] = json2.Any(int_ter)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['bool_secondary'] = json2.Any(bool_sec)
	obs_map['text_output'] = json2.Any(text_out)
	obs_map['items'] = json2.Any(items_out)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			obs.free()
			text_out.free()
			err_code.free()
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, []string{})
	}
}

fn test_base_errors_contract() ! {
	cases := [
		'invalid-field-error',
		'secret-field-uses-policy-replacement',
		'policy-redacts-matching-key-and-hides-secret',
		'empty-redaction-policy-fails-closed',
		'wrap-three-levels-preserves-distinct-codes',
		'group-rejects-non-positive-limit',
		'group-overflow-preserves-state-and-order',
		'format-safe-handles-structured-and-plain-errors',
		'owned-message-error-teardown-passes-lsan',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'base-errors'
		test:     'tools.drift.tests.base_errors_drift_test#test_base_errors_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_errors_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
