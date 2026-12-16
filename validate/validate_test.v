module validate

import base.types
import base.errors

struct SampleConfig {
	min_val int
	max_val int
	name    string
}

fn rule_check_min(cfg SampleConfig, mut r Report) ! {
	if cfg.min_val <= 0 {
		r.add('min_val', types.err_non_positive, 'min_val must be positive')!
	}
}

fn rule_check_max(cfg SampleConfig, mut r Report) ! {
	if cfg.max_val <= 0 {
		r.add('max_val', types.err_non_positive, 'max_val must be positive')!
	}
}

fn rule_check_name(cfg SampleConfig, mut r Report) ! {
	check_non_empty_string(mut r, 'name', cfg.name)!
}

fn cross_rule_range(cfg SampleConfig, mut vc ValidationContext) ! {
	if cfg.min_val > cfg.max_val {
		vc.add_violation('range', err_validation_failed, 'min_val exceeds max_val')!
	}
}

fn cross_rule_nested(cfg SampleConfig, mut vc ValidationContext) ! {
	vc.enter('server')!
	defer {
		vc.leave()
	}
	if cfg.name == '' {
		vc.add_violation('host', types.err_empty_input, 'host cannot be empty')!
	}
}

fn test_new_report_rejects_non_positive_limit() {
	bads := [0, -1, -100]!
	for bad in bads {
		if mut rep := new_report(bad) {
			rep.destroy()
			assert false, 'expected new_report(${bad}) to fail'
		} else {
			code := err.code()
			errors.destroy_error(err)
			assert code == err_invalid_limit
		}
	}
}

fn test_report_zero_value_fails_closed() {
	mut rep := Report{}
	assert !rep.is_valid()
	assert !rep.is_truncated()
	assert rep.len() == 0
	assert rep.cap() == 0
	if _ := rep.at(0) {
		assert false, 'expected rep.at(0) to be none'
	}

	if e := rep.to_error() {
		code := e.code()
		errors.destroy_error(e)
		assert code == err_uninitialized
	} else {
		assert false, 'expected zero-value Report.to_error() to return err_uninitialized'
	}

	if _ := rep.add('server.host', 1, 'bad') {
		assert false, 'expected add on zero-value Report to fail'
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_uninitialized
	}

	e_in := errors.new_literal(42, .invalid_input, 'boom')
	defer {
		errors.destroy_error(e_in)
	}
	if _ := rep.add_error('server.host', e_in) {
		assert false, 'expected add_error on zero-value Report to fail'
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_uninitialized
	}
	rep.destroy()
}

fn test_report_deterministic_order_and_view() {
	mut rep := new_report(4) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		rep.destroy()
	}
	assert rep.is_valid()
	assert rep.cap() == 4

	rep.add('server.host', 101, 'missing host') or {
		unsafe { err.free() }
		assert false
		return
	}
	rep.add('server.port', 102, 'invalid port') or {
		unsafe { err.free() }
		assert false
		return
	}
	assert !rep.is_valid()
	assert !rep.is_truncated()
	assert rep.len() == 2

	v0 := rep.at(0) or {
		assert false
		return
	}
	assert v0.path == 'server.host'
	assert v0.code == 101
	assert v0.message == 'missing host'

	v1 := rep.at(1) or {
		assert false
		return
	}
	assert v1.path == 'server.port'
	assert v1.code == 102
	assert v1.message == 'invalid port'
	if _ := rep.at(-1) {
		assert false, 'expected rep.at(-1) to be none'
	}
	if _ := rep.at(2) {
		assert false, 'expected rep.at(2) to be none'
	}

	if e := rep.to_error() {
		code := e.code()
		errors.destroy_error(e)
		assert code == err_validation_failed
	} else {
		assert false
	}
}

fn test_report_truncates_atomically_preserving_first() {
	mut rep := new_report(1) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		rep.destroy()
	}
	rep.add('server.host', 101, 'first') or {
		unsafe { err.free() }
		assert false
		return
	}
	if _ := rep.add('server.port', 102, 'second') {
		assert false, 'expected err_report_full'
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_report_full
	}
	assert rep.len() == 1
	assert rep.is_truncated()
	assert !rep.is_valid()
	v0 := rep.at(0) or {
		assert false
		return
	}
	assert v0.path == 'server.host'
	assert v0.code == 101
	assert v0.message == 'first'
}

fn test_violation_validation_and_clone_destroy() {
	bad_utf8 := '\xff\xfe'
	bad_nul := 'a\x00b'
	bad_ctrl := 'a\nb'

	bads := ['', bad_utf8, bad_nul, bad_ctrl]!
	for bad in bads {
		if mut v := new_violation(bad, 1, 'msg') {
			v.destroy()
			assert false, 'expected invalid path rejection'
		} else {
			code := err.code()
			errors.destroy_error(err)
			assert code == err_invalid_path
		}
	}

	mut v := new_violation('a.b', 77, 'hello') or {
		unsafe { err.free() }
		assert false
		return
	}
	mut c := v.clone()
	assert v.path() == 'a.b'
	assert v.code() == 77
	assert v.message() == 'hello'
	vw := v.view()
	assert vw.path == 'a.b'
	assert vw.code == 77
	assert vw.message == 'hello'

	v.destroy()
	v.destroy()
	assert c.path() == 'a.b'
	assert c.message() == 'hello'
	c.destroy()
	c.destroy()
}

fn test_add_error_borrows_caller_error() {
	mut rep := new_report(2) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		rep.destroy()
	}

	e := errors.new_literal(2001, .invalid_input, 'bad input')
	defer {
		errors.destroy_error(e)
	}
	rep.add_error('field.a', e) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert rep.len() == 1
	v := rep.at(0) or {
		assert false
		return
	}
	assert v.path == 'field.a'
	assert v.code == 2001
	assert v.message == 'bad input'
	// Caller still owns e and can read it before defer frees it.
	assert e.code() == 2001
	assert e.msg() == 'bad input'

	nil_err := IError(none)
	defer {
		unsafe { nil_err.free() }
	}
	if _ := rep.add_error('field.b', nil_err) {
		assert false, 'expected none error rejection'
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_validation_failed
	}
}

fn test_check_and_check_all_rules() {
	nil_rule := Rule[SampleConfig](unsafe { nil })
	if mut rep := check(SampleConfig{}, nil_rule, 2) {
		rep.destroy()
		assert false
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_nil_rule
	}

	if mut rep := check(SampleConfig{}, rule_check_min, 0) {
		rep.destroy()
		assert false
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_invalid_limit
	}

	mut ok_rep := check(SampleConfig{ min_val: 1, max_val: 5, name: 'ok' }, rule_check_min, 2) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert ok_rep.is_valid()
	ok_rep.destroy()

	mut rules := []fn (SampleConfig, mut Report) !{cap: 3}
	defer {
		unsafe { rules.free() }
	}
	rules << rule_check_min
	rules << rule_check_max
	rules << rule_check_name

	bad_cfg := SampleConfig{
		min_val: 0
		max_val: -1
		name:    ''
	}
	mut trunc_rep := check_all(bad_cfg, rules, 2) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		trunc_rep.destroy()
	}
	assert trunc_rep.is_truncated()
	assert !trunc_rep.is_valid()
	assert trunc_rep.len() == 2
	v0 := trunc_rep.at(0) or {
		assert false
		return
	}
	v1 := trunc_rep.at(1) or {
		assert false
		return
	}
	assert v0.path == 'min_val'
	assert v1.path == 'max_val'

	mut rules_with_nil := []fn (SampleConfig, mut Report) !{cap: 2}
	defer {
		unsafe { rules_with_nil.free() }
	}
	rules_with_nil << rule_check_min
	rules_with_nil << nil_rule
	if mut r2 := check_all(bad_cfg, rules_with_nil, 4) {
		r2.destroy()
		assert false
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_nil_rule
	}
}

fn test_validation_context_limits_paths_and_into_report() {
	bad_limits := ValidationLimits{
		max_violations: 1
		max_steps:      0
		max_depth:      1
	}
	if mut vc := new_context(bad_limits) {
		vc.destroy()
		assert false
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_invalid_limit
	}

	mut zero_vc := ValidationContext{}
	assert !zero_vc.is_valid()
	if _ := zero_vc.step() {
		assert false
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_uninitialized
	}
	if _ := zero_vc.enter('a') {
		assert false
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_uninitialized
	}
	zero_vc.leave()
	zero_vc.destroy()

	limits := ValidationLimits{
		max_violations: 4
		max_steps:      2
		max_depth:      1
	}
	mut vc := new_context(limits) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		vc.destroy()
	}
	assert vc.is_valid()

	vc.step() or {
		unsafe { err.free() }
		assert false
		return
	}
	vc.step() or {
		unsafe { err.free() }
		assert false
		return
	}
	if _ := vc.step() {
		assert false, 'expected err_step_limit_exceeded'
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_step_limit_exceeded
	}
	assert vc.steps_used() == 2

	if _ := vc.enter('a.b') {
		assert false, 'expected dot in segment to be rejected'
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_invalid_path
	}
	assert vc.depth() == 0

	vc.enter('server') or {
		unsafe { err.free() }
		assert false
		return
	}
	assert vc.depth() == 1
	if _ := vc.enter('tls') {
		assert false, 'expected err_depth_limit_exceeded'
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_depth_limit_exceeded
	}
	assert vc.depth() == 1

	vc.add_violation('host', 11, 'invalid host') or {
		unsafe { err.free() }
		assert false
		return
	}
	vc.leave()
	assert vc.depth() == 0
	vc.leave()
	assert vc.depth() == 0

	vc.enter('client') or {
		unsafe { err.free() }
		assert false
		return
	}
	mut extracted := vc.into_report() or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		extracted.destroy()
	}
	assert !vc.is_valid()
	assert extracted.len() == 1
	v0 := extracted.at(0) or {
		assert false
		return
	}
	assert v0.path == 'server.host'

	if mut rep2 := vc.into_report() {
		rep2.destroy()
		assert false
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_uninitialized
	}
}

fn test_nested_violation_rejection_preserves_existing_report() {
	mut vc := new_context(ValidationLimits{
		max_violations: 1
		max_steps:      1
		max_depth:      1
	})!
	defer {
		vc.destroy()
	}
	vc.enter('server')!
	vc.add_violation('host', 42, 'required')!
	if _ := vc.add_violation('port', 43, 'required') {
		assert false
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_report_full
	}
	report := vc.report()
	assert report.is_truncated()
	assert report.len() == 1
	assert report.at(0)?.path == 'server.host'
}

fn test_cross_field_rules_and_non_mutation() {
	cfg := SampleConfig{
		min_val: 10
		max_val: 5
		name:    ''
	}
	mut rules := []CrossFieldRule[SampleConfig]{cap: 2}
	defer {
		unsafe { rules.free() }
	}
	rules << CrossFieldRule[SampleConfig]{
		name:     'range'
		check_fn: cross_rule_range
	}
	rules << CrossFieldRule[SampleConfig]{
		name:     'nested'
		check_fn: cross_rule_nested
	}
	limits := ValidationLimits{
		max_violations: 4
		max_steps:      4
		max_depth:      2
	}
	mut rep := check_cross_field(cfg, rules, limits) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		rep.destroy()
	}
	assert rep.len() == 2
	assert !rep.is_valid()
	v0 := rep.at(0) or {
		assert false
		return
	}
	v1 := rep.at(1) or {
		assert false
		return
	}
	assert v0.path == 'range'
	assert v1.path == 'server.host'
	assert cfg.min_val == 10
	assert cfg.max_val == 5

	mut bad_rules := []CrossFieldRule[SampleConfig]{cap: 1}
	defer {
		unsafe { bad_rules.free() }
	}
	bad_rules << CrossFieldRule[SampleConfig]{
		name: 'nil'
	}
	if mut r2 := check_cross_field(cfg, bad_rules, limits) {
		r2.destroy()
		assert false
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_nil_rule
	}
}

fn test_boundary_adapters_reuse_types() {
	mut rep := new_report(6) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		rep.destroy()
	}

	bounds := types.range(10, 20) or {
		errors.destroy_error(err)
		assert false
		return
	}
	check_range(mut rep, 'port', 10, bounds) or {
		unsafe { err.free() }
		assert false
		return
	}
	check_range(mut rep, 'port', 20, bounds) or {
		unsafe { err.free() }
		assert false
		return
	}
	check_range(mut rep, 'empty_range', 5, types.Range[int]{}) or {
		unsafe { err.free() }
		assert false
		return
	}
	check_positive(mut rep, 'pos_ok', 1) or {
		unsafe { err.free() }
		assert false
		return
	}
	check_positive(mut rep, 'pos_bad', 0) or {
		unsafe { err.free() }
		assert false
		return
	}
	check_non_empty_string(mut rep, 'str_ok', 'abc') or {
		unsafe { err.free() }
		assert false
		return
	}
	check_non_empty_string(mut rep, 'str_bad', '') or {
		unsafe { err.free() }
		assert false
		return
	}

	assert rep.len() == 4
	v0 := rep.at(0) or {
		assert false
		return
	}
	v1 := rep.at(1) or {
		assert false
		return
	}
	v2 := rep.at(2) or {
		assert false
		return
	}
	v3 := rep.at(3) or {
		assert false
		return
	}
	assert v0.code == types.err_out_of_bounds
	assert v1.code == types.err_out_of_bounds
	assert v2.code == types.err_non_positive
	assert v3.code == types.err_empty_input
}

fn check_sample_ctx(cfg SampleConfig, mut vc ValidationContext) ! {
	vc.enter('cfg')!
	defer {
		vc.leave()
	}
	vc.step()!
	if cfg.min_val <= 0 {
		vc.add_violation('min_val', types.err_non_positive, 'min_val must be positive')!
	}
	vc.step()!
	if cfg.max_val <= 0 {
		vc.add_violation('max_val', types.err_non_positive, 'max_val must be positive')!
	}
	vc.step()!
	if cfg.name.len == 0 {
		vc.add_violation('name', types.err_empty_input, 'name required')!
	}
}

fn test_run_with_context_lifecycle_and_truncation() {
	bad := SampleConfig{
		min_val: 0
		max_val: -1
		name:    ''
	}
	mut rep := run_with_context[SampleConfig](bad, ValidationLimits{
		max_violations: 2
		max_steps:      8
		max_depth:      4
	}, check_sample_ctx) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		rep.destroy()
	}
	assert !rep.is_valid()
	assert rep.is_truncated()
	assert rep.len() == 2
	v0 := rep.at(0) or {
		assert false
		return
	}
	v1 := rep.at(1) or {
		assert false
		return
	}
	assert v0.path == 'cfg.min_val'
	assert v1.path == 'cfg.max_val'

	if mut r2 := run_with_context[SampleConfig](bad, ValidationLimits{
		max_violations: 2
		max_steps:      4
		max_depth:      2
	}, unsafe { nil })
	{
		r2.destroy()
		assert false
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == err_nil_rule
	}
}

fn test_validation_limits_reject_allocation_overflow() {
	// Independent probes without subtracting header overhead: exact division must fail due to +31 overhead.
	div_v := int(u64(max_int) / u64(sizeof(Violation)))
	div_d := int(u64(max_int) / u64(sizeof(string)))

	mut rules := []fn (SampleConfig, mut Report) !{cap: 1}
	rules << rule_check_min
	defer {
		unsafe { rules.free() }
	}

	mut bad_v := []int{cap: 2}
	bad_v << max_int
	bad_v << div_v
	defer {
		unsafe { bad_v.free() }
	}
	for cap_val in bad_v {
		if mut rep := new_report(cap_val) {
			rep.destroy()
			assert false
		} else {
			code := err.code()
			msg := err.msg()
			assert code == err_invalid_limit
			assert msg == 'max_violations exceeds allocation limit'
			errors.destroy_error(err)
		}
		if mut rep := check(SampleConfig{}, rule_check_min, cap_val) {
			rep.destroy()
			assert false
		} else {
			code := err.code()
			msg := err.msg()
			assert code == err_invalid_limit
			assert msg == 'max_violations exceeds allocation limit'
			errors.destroy_error(err)
		}
		if mut rep := check_all(SampleConfig{}, rules, cap_val) {
			rep.destroy()
			assert false
		} else {
			code := err.code()
			msg := err.msg()
			assert code == err_invalid_limit
			assert msg == 'max_violations exceeds allocation limit'
			errors.destroy_error(err)
		}
		if mut vc := new_context(ValidationLimits{
			max_violations: cap_val
			max_steps:      4
			max_depth:      4
		}) {
			vc.destroy()
			assert false
		} else {
			code := err.code()
			errors.destroy_error(err)
			assert code == err_invalid_limit
		}
	}

	mut bad_d := []int{cap: 2}
	bad_d << max_int
	bad_d << div_d
	defer {
		unsafe { bad_d.free() }
	}
	for depth_val in bad_d {
		if mut vc := new_context(ValidationLimits{
			max_violations: 4
			max_steps:      4
			max_depth:      depth_val
		}) {
			vc.destroy()
			assert false
		} else {
			code := err.code()
			errors.destroy_error(err)
			assert code == err_invalid_limit
		}
	}
}
