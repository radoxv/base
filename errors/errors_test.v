module errors

import os

fn free_owned_str(s string) {
	if s != '' {
		unsafe { s.free() }
	}
}

fn test_code_roundtrip_and_names() {
	codes := [
		Code.unknown,
		.invalid_input,
		.not_found,
		.closed,
		.canceled,
		.timeout,
		.conflict,
		.unavailable,
		.limit_exceeded,
		.unsupported,
		.corrupt,
		.internal,
	]!
	expected_ints := [0, 2001, 2002, 2003, 2004, 2005, 2006, 2007, 2008, 2009, 2010, 2011]!
	expected_names := [
		'unknown',
		'invalid_input',
		'not_found',
		'closed',
		'canceled',
		'timeout',
		'conflict',
		'unavailable',
		'limit_exceeded',
		'unsupported',
		'corrupt',
		'internal',
	]!
	assert codes.len == expected_ints.len
	assert codes.len == expected_names.len
	for i in 0 .. codes.len {
		c := codes[i]
		assert c.int() == expected_ints[i]
		assert code_from_int(c.int()) == c
		assert code_name(c) == expected_names[i]
	}
	assert code_from_int(9999) == .unknown
	assert code_from_int(-1) == .unknown
}

fn test_invalid_field_error_contract() {
	err := invalid('port', 'out of range')
	defer {
		destroy_error(err)
	}
	assert code_of(err) == 2001
	assert category_of(err) == .invalid_input
	assert err.msg() == 'out of range'
	assert field_count_of(err) == 1
	fv := field_at_of(err, 0) or {
		assert false
		return
	}
	assert fv.key == 'field'
	assert fv.value == 'port'
	assert !fv.redacted
	if _ := field_at_of(err, -1) {
		assert false
	}
	if _ := field_at_of(err, 1) {
		assert false
	}
}

fn test_secret_field_and_policy_redaction() {
	mut sk1 := ['token', 'PASSWORD', 'secret']
	defer {
		sk1.clear()
		unsafe { sk1.free() }
	}
	pol := RedactionPolicy{
		sensitive_keys: sk1
		replacement:    '[MASKED]'
	}
	mut sf := secret_field('api_token', pol) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert sf.key() == 'api_token'
	assert sf.value() == '[MASKED]'
	assert sf.is_redacted()
	sf.destroy()
	sf.destroy()

	mut sk2 := ['password']
	defer {
		sk2.clear()
		unsafe { sk2.free() }
	}
	pol_hidden := RedactionPolicy{
		sensitive_keys: sk2
		replacement:    '[HIDDEN]'
	}
	mut matched := field_with_policy('db_PASSWORD_hash', 'hunter2', pol_hidden) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert matched.key() == 'db_PASSWORD_hash'
	assert matched.value() == '[HIDDEN]'
	assert matched.is_redacted()
	assert !matched.value().contains('hunter2')
	matched.destroy()

	mut plain := field_with_policy('db_host', 'localhost', pol_hidden) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert plain.key() == 'db_host'
	assert plain.value() == 'localhost'
	assert !plain.is_redacted()
	plain.destroy()
}

fn test_invalid_redaction_policies_fail_closed() {
	mut sk1 := ['token']
	defer {
		sk1.clear()
		unsafe { sk1.free() }
	}
	bad_empty_rep := RedactionPolicy{
		sensitive_keys: sk1
		replacement:    ''
	}
	if mut f := secret_field('api_token', bad_empty_rep) {
		f.destroy()
		assert false
	} else {
		assert code_of(err) == 2001
		destroy_error(err)
	}

	bad_no_keys := RedactionPolicy{
		sensitive_keys: []string{}
		replacement:    '[X]'
	}
	if mut f := field_with_policy('k', 'v', bad_no_keys) {
		f.destroy()
		assert false
	} else {
		assert code_of(err) == 2001
		destroy_error(err)
	}

	mut sk2 := ['token', '']
	defer {
		sk2.clear()
		unsafe { sk2.free() }
	}
	bad_empty_pat := RedactionPolicy{
		sensitive_keys: sk2
		replacement:    '[X]'
	}
	if mut f := field_with_policy('k', 'v', bad_empty_pat) {
		f.destroy()
		assert false
	} else {
		assert code_of(err) == 2001
		destroy_error(err)
	}
}

fn test_with_fields_and_format_safe() {
	mut sk := ['secret']
	defer {
		sk.clear()
		unsafe { sk.free() }
	}
	pol := RedactionPolicy{
		sensitive_keys: sk
		replacement:    '[REDACTED]'
	}
	mut f1 := field('user', 'alice')
	mut f2 := secret_field('client_secret', pol) or {
		f1.destroy()
		unsafe { err.free() }
		assert false
		return
	}
	mut f3 := field_with_policy('api_Secret_key', 'supersecret123', pol) or {
		f1.destroy()
		f2.destroy()
		unsafe { err.free() }
		assert false
		return
	}
	mut input_fields := []Field{cap: 3}
	input_fields << f1
	input_fields << f2
	input_fields << f3

	err := with_fields(Code.conflict.int(), .conflict, 'duplicate session', input_fields)
	// Caller still owns input_fields and must free them independently of err.
	for i in 0 .. input_fields.len {
		input_fields[i].destroy()
	}
	unsafe { input_fields.free() }

	defer {
		destroy_error(err)
	}
	assert code_of(err) == 2006
	assert category_of(err) == .conflict
	assert field_count_of(err) == 3
	if err is StructuredError {
		formatted := err.format_safe()
		assert formatted == '[2006] duplicate session (user=alice, client_secret=[REDACTED], api_Secret_key=[REDACTED])'
		assert !formatted.contains('supersecret123')
		free_owned_str(formatted)
	} else {
		assert false
	}

	plain_err := new_categorized(-42, .internal, 'negative code')
	defer {
		destroy_error(plain_err)
	}
	if plain_err is StructuredError {
		formatted := plain_err.format_safe()
		assert formatted == '[-42] negative code'
		free_owned_str(formatted)
	} else {
		assert false
	}
}

fn test_wrap_three_levels_and_causal_helpers() {
	e1 := new_categorized(2005, .timeout, 'dial timed out')
	e2 := wrap_with_code(e1, 2007, .unavailable, 'backend unreachable')
	e3 := wrap_with_code(e2, 2011, .internal, 'request failed')
	defer {
		destroy_error(e3)
	}

	assert code_of(e3) == 2011
	assert category_of(e3) == .internal
	c2 := cause_of(e3) or {
		assert false
		return
	}
	assert code_of(c2) == 2007
	assert category_of(c2) == .unavailable

	root := root_cause(e3)
	assert code_of(root) == 2005
	assert category_of(root) == .timeout
	assert root.msg() == 'dial timed out'

	assert has_code(e3, 2005)
	assert has_code(e3, 2007)
	assert has_code(e3, 2011)
	assert !has_code(e3, 2001)

	assert has_category(e3, .timeout)
	assert has_category(e3, .unavailable)
	assert has_category(e3, .internal)
	assert !has_category(e3, .corrupt)
}

fn test_wrap_none_and_message_error_cause() {
	no_cause := wrap_with_code(none, 2002, .not_found, 'missing')
	defer {
		destroy_error(no_cause)
	}
	if _ := cause_of(no_cause) {
		assert false
	}
	assert code_of(root_cause(no_cause)) == 2002

	lit := new_literal(2003, .closed, 'already closed')
	wrapped_lit := wrap(lit, 'while flushing')
	defer {
		destroy_error(wrapped_lit)
	}
	assert code_of(wrapped_lit) == 2003
	assert category_of(wrapped_lit) == .closed
	assert code_of(root_cause(wrapped_lit)) == 2003

	msg_err := error('static message error')
	wrapped_msg := wrap_with_code(msg_err, 2010, .corrupt, 'parse failed')
	defer {
		destroy_error(wrapped_msg)
	}
	assert root_cause(wrapped_msg).msg() == 'static message error'
	assert has_code(wrapped_msg, 2010)

	destroy_error(none)
}

fn test_deep_cause_chain_64_levels() {
	mut cur := new(2001, 'root')
	for i in 1 .. max_cause_depth {
		cur = wrap_with_code(cur, 2001 + (i % 10), code_from_int(2001 + (i % 10)), 'layer')
	}
	defer {
		destroy_error(cur)
	}
	root := root_cause(cur)
	assert root.msg() == 'root'
	assert code_of(root) == 2001
	assert has_code(cur, 2001)
}

fn test_deep_cause_chain_75_levels_and_sentinel_guard() {
	// Chain exceeding max_cause_depth (64) must still free every node under -gc none (0 leaks).
	mut cur := error_with_code('leaf literal', 2010)
	for i in 0 .. 75 {
		cur = wrap_with_code(cur, 2001 + (i % 10), code_from_int(2001 + (i % 10)), 'deep-layer')
	}
	destroy_error(cur)
	// error_sentinel must never be freed (no bad-free under ASan).
	destroy_error(error_sentinel)
	destroy_error_payload(error_sentinel)
}

fn test_error_group_lifecycle_and_overflow() {
	if mut bad := new_group(0) {
		bad.destroy()
		assert false
	} else {
		assert code_of(err) == 2001
		destroy_error(err)
	}

	if mut bad_neg := new_group(-3) {
		bad_neg.destroy()
		assert false
	} else {
		assert code_of(err) == 2001
		destroy_error(err)
	}

	mut uninit := ErrorGroup{}
	e_uninit := new(2001, 'x')
	uninit.add(e_uninit) or {
		assert code_of(err) == 2001
		unsafe { err.free() }
		destroy_error(e_uninit)
	}

	mut g := new_group(2) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		g.destroy()
	}
	assert g.is_empty()
	assert g.cap() == 2
	assert g.len() == 0
	if _ := g.code_at(0) {
		assert false
	}
	if _ := g.msg_at(-1) {
		assert false
	}

	g.add(none) or {
		assert code_of(err) == 2001
		unsafe { err.free() }
	}

	e1 := new(2001, 'first')
	e2 := new(2002, 'second')
	e3 := new(2003, 'third')

	g.add(e1) or {
		unsafe { err.free() }
		destroy_error(e1)
		destroy_error(e2)
		destroy_error(e3)
		assert false
		return
	}
	g.add(e2) or {
		unsafe { err.free() }
		destroy_error(e2)
		destroy_error(e3)
		assert false
		return
	}
	if _ := g.add(e3) {
		assert false
	} else {
		assert code_of(err) == 2008
		destroy_error(err)
		// Caller retains ownership of rejected e3.
		destroy_error(e3)
	}

	assert g.len() == 2
	assert !g.is_empty()
	assert g.code_at(0) or { 0 } == 2001
	assert g.code_at(1) or { 0 } == 2002
	assert g.msg_at(0) or { '' } == 'first'
	assert g.msg_at(1) or { '' } == 'second'
	if _ := g.code_at(2) {
		assert false
	}
	if _ := g.msg_at(2) {
		assert false
	}

	g.destroy()
	g.destroy()
}

fn test_format_safe_free_and_destroy_fields() {
	mut keys := []string{cap: 1}
	keys << 'token'
	defer {
		keys.clear()
		unsafe { keys.free() }
	}
	policy := RedactionPolicy{
		sensitive_keys: keys
		replacement:    '[MASKED]'
	}
	mut fields := []Field{cap: 2}
	fields << field('service', 'api')
	fields << secret_field('api_token', policy) or {
		unsafe { err.free() }
		assert false
		return
	}
	se := with_fields(2001, .invalid_input, 'bad auth', fields)
	destroy_fields(mut fields)
	destroy_fields(mut fields) // idempotent
	assert fields.len == 0

	s1 := format_safe(se)
	destroy_error(se)
	assert s1 == '[2001] bad auth (service=api, api_token=[MASKED])'
	unsafe { s1.free() }

	plain := error_with_code('plain failure', 2002)
	s2 := format_safe(plain)
	destroy_error(plain)
	assert s2 == '[2002] plain failure'
	unsafe { s2.free() }

	assert format_safe(none) == ''
}

fn test_format_safe_min_int_exact() {
	want := if sizeof(int) == 8 { '[-9223372036854775808] min' } else { '[-2147483648] min' }
	e := new_literal(min_int, .internal, 'min')
	defer {
		destroy_error(e)
	}
	s := format_safe(e)
	defer {
		free_owned_str(s)
	}
	assert s == want

	plain := error_with_code('min', min_int)
	defer {
		destroy_error(plain)
	}
	s_plain := format_safe(plain)
	defer {
		free_owned_str(s_plain)
	}
	assert s_plain == want
}

fn test_cause_chain_exact_max_depth_64_parity() {
	mut cur := new_categorized(2005, .timeout, 'root-at-64')
	for _ in 0 .. max_cause_depth {
		cur = wrap_with_code(cur, 2011, .internal, 'layer')
	}
	defer {
		destroy_error(cur)
	}
	rc := root_cause(cur)
	assert code_of(rc) == 2005
	assert category_of(rc) == .timeout
	assert has_code(cur, 2005)
	assert has_category(cur, .timeout)
}

fn test_destroy_owned_message_error_frees_os_error_box_and_message() {
	msg := 'owned diagnostic'.clone()
	err := os.error_posix(code: 2, msg: msg)
	assert err is MessageError
	assert err.code() == 2
	assert err.msg() == 'owned diagnostic'
	destroy_owned_message_error(err)
	destroy_owned_message_error(none)
	destroy_owned_message_error(error_sentinel)

	literal := error_with_code('literal diagnostic', 2)
	assert literal.msg() == 'literal diagnostic'
	destroy_error(literal)
}

fn test_destroy_error_payload_is_idempotent() {
	mut fields := []Field{cap: 1}
	fields << field('k', 'v')
	inner := new(2002, 'inner owned')
	outer := wrap_with_code(inner, 2011, .internal, 'outer owned')
	destroy_error_payload(outer)
	assert outer.msg() == ''
	assert cause_of(outer) == none
	destroy_error_payload(outer)
	destroy_error(outer)

	with_f := with_fields(2001, .invalid_input, 'with fields', fields)
	destroy_fields(mut fields)
	destroy_error_payload(with_f)
	assert with_f.msg() == ''
	assert field_count_of(with_f) == 0
	destroy_error_payload(with_f)
	destroy_error(with_f)
}

fn test_new_group_rejects_allocation_overflow() {
	// Independent probe without subtracting header overhead: exact division must fail due to +31 overhead.
	div_items := int(u64(max_int) / u64(sizeof(IError)))
	mut bad_caps := []int{cap: 3}
	bad_caps << max_int
	bad_caps << div_items
	if sizeof(int) == 8 {
		bad_caps << int(u64(1) << 60)
	}
	defer {
		unsafe { bad_caps.free() }
	}
	for bad in bad_caps {
		if mut g := new_group(bad) {
			g.destroy()
			assert false, 'expected new_group overflow rejection'
		} else {
			assert code_of(err) == Code.invalid_input.int()
			destroy_error(err)
		}
	}
}
