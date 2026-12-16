module clock

import time
import base.context

fn expect_err_code(err IError, expected int) {
	code := err.code()
	unsafe { err.free() }
	assert code == expected
}

fn test_digit_parsers_reject_out_of_range_offsets() {
	for pos in [-1, max_int]! {
		if _ := parse_2_digits('12', pos) {
			assert false
		} else {
			expect_err_code(err, err_invalid_timestamp)
		}
		if _ := parse_4_digits('2026', pos) {
			assert false
		} else {
			expect_err_code(err, err_invalid_timestamp)
		}
	}
}

fn test_rfc3339_roundtrip_positive_offset_and_frac_digits() {
	input := '2026-12-08T16:30:45.100+02:00'
	ts := parse(input) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert ts.is_valid()
	assert ts.offset_minutes() == 120
	assert ts.offset_kind() == .fixed_offset
	assert ts.frac_digits() == 3
	assert ts.nanoseconds() == 100_000_000

	utc_ts := ts.to_utc() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert ts.equals_instant(utc_ts)

	formatted := ts.format_rfc3339() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert formatted == input
	unsafe { formatted.free() }

	formatted_utc := ts.format_rfc3339_utc() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert formatted_utc == '2026-12-08T14:30:45.100Z'
	unsafe { formatted_utc.free() }
}

fn test_rfc3339_unknown_local_minus_zero_offset() {
	input := '2024-02-29T23:59:59.1-00:00'
	ts := parse(input) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert ts.offset_minutes() == 0
	assert ts.offset_kind() == .unknown_local
	assert ts.frac_digits() == 1
	assert ts.nanoseconds() == 100_000_000

	formatted := ts.format_rfc3339() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert formatted == input
	unsafe { formatted.free() }

	formatted_utc := ts.format_rfc3339_utc() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert formatted_utc == '2024-02-29T23:59:59.1Z'
	unsafe { formatted_utc.free() }
}

fn test_rfc3339_epoch_and_offsets_and_fractions() {
	epoch := parse('1970-01-01T00:00:00Z') or {
		unsafe { err.free() }
		assert false
		return
	}
	assert epoch.unix_seconds() == 0
	assert epoch.nanoseconds() == 0
	assert epoch.offset_kind() == .utc_z
	assert epoch.frac_digits() == 0

	// Lowercase 't' and 'z' parse and format canonically uppercase.
	lower := parse('1970-01-01t00:00:00.123456789z') or {
		unsafe { err.free() }
		assert false
		return
	}
	assert lower.unix_seconds() == 0
	assert lower.nanoseconds() == 123_456_789
	assert lower.frac_digits() == 9
	fmt_lower := lower.format_rfc3339() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert fmt_lower == '1970-01-01T00:00:00.123456789Z'
	unsafe { fmt_lower.free() }

	// +00:00 preserves fixed_offset.
	plus_zero := parse('2000-02-29T12:00:00+00:00') or {
		unsafe { err.free() }
		assert false
		return
	}
	assert plus_zero.offset_kind() == .fixed_offset
	assert plus_zero.offset_minutes() == 0
	fmt_pz := plus_zero.format_rfc3339() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert fmt_pz == '2000-02-29T12:00:00+00:00'
	unsafe { fmt_pz.free() }

	// Negative offset -05:30.
	neg_off := parse('2026-01-15T04:30:00.05-05:30') or {
		unsafe { err.free() }
		assert false
		return
	}
	assert neg_off.offset_minutes() == -330
	assert neg_off.frac_digits() == 2
	assert neg_off.nanoseconds() == 50_000_000
	fmt_neg_utc := neg_off.format_rfc3339_utc() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert fmt_neg_utc == '2026-01-15T10:00:00.05Z'
	unsafe { fmt_neg_utc.free() }
}

fn test_rfc3339_rejections_and_zero_timestamp() {
	mut bad_timestamps := [
		'',
		'2023-02-29T12:00:00Z',
		'1900-02-29T12:00:00Z',
		'2026-12-08T23:59:60Z',
		'2026-12-08 12:00:00Z',
		'2026-13-01T12:00:00Z',
		'2026-00-01T12:00:00Z',
		'2026-04-31T12:00:00Z',
		'2026-01-01T24:00:00Z',
		'2026-01-01T12:60:00Z',
		'2026-01-01T12:00:00.Z',
		'2026-01-01T12:00:00.1234567890Z',
		'2026-01-01T12:00:00Zextra',
		'2026-01-01T12:00:00',
		'2026-01-01T12:00:00+02:00extra',
	]
	for s in bad_timestamps {
		if _ := parse(s) {
			assert false
		} else {
			expect_err_code(err, err_invalid_timestamp)
		}
	}
	bad_timestamps.clear()
	unsafe { bad_timestamps.free() }

	// Out-of-range offset 24:00 or +00:60 -> err_invalid_offset.
	if _ := parse('2026-01-01T12:00:00+24:00') {
		assert false
	} else {
		expect_err_code(err, err_invalid_offset)
	}
	if _ := parse('2026-01-01T12:00:00-00:60') {
		assert false
	} else {
		expect_err_code(err, err_invalid_offset)
	}

	// Zero-value Timestamp{} fails closed.
	zero_ts := Timestamp{}
	assert !zero_ts.is_valid()
	if s := zero_ts.format_rfc3339() {
		unsafe { s.free() }
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}
	if s := zero_ts.format_rfc3339_utc() {
		unsafe { s.free() }
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}
	if _ := zero_ts.to_utc() {
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}
	if _ := zero_ts.to_v_time() {
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}
}

fn test_new_timestamp_and_v_time_conversions() {
	if _ := new_timestamp(0, 0, 0, .utc_z, 0, .unset) {
		assert false
	} else {
		expect_err_code(err, err_invalid_source)
	}
	if _ := new_timestamp(0, -1, 0, .utc_z, 0, .manual) {
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}
	if _ := new_timestamp(0, 1_000_000_000, 0, .utc_z, 0, .manual) {
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}
	if _ := new_timestamp(0, 0, 0, .utc_z, 10, .manual) {
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}
	if _ := new_timestamp(0, 0, 1440, .fixed_offset, 0, .manual) {
		assert false
	} else {
		expect_err_code(err, err_invalid_offset)
	}
	if _ := new_timestamp(0, 0, 60, .utc_z, 0, .manual) {
		assert false
	} else {
		expect_err_code(err, err_invalid_offset)
	}
	if _ := new_timestamp(0, 0, -60, .unknown_local, 0, .manual) {
		assert false
	} else {
		expect_err_code(err, err_invalid_offset)
	}

	ts := new_timestamp(1_700_000_000, 250_000_000, 0, .utc_z, 3, .manual) or {
		unsafe { err.free() }
		assert false
		return
	}
	vt := ts.to_v_time() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert vt.unix() == 1_700_000_000
	assert vt.nanosecond == 250_000_000

	ts2 := from_v_time(vt, .system_utc) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert ts.equals_instant(ts2)
	assert ts2.source() == .system_utc
}

fn test_system_clock_and_monotonic_clock() {
	if _ := new_system_clock(.unset) {
		assert false
	} else {
		expect_err_code(err, err_invalid_source)
	}
	if _ := new_system_clock(.manual) {
		assert false
	} else {
		expect_err_code(err, err_invalid_source)
	}

	zero_sc := SystemClock{}
	if _ := zero_sc.now() {
		assert false
	} else {
		expect_err_code(err, err_invalid_source)
	}

	sc_utc := new_system_clock(.system_utc) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert sc_utc.source() == .system_utc
	t_utc := sc_utc.now() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert t_utc.is_valid()
	assert t_utc.source() == .system_utc
	assert t_utc.offset_kind() == .utc_z

	sc_local := new_system_clock(.system_local) or {
		unsafe { err.free() }
		assert false
		return
	}
	t_local := sc_local.now() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert t_local.is_valid()
	assert t_local.source() == .system_local

	mc := new_monotonic_clock()
	i0 := mc.now()
	assert i0.is_valid()
	assert i0.domain_id() == 0
	el := mc.elapsed(i0) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert i64(el) >= 0

	// Uninitialized Instant rejected.
	if _ := mc.elapsed(Instant{}) {
		assert false
	} else {
		expect_err_code(err, err_clock_domain_mismatch)
	}
}

fn test_manual_clock_advance_wall_jump_and_domain_mismatch() {
	init_wall := new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut mc := new_manual_clock(init_wall, 1000) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		mc.destroy()
	}

	assert mc.domain_id() > 0
	assert mc.monotonic_now_ns() == 1000

	// Negative advance rejected atomically.
	if _ := mc.advance(time.Duration(-100)) {
		assert false
	} else {
		expect_err_code(err, err_negative_advance)
	}
	if _ := mc.advance(time.Duration(min_i64)) {
		assert false
	} else {
		expect_err_code(err, err_negative_advance)
	}
	assert mc.monotonic_now_ns() == 1000
	w_after_neg := mc.now() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert w_after_neg.unix_seconds() == 1_700_000_000

	// Advance by 500ns and check elapsed.
	start := mc.monotonic_now() or {
		unsafe { err.free() }
		assert false
		return
	}
	mc.advance(time.Duration(500)) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert mc.monotonic_now_ns() == 1500
	el1 := mc.elapsed(start) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert i64(el1) == 500

	// Wall jump backwards preserves monotonic elapsed.
	back_wall := new_timestamp(1_600_000_000, 0, 0, .utc_z, 0, .manual) or {
		unsafe { err.free() }
		assert false
		return
	}
	mc.set_wall(back_wall) or {
		unsafe { err.free() }
		assert false
		return
	}
	w_after_jump := mc.now() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert w_after_jump.unix_seconds() == 1_600_000_000
	assert mc.monotonic_now_ns() == 1500
	el2 := mc.elapsed(start) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert i64(el2) == 500

	// Cross-domain mismatch against system MonotonicClock and another ManualClock.
	sys_mc := new_monotonic_clock()
	if _ := sys_mc.elapsed(start) {
		assert false
	} else {
		expect_err_code(err, err_clock_domain_mismatch)
	}
	sys_inst := sys_mc.now()
	if _ := mc.elapsed(sys_inst) {
		assert false
	} else {
		expect_err_code(err, err_clock_domain_mismatch)
	}

	mut mc2 := new_manual_clock(init_wall, 5000) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		mc2.destroy()
	}
	assert mc2.domain_id() != mc.domain_id()
	if _ := mc2.elapsed(start) {
		assert false
	} else {
		expect_err_code(err, err_clock_domain_mismatch)
	}

	// Overflow preflight is atomic.
	mut mc_ovf := new_manual_clock(init_wall, max_u64 - 10) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		mc_ovf.destroy()
	}
	if _ := mc_ovf.advance(time.Duration(20)) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}
	assert mc_ovf.monotonic_now_ns() == max_u64 - 10
	w_ovf := mc_ovf.now() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert w_ovf.unix_seconds() == 1_700_000_000

	// Idempotent destroy on separate clock.
	mut mc_del := new_manual_clock(init_wall, 0) or {
		unsafe { err.free() }
		assert false
		return
	}
	mc_del.destroy()
	mc_del.destroy()
	assert mc_del.domain_id() == 0
}

fn test_context_sleep_and_wait_until() {
	init_wall := new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut mc := new_manual_clock(init_wall, 10_000) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		mc.destroy()
	}

	src := mc.monotonic_source() or {
		unsafe { err.free() }
		assert false
		return
	}
	mut root := context.background_with_clock(src) or {
		unsafe { err.free() }
		assert false
		return
	}

	// Canceled context propagates 5001.
	mut cctx, mut cancel := context.with_cancel(mut root, context.ContextOptions{
		max_callbacks: 4
		max_children:  4
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	cancel.cancel()
	if _ := sleep(&cctx, 100 * time.millisecond, 10 * time.millisecond) {
		assert false
	} else {
		expect_err_code(err, context.err_canceled)
	}
	cancel.close()
	cctx.destroy()

	// Expired deadline propagates 5002.
	mut dctx, mut dcancel := context.with_timeout(mut root, 100, context.ContextOptions{
		max_callbacks: 4
		max_children:  4
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	mc.advance(200) or {
		unsafe { err.free() }
		assert false
		return
	}
	target := Instant{
		ticks_ns: 20_000
		dom_id:   mc.domain_id()
		valid:    true
	}
	if _ := wait_until(&dctx, src, target, 10 * time.millisecond) {
		assert false
	} else {
		expect_err_code(err, context.err_deadline_exceeded)
	}
	dcancel.close()
	dctx.destroy()

	// Uninitialized context propagates 5006.
	uninit := context.Context{}
	if _ := sleep(&uninit, 10, 5) {
		assert false
	} else {
		expect_err_code(err, context.err_uninitialized)
	}

	// Invalid duration / poll_step -> err_invalid_duration.
	if _ := sleep(&root, -1, 5) {
		assert false
	} else {
		expect_err_code(err, err_invalid_duration)
	}
	if _ := sleep(&root, 10, 0) {
		assert false
	} else {
		expect_err_code(err, err_invalid_duration)
	}

	// wait_until succeeds immediately when target <= now.
	cur := mc.monotonic_now() or {
		unsafe { err.free() }
		assert false
		return
	}
	wait_until(&root, src, cur, 5 * time.millisecond) or {
		unsafe { err.free() }
		assert false
		return
	}

	// wait_until rejects domain mismatch.
	sys_target := new_monotonic_clock().now()
	if _ := wait_until(&root, src, sys_target, 5 * time.millisecond) {
		assert false
	} else {
		expect_err_code(err, err_clock_domain_mismatch)
	}

	// Real system sleep for 1ms succeeds.
	sys_ctx := context.background()
	sleep(&sys_ctx, 1 * time.millisecond, 1 * time.millisecond) or {
		unsafe { err.free() }
		assert false
		return
	}
}

fn test_manual_clock_domain_id_not_reused_after_destroy() {
	init_wall := new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut a := new_manual_clock(init_wall, 100) or {
		unsafe { err.free() }
		assert false
		return
	}
	a_id := a.domain_id()
	assert a_id > 0
	inst_a := a.monotonic_now() or {
		a.destroy()
		unsafe { err.free() }
		assert false
		return
	}
	a.destroy()

	mut b := new_manual_clock(init_wall, 100) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		b.destroy()
	}
	assert b.domain_id() != a_id
	assert b.domain_id() > a_id
	if _ := b.elapsed(inst_a) {
		assert false
	} else {
		expect_err_code(err, err_clock_domain_mismatch)
	}
}

fn test_timestamp_extremes_and_year_bounds() {
	// min_i64 and max_i64 fail cleanly with err_invalid_timestamp (no overflow/UB).
	min_ts := new_timestamp(min_i64, 0, 0, .utc_z, 0, .manual) or {
		unsafe { err.free() }
		assert false
		return
	}
	if s := min_ts.format_rfc3339() {
		unsafe { s.free() }
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}
	if _ := min_ts.to_v_time() {
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}

	min_off_ts := new_timestamp(min_i64, 0, -60, .fixed_offset, 0, .manual) or {
		unsafe { err.free() }
		assert false
		return
	}
	if s := min_off_ts.format_rfc3339() {
		unsafe { s.free() }
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}

	max_ts := new_timestamp(max_i64, 0, 0, .utc_z, 0, .manual) or {
		unsafe { err.free() }
		assert false
		return
	}
	if s := max_ts.format_rfc3339() {
		unsafe { s.free() }
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}
	if _ := max_ts.to_v_time() {
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}

	max_off_ts := new_timestamp(max_i64, 0, 60, .fixed_offset, 0, .manual) or {
		unsafe { err.free() }
		assert false
		return
	}
	if s := max_off_ts.format_rfc3339() {
		unsafe { s.free() }
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}

	// Exact 0000-01-01T00:00:00Z and 9999-12-31T23:59:59Z succeed in both format_rfc3339 and to_v_time.
	yr0 := new_timestamp(-62167219200, 0, 0, .utc_z, 0, .manual) or {
		unsafe { err.free() }
		assert false
		return
	}
	s0 := yr0.format_rfc3339() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert s0 == '0000-01-01T00:00:00Z'
	unsafe { s0.free() }
	vt0 := yr0.to_v_time() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert vt0.unix() == -62167219200

	yr9999 := new_timestamp(253402300799, 0, 0, .utc_z, 0, .manual) or {
		unsafe { err.free() }
		assert false
		return
	}
	s9999 := yr9999.format_rfc3339() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert s9999 == '9999-12-31T23:59:59Z'
	unsafe { s9999.free() }
	vt9999 := yr9999.to_v_time() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert vt9999.unix() == 253402300799

	// Out-of-range year boundaries (-62167219201 and 253402300800) are rejected.
	before_yr0 := new_timestamp(-62167219201, 0, 0, .utc_z, 0, .manual) or {
		unsafe { err.free() }
		assert false
		return
	}
	if s := before_yr0.format_rfc3339() {
		unsafe { s.free() }
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}
	if _ := before_yr0.to_v_time() {
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}

	after_yr9999 := new_timestamp(253402300800, 0, 0, .utc_z, 0, .manual) or {
		unsafe { err.free() }
		assert false
		return
	}
	if s := after_yr9999.format_rfc3339() {
		unsafe { s.free() }
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}
	if _ := after_yr9999.to_v_time() {
		assert false
	} else {
		expect_err_code(err, err_invalid_timestamp)
	}
}

fn test_sleep_rejects_monotonic_u64_overflow() {
	init_wall := new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual) or {
		unsafe { err.free() }
		assert false
		return
	}
	// At max_u64, any positive sleep duration overflows monotonic target and must fail closed.
	mut mc_max := new_manual_clock(init_wall, max_u64) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		mc_max.destroy()
	}
	src_max := mc_max.monotonic_source() or {
		unsafe { err.free() }
		assert false
		return
	}
	ctx_max := context.background_with_clock(src_max) or {
		unsafe { err.free() }
		assert false
		return
	}
	if _ := sleep(&ctx_max, time.Duration(1), time.Duration(1)) {
		assert false, 'expected err_overflow on sleep at max_u64'
	} else {
		expect_err_code(err, err_overflow)
	}

	// Near max_u64, dur exceeding remaining u64 headroom fails closed instead of saturating early.
	mut mc_near := new_manual_clock(init_wall, max_u64 - 10) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		mc_near.destroy()
	}
	src_near := mc_near.monotonic_source() or {
		unsafe { err.free() }
		assert false
		return
	}
	ctx_near := context.background_with_clock(src_near) or {
		unsafe { err.free() }
		assert false
		return
	}
	if _ := sleep(&ctx_near, time.Duration(11), time.Duration(5)) {
		assert false, 'expected err_overflow on sleep target overflow'
	} else {
		expect_err_code(err, err_overflow)
	}
	// Zero duration at max_u64 remains a valid immediate no-op.
	sleep(&ctx_max, time.Duration(0), time.Duration(1)) or {
		unsafe { err.free() }
		assert false
	}
}
