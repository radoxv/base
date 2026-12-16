module types

import base.errors
import math

struct UserTag {}

struct OrderTag {}

fn expect_err_code(err IError, expected int) {
	code := err.code()
	category := errors.category_of(err)
	errors.destroy_error(err)
	assert code == expected
	assert category == .invalid_input
}

fn take_typed_id(u TypedId[UserTag]) string {
	return u.value()
}

fn test_typed_id_valid_and_lifecycle() {
	mut uid := id[UserTag]('user-42') or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert uid.is_valid()
	assert uid.value() == 'user-42'
	assert take_typed_id(uid) == 'user-42'

	// Phantom tag separation: TypedId[OrderTag] is a distinct type from TypedId[UserTag].
	mut oid := id[OrderTag]('order-42') or {
		errors.destroy_error(err)
		uid.destroy()
		assert false
		return
	}
	assert oid.is_valid()
	assert oid.value() == 'order-42'

	mut cloned := uid.clone()
	assert cloned.is_valid()
	assert cloned.value() == 'user-42'

	uid.destroy()
	uid.destroy()
	assert !uid.is_valid()
	assert uid.value() == ''
	assert cloned.value() == 'user-42'

	cloned.destroy()
	oid.destroy()

	zero_id := TypedId[UserTag]{}
	assert !zero_id.is_valid()
	assert zero_id.value() == ''
}

fn test_typed_id_rejections() {
	if _ := id[UserTag]('') {
		assert false
	} else {
		expect_err_code(err, err_empty_input)
	}

	if _ := id[UserTag]('bad\nid') {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	if _ := id[UserTag]('bad\x00id') {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	if _ := id[UserTag]('bad\x7fid') {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	bad_utf8 := '\xff\xfe'
	if _ := id[UserTag](bad_utf8) {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}
}

fn test_positive_int() {
	a := positive(40) or {
		errors.destroy_error(err)
		assert false
		return
	}
	b := positive(2) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert a.is_valid()
	assert a.value() == 40
	sum := a.checked_add(b) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert sum.value() == 42

	if _ := positive(0) {
		assert false
	} else {
		expect_err_code(err, err_non_positive)
	}
	if _ := positive(-7) {
		assert false
	} else {
		expect_err_code(err, err_non_positive)
	}

	max_p := positive(max_i64) or {
		errors.destroy_error(err)
		assert false
		return
	}
	one_p := positive(1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := max_p.checked_add(one_p) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}

	zero_p := PositiveInt{}
	assert !zero_p.is_valid()
	assert zero_p.value() == 0
	if _ := zero_p.checked_add(one_p) {
		assert false
	} else {
		expect_err_code(err, err_non_positive)
	}
	if _ := one_p.checked_add(zero_p) {
		assert false
	} else {
		expect_err_code(err, err_non_positive)
	}
}

fn test_non_empty_string_utf8_and_lifecycle() {
	mut s := non_empty_string('caffè') or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert s.is_valid()
	assert s.value() == 'caffè'
	assert s.len_bytes() == 6
	assert s.len_runes() == 5

	mut cloned := s.clone()
	assert cloned.len_bytes() == 6
	assert cloned.len_runes() == 5
	s.destroy()
	s.destroy()
	assert !s.is_valid()
	assert cloned.value() == 'caffè'
	cloned.destroy()

	mut emoji := non_empty_string('🚀a') or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert emoji.len_bytes() == 5
	assert emoji.len_runes() == 2
	emoji.destroy()

	mut trimmed := non_empty_trimmed_string('  hi\t') or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert trimmed.value() == '  hi\t'
	assert trimmed.len_bytes() == 5
	assert trimmed.len_runes() == 5
	trimmed.destroy()

	zero_s := NonEmptyString{}
	assert !zero_s.is_valid()
	assert zero_s.len_bytes() == 0
	assert zero_s.len_runes() == 0
}

fn test_non_empty_string_rejections() {
	if _ := non_empty_string('') {
		assert false
	} else {
		expect_err_code(err, err_empty_input)
	}

	if _ := non_empty_trimmed_string('') {
		assert false
	} else {
		expect_err_code(err, err_empty_input)
	}

	if _ := non_empty_trimmed_string(' \t\n\r\x0b\x0c ') {
		assert false
	} else {
		expect_err_code(err, err_empty_input)
	}

	// Invalid UTF-8 cases: bare continuation, overlong, surrogate, > U+10FFFF, truncated.
	mut invalid_cases := [
		'\x80',
		'\xc0\xaf',
		'\xe0\x80\xaf',
		'\xed\xa0\x80',
		'\xed\xbf\xbf',
		'\xf0\x80\x80\xaf',
		'\xf4\x90\x80\x80',
		'\xf0\x9f\x9a',
	]
	for bad in invalid_cases {
		if _ := non_empty_string(bad) {
			assert false
		} else {
			expect_err_code(err, err_invalid_input)
		}
		if _ := non_empty_trimmed_string(bad) {
			assert false
		} else {
			expect_err_code(err, err_invalid_input)
		}
	}
	invalid_cases.clear()
	unsafe { invalid_cases.free() }
}

fn test_non_empty_array_ops_and_atomicity() {
	empty_src := []int{}
	if _ := non_empty(empty_src) {
		assert false
	} else {
		expect_err_code(err, err_empty_input)
	}

	src_init := [10, 20]
	mut arr := non_empty(src_init) or {
		errors.destroy_error(err)
		unsafe {
			src_init.free()
		}
		assert false
		return
	}
	unsafe { src_init.free() }
	defer {
		arr.destroy()
	}
	assert arr.is_valid()
	assert arr.len() == 2
	assert arr.first() or { -1 } == 10
	assert arr.last() or { -1 } == 20
	assert arr.at(1) or { -1 } == 20
	assert arr.at(-1) == none
	assert arr.at(2) == none

	arr.push(30) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert arr.len() == 3

	// Failed set must leave state unchanged.
	if _ := arr.set(99, 999) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	if _ := arr.set(-1, 999) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	assert arr.len() == 3
	assert arr.at(0) or { -1 } == 10
	assert arr.at(1) or { -1 } == 20
	assert arr.at(2) or { -1 } == 30

	arr.set(1, 25) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert arr.at(1) or { -1 } == 25

	mut small_dst := []int{len: 2}
	if _ := arr.copy_into(mut small_dst) {
		unsafe { small_dst.free() }
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	unsafe { small_dst.free() }

	mut dst := []int{len: 3}
	copied := arr.copy_into(mut dst) or {
		errors.destroy_error(err)
		unsafe { dst.free() }
		assert false
		return
	}
	assert copied == 3
	assert dst[0] == 10 && dst[1] == 25 && dst[2] == 30
	unsafe { dst.free() }

	rest_init := [2, 3]
	mut from_first := non_empty_from_first(1, rest_init) or {
		errors.destroy_error(err)
		unsafe {
			rest_init.free()
		}
		assert false
		return
	}
	unsafe { rest_init.free() }
	assert from_first.len() == 3
	assert from_first.first() or { -1 } == 1
	assert from_first.last() or { -1 } == 3
	from_first.destroy()
	from_first.destroy()

	// Zero-value NonEmptyArray[int]
	mut zero_arr := NonEmptyArray[int]{}
	assert !zero_arr.is_valid()
	assert zero_arr.len() == 0
	assert zero_arr.first() == none
	assert zero_arr.last() == none
	assert zero_arr.at(0) == none
	if _ := zero_arr.push(1) {
		assert false
	} else {
		expect_err_code(err, err_empty_input)
	}
	if _ := zero_arr.set(0, 1) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	mut zero_dst := []int{len: 1}
	if _ := zero_arr.copy_into(mut zero_dst) {
		unsafe { zero_dst.free() }
		assert false
	} else {
		expect_err_code(err, err_empty_input)
	}
	unsafe { zero_dst.free() }
}

fn test_non_empty_array_string_ownership_and_growth() {
	mut owned := [
		'alpha'.clone(),
		'beta'.clone(),
		'gamma'.clone(),
		'delta'.clone(),
		'epsilon'.clone(),
	]

	mut src := []string{len: 2}
	src[0] = owned[0]
	src[1] = owned[1]

	mut arr := non_empty(src) or {
		errors.destroy_error(err)
		unsafe {
			src.clear()
			src.free()
			owned.free()
		}
		assert false
		return
	}
	// Grow across multiple capacity doublings (2 -> 4 -> 8).
	arr.push(owned[2]) or {
		errors.destroy_error(err)
		unsafe {
			src.clear()
			src.free()
			owned.free()
		}
		assert false
		return
	}
	arr.push(owned[3]) or {
		errors.destroy_error(err)
		unsafe {
			src.clear()
			src.free()
			owned.free()
		}
		assert false
		return
	}
	arr.push(owned[4]) or {
		errors.destroy_error(err)
		unsafe {
			src.clear()
			src.free()
			owned.free()
		}
		assert false
		return
	}
	assert arr.len() == 5
	assert arr.last() or { '' } == 'epsilon'

	// destroy() must free only backing storage and never free caller-owned strings.
	arr.destroy()
	arr.destroy()

	assert owned[0] == 'alpha'
	assert owned[1] == 'beta'
	assert owned[2] == 'gamma'
	assert owned[3] == 'delta'
	assert owned[4] == 'epsilon'

	unsafe {
		src.clear()
		src.free()
		owned.free()
	}
}

fn test_range_and_span_i64() {
	r := range[i64](1, 5) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert r.is_valid()
	assert r.start() == 1
	assert r.end() == 5
	assert !r.is_empty()
	assert r.contains(1)
	assert r.contains(4)
	assert !r.contains(5)
	s := span_i64(r) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert s == 4

	if _ := range[i64](10, 2) {
		assert false
	} else {
		expect_err_code(err, err_invalid_range)
	}

	// Negative-to-positive span and overflow boundaries.
	r_neg := range[i64](-10, 10) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert (span_i64(r_neg) or {
		errors.destroy_error(err)
		assert false
		return
	}) == 20

	r_max := range[i64](min_i64, -1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert (span_i64(r_max) or {
		errors.destroy_error(err)
		assert false
		return
	}) == max_i64

	r_ovf1 := range[i64](min_i64, 0) or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := span_i64(r_ovf1) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}

	r_ovf2 := range[i64](min_i64, max_i64) or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := span_i64(r_ovf2) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}

	if _ := span_i64(Range[i64]{ lo: 10, hi: 2 }) {
		assert false
	} else {
		expect_err_code(err, err_invalid_range)
	}

	// Float NaN and +/-Inf rejections for both f32 and f64.
	nan64 := math.nan()
	pinf64 := math.inf(1)
	ninf64 := math.inf(-1)
	for bad in [nan64, pinf64, ninf64] {
		if _ := range[f64](bad, 1.0) {
			assert false
		} else {
			expect_err_code(err, err_nan_or_inf)
		}
		if _ := range[f64](0.0, bad) {
			assert false
		} else {
			expect_err_code(err, err_nan_or_inf)
		}
		bad32 := f32(bad)
		if _ := range[f32](bad32, 1.0) {
			assert false
		} else {
			expect_err_code(err, err_nan_or_inf)
		}
		if _ := range[f32](0.0, bad32) {
			assert false
		} else {
			expect_err_code(err, err_nan_or_inf)
		}
	}

	// Zero value Range[int]{} is valid empty [0, 0).
	zr := Range[int]{}
	assert zr.is_valid()
	assert zr.is_empty()
	assert !zr.contains(0)
	assert !zr.overlaps(zr)
	assert zr.intersect(zr) == none
}

fn test_bounded() {
	b := bounded[int](5, 1, 10) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert b.is_valid()
	assert b.min() == 1
	assert b.max() == 10
	assert (b.value() or {
		errors.destroy_error(err)
		assert false
		return
	}) == 5

	b2 := b.with_value(10) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert (b2.value() or {
		errors.destroy_error(err)
		assert false
		return
	}) == 10

	if _ := b.with_value(11) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}

	if _ := bounded[int](5, 10, 1) {
		assert false
	} else {
		expect_err_code(err, err_invalid_range)
	}

	if _ := bounded[int](0, 1, 10) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}

	// Zero value fails closed.
	zb := Bounded[int]{}
	assert !zb.is_valid()
	if _ := zb.value() {
		assert false
	} else {
		expect_err_code(err, err_validation_failed)
	}
	if _ := zb.with_value(5) {
		assert false
	} else {
		expect_err_code(err, err_validation_failed)
	}

	// Float NaN and +/-Inf in value, min, or max for f32 and f64.
	nan64 := math.nan()
	pinf64 := math.inf(1)
	ninf64 := math.inf(-1)
	for bad in [nan64, pinf64, ninf64] {
		if _ := bounded[f64](bad, 0.0, 10.0) {
			assert false
		} else {
			expect_err_code(err, err_nan_or_inf)
		}
		if _ := bounded[f64](5.0, bad, 10.0) {
			assert false
		} else {
			expect_err_code(err, err_nan_or_inf)
		}
		if _ := bounded[f64](5.0, 0.0, bad) {
			assert false
		} else {
			expect_err_code(err, err_nan_or_inf)
		}
		bad32 := f32(bad)
		if _ := bounded[f32](bad32, 0.0, 10.0) {
			assert false
		} else {
			expect_err_code(err, err_nan_or_inf)
		}
		if _ := bounded[f32](5.0, bad32, 10.0) {
			assert false
		} else {
			expect_err_code(err, err_nan_or_inf)
		}
		if _ := bounded[f32](5.0, 0.0, bad32) {
			assert false
		} else {
			expect_err_code(err, err_nan_or_inf)
		}
	}
}

fn is_even(v int) bool {
	return v % 2 == 0
}

fn check_positive_custom(v int) ! {
	if v <= 0 {
		return error_with_code('custom not positive', 2099)
	}
}

fn test_validated() {
	v := validated[int](42, is_even) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert v.is_valid()
	assert (v.value() or {
		errors.destroy_error(err)
		assert false
		return
	}) == 42

	if _ := validated[int](41, is_even) {
		assert false
	} else {
		expect_err_code(err, err_validation_failed)
	}

	if _ := validated[int](42, unsafe { nil }) {
		assert false
	} else {
		expect_err_code(err, err_validation_failed)
	}

	vw := validated_with[int](7, check_positive_custom) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert vw.is_valid()
	assert (vw.value() or {
		errors.destroy_error(err)
		assert false
		return
	}) == 7

	if _ := validated_with[int](-3, check_positive_custom) {
		assert false
	} else {
		code := err.code()
		errors.destroy_error(err)
		assert code == 2099
	}

	if _ := validated_with[int](7, unsafe { nil }) {
		assert false
	} else {
		expect_err_code(err, err_validation_failed)
	}

	zv := Validated[int]{}
	assert !zv.is_valid()
	if _ := zv.value() {
		assert false
	} else {
		expect_err_code(err, err_validation_failed)
	}
}

fn test_positive_int_checked_value() {
	p := positive(7) or {
		errors.destroy_error(err)
		assert false
		return
	}
	v := p.checked_value() or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert v == 7

	z := PositiveInt{}
	assert !z.is_valid()
	if _ := z.checked_value() {
		assert false
	} else {
		expect_err_code(err, err_validation_failed)
	}
}

fn test_non_empty_array_max_cap_allocation_bound() {
	cap_int := max_non_empty_cap[int]()
	assert cap_int > 0
	assert u64(cap_int) * u64(sizeof(int)) + u64(31) <= u64(max_int)
	assert (u64(cap_int) + u64(1)) * u64(sizeof(int)) + u64(31) > u64(max_int)

	cap_str := max_non_empty_cap[string]()
	assert cap_str > 0
	assert u64(cap_str) * u64(sizeof(string)) + u64(31) <= u64(max_int)
	assert (u64(cap_str) + u64(1)) * u64(sizeof(string)) + u64(31) > u64(max_int)
}
