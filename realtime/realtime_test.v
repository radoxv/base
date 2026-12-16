module realtime

import time
import base.clock
import base.context
import base.errors
import base.resources

struct SteppingClock {
mut:
	ticks_ns []u64
	idx      int
}

fn stepping_now_cb(user_data voidptr) u64 {
	mut st := unsafe { &SteppingClock(user_data) }
	if st.idx >= st.ticks_ns.len {
		return st.ticks_ns[st.ticks_ns.len - 1]
	}
	v := st.ticks_ns[st.idx]
	st.idx++
	return v
}

fn noop_workload(_ int) ! {
}

fn failing_on_second_workload(i int) ! {
	if i == 1 {
		return errors.new_literal(9001, .internal, 'boom')
	}
}

fn failing_warmup_workload(i int) ! {
	if i == 0 {
		return errors.new_literal(9002, .internal, 'warmup boom')
	}
}

fn failing_with_fields_workload(i int) ! {
	if i == 0 {
		mut f := errors.field('op', 'step')
		mut fields := []errors.Field{cap: 1}
		fields << f
		err := errors.with_fields(9003, .internal, 'owned error payload', fields)
		for idx in 0 .. fields.len {
			fields[idx].destroy()
		}
		unsafe { fields.free() }
		return err
	}
}

fn failing_sentinel_workload(i int) ! {
	if i == 0 {
		return error_sentinel
	}
}

fn test_execution_profile_validation_clone_and_destroy() {
	mut empty := ExecutionProfile{}
	if _ := empty.validate() {
		assert false, 'zero-value ExecutionProfile must fail validation'
	} else {
		assert errors.code_of(err) == err_invalid_profile
		unsafe { err.free() }
	}

	if _ := new_profile('', 'linux', .gc_none, .soft_deadline) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_profile
		unsafe { err.free() }
	}

	if _ := new_profile('x86_64', '', .gc_none, .soft_deadline) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_profile
		unsafe { err.free() }
	}

	if _ := new_profile('x86_64', 'linux', .unset, .soft_deadline) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_profile
		unsafe { err.free() }
	}

	if _ := new_profile('x86_64', 'linux', .gc_none, .unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_profile
		unsafe { err.free() }
	}

	mut p := new_profile_with_notes('arm64', 'linux', .gc_none, .periodic_observed, 'hil-rig-1') or {
		unsafe { err.free() }
		assert false
		return
	}
	p.validate() or {
		unsafe { err.free() }
		assert false
	}
	assert p.target() == 'arm64'
	assert p.os_name() == 'linux'
	assert p.memory_mode() == .gc_none
	assert p.scheduling() == .periodic_observed
	assert p.notes() == 'hil-rig-1'

	mut cloned := p.clone()
	p.destroy()
	p.destroy() // idempotent
	assert cloned.target() == 'arm64'
	assert cloned.notes() == 'hil-rig-1'
	cloned.destroy()

	// Empty notes clone/destroy under -gc none
	mut p2 := new_profile('x86_64', 'linux', .gc_default, .best_effort) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut c2 := p2.clone()
	p2.destroy()
	assert c2.notes() == ''
	c2.destroy()
}

fn test_deadline_overrun_slack_exact_and_domain_mismatch() {
	wall := clock.now_utc()
	mut mc := clock.new_manual_clock(wall, 1000) or {
		unsafe { err.free() }
		assert false
		return
	}
	verify_manual_deadline_cases(mut mc)
	mc.destroy()
}

fn verify_manual_deadline_cases(mut mc clock.ManualClock) {
	start := mc.monotonic_now() or {
		unsafe { err.free() }
		assert false
		return
	}

	// Uninitialized Deadline{} fails closed
	zero_dl := Deadline{}
	assert !zero_dl.is_valid()
	if _ := zero_dl.is_missed(start) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_deadline
		unsafe { err.free() }
	}
	if _ := zero_dl.slack_ns(start) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_deadline
		unsafe { err.free() }
	}
	if _ := zero_dl.check(start) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_deadline
		unsafe { err.free() }
	}

	// Invalid inputs to new_deadline
	if _ := new_deadline(.unset, start, time.Duration(300)) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_deadline
		unsafe { err.free() }
	}
	if _ := new_deadline(.monotonic_manual, clock.Instant{}, time.Duration(300)) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_deadline
		unsafe { err.free() }
	}
	if _ := new_deadline(.monotonic_manual, start, time.Duration(0)) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_deadline
		unsafe { err.free() }
	}
	if _ := new_deadline(.monotonic_manual, start, time.Duration(-1)) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_deadline
		unsafe { err.free() }
	}

	// Domain mismatch at construction
	if _ := new_deadline(.monotonic_local, start, time.Duration(300)) {
		assert false
	} else {
		assert errors.code_of(err) == err_clock_domain_mismatch
		unsafe { err.free() }
	}
	sys_now := clock.monotonic_now()
	if _ := new_deadline(.monotonic_manual, sys_now, time.Duration(300)) {
		assert false
	} else {
		assert errors.code_of(err) == err_clock_domain_mismatch
		unsafe { err.free() }
	}

	// Valid deadline: start=1000, budget=300 => target=1300
	dl := new_deadline(.monotonic_manual, start, time.Duration(300)) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert dl.is_valid()
	assert dl.domain() == .monotonic_manual
	assert dl.target_ns() == 1300
	assert dl.budget_ns() == 300

	// Ahead: now=1100 => not missed, overrun=0, slack=200
	mc.advance(time.Duration(100)) or {
		unsafe { err.free() }
		assert false
	}
	now_ahead := mc.monotonic_now() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert !(dl.is_missed(now_ahead) or {
		unsafe { err.free() }
		assert false
		return
	})
	assert (dl.overrun_ns(now_ahead) or {
		unsafe { err.free() }
		assert false
		return
	}) == 0
	assert (dl.slack_ns(now_ahead) or {
		unsafe { err.free() }
		assert false
		return
	}) == 200
	dl.check(now_ahead) or {
		unsafe { err.free() }
		assert false
	}

	// Exact budget: now=1300 => not missed, overrun=0, slack=0
	mc.advance(time.Duration(200)) or {
		unsafe { err.free() }
		assert false
	}
	now_exact := mc.monotonic_now() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert !(dl.is_missed(now_exact) or {
		unsafe { err.free() }
		assert false
		return
	})
	assert (dl.overrun_ns(now_exact) or {
		unsafe { err.free() }
		assert false
		return
	}) == 0
	assert (dl.slack_ns(now_exact) or {
		unsafe { err.free() }
		assert false
		return
	}) == 0
	dl.check(now_exact) or {
		unsafe { err.free() }
		assert false
	}

	// Overrun: now=1500 => missed=true, overrun=200, slack=-200
	mc.advance(time.Duration(200)) or {
		unsafe { err.free() }
		assert false
	}
	now_over := mc.monotonic_now() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert dl.is_missed(now_over) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert (dl.overrun_ns(now_over) or {
		unsafe { err.free() }
		assert false
		return
	}) == 200
	assert (dl.slack_ns(now_over) or {
		unsafe { err.free() }
		assert false
		return
	}) == -200
	if _ := dl.check(now_over) {
		assert false
	} else {
		assert errors.code_of(err) == err_deadline_missed
		unsafe { err.free() }
	}

	// Cross-domain Instant rejected on check/slack/overrun
	if _ := dl.is_missed(sys_now) {
		assert false
	} else {
		assert errors.code_of(err) == err_clock_domain_mismatch
		unsafe { err.free() }
	}
	if _ := dl.slack_ns(sys_now) {
		assert false
	} else {
		assert errors.code_of(err) == err_clock_domain_mismatch
		unsafe { err.free() }
	}
}

fn test_deadline_overflow_and_slack_saturation() {
	wall := clock.now_utc()
	// Overflow target_ns
	mut mc_hi := clock.new_manual_clock(wall, max_u64 - 10) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		mc_hi.destroy()
	}
	hi_start := mc_hi.monotonic_now() or {
		unsafe { err.free() }
		assert false
		return
	}
	if _ := new_deadline(.monotonic_manual, hi_start, time.Duration(11)) {
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		unsafe { err.free() }
	}

	// Slack saturation: over == max_i64 => -max_i64; over == max_i64 + 1 => min_i64
	mut mc_sat := clock.new_manual_clock(wall, 0) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		mc_sat.destroy()
	}
	s0 := mc_sat.monotonic_now() or {
		unsafe { err.free() }
		assert false
		return
	}
	dl := new_deadline(.monotonic_manual, s0, time.Duration(100)) or {
		unsafe { err.free() }
		assert false
		return
	}
	// Advance to 100 + max_i64
	mc_sat.advance(time.Duration(100)) or {
		unsafe { err.free() }
		assert false
	}
	mc_sat.advance(time.Duration(max_i64)) or {
		unsafe { err.free() }
		assert false
	}
	at_max_over := mc_sat.monotonic_now() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert (dl.slack_ns(at_max_over) or {
		unsafe { err.free() }
		assert false
		return
	}) == -max_i64

	mc_sat.advance(time.Duration(1)) or {
		unsafe { err.free() }
		assert false
	}
	at_min_sat := mc_sat.monotonic_now() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert (dl.slack_ns(at_min_sat) or {
		unsafe { err.free() }
		assert false
		return
	}) == min_i64
}

fn test_summarize_samples_contract_and_boundaries() {
	mut prof := new_profile('x86_64', 'linux', .gc_none, .soft_deadline) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		prof.destroy()
	}

	// Empty samples rejected (8007)
	if _ := summarize_samples(prof, .monotonic_manual, 100, []u64{}) {
		assert false
	} else {
		assert errors.code_of(err) == err_empty_samples
		unsafe { err.free() }
	}

	mut one_sample := [u64(10)]
	defer {
		unsafe { one_sample.free() }
	}
	// Zero budget rejected (8003)
	if _ := summarize_samples(prof, .monotonic_manual, 0, one_sample) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_options
		unsafe { err.free() }
	}

	// Unset domain rejected (8003)
	if _ := summarize_samples(prof, .unset, 100, one_sample) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_options
		unsafe { err.free() }
	}

	// Contract case: [100, 500, 200, 400, 300] with budget 300
	mut input := [u64(100), 500, 200, 400, 300]
	defer {
		unsafe { input.free() }
	}
	mut rep := summarize_samples(prof, .monotonic_manual, 300, input) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		rep.destroy()
	}

	// Input slice not mutated
	assert input[0] == 100 && input[1] == 500 && input[2] == 200 && input[3] == 400
		&& input[4] == 300
	assert !rep.is_wcet_certified()
	assert rep.domain() == .monotonic_manual
	assert rep.profile_target() == 'x86_64'
	assert rep.budget_ns() == 300
	assert rep.sample_count() == 5
	assert rep.miss_count() == 2
	assert rep.min_ns() == 100
	assert rep.p50_ns() == 300
	assert rep.p95_ns() == 500
	assert rep.p99_ns() == 500
	assert rep.max_ns() == 500
	assert rep.jitter_ns() == 400

	s1 := rep.sample_at(1) or {
		assert false
		return
	}
	assert s1.iteration == 1
	assert s1.elapsed_ns == 500
	assert s1.missed
	assert s1.overrun_ns == 200

	s4 := rep.sample_at(4) or {
		assert false
		return
	}
	assert s4.iteration == 4
	assert s4.elapsed_ns == 300
	assert !s4.missed
	assert s4.overrun_ns == 0

	assert rep.sample_at(-1) == none
	assert rep.sample_at(5) == none

	// Single sample: jitter == 0
	mut single_in := [u64(42)]
	defer {
		unsafe { single_in.free() }
	}
	mut single := summarize_samples(prof, .monotonic_local, 50, single_in) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert single.jitter_ns() == 0
	assert single.min_ns() == 42
	assert single.max_ns() == 42
	assert single.p50_ns() == 42
	assert single.p99_ns() == 42
	assert single.miss_count() == 0
	single.destroy()
	single.destroy() // idempotent
}

fn test_measure_and_measure_with_budget() {
	mut prof := new_profile('x86_64', 'linux', .gc_none, .soft_deadline) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		prof.destroy()
	}

	opts := MeasureOptions{
		iterations:        3
		warmup_iterations: 2
		deadline_budget:   time.Duration(25)
		profile:           prof
	}
	opts.validate() or {
		unsafe { err.free() }
		assert false
	}

	// Invalid options
	bad_opts := MeasureOptions{
		iterations:        max_int
		warmup_iterations: 1
		deadline_budget:   time.Duration(10)
		profile:           prof
	}
	if _ := bad_opts.validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		unsafe { err.free() }
	}

	mut sc := SteppingClock{
		ticks_ns: [u64(1000), 1010, 2000, 2040, 3000, 3025]
	}
	defer {
		unsafe { sc.ticks_ns.free() }
	}
	src := context.new_monotonic_source(stepping_now_cb, voidptr(&sc), 7) or {
		unsafe { err.free() }
		assert false
		return
	}

	// Nil workload / invalid src
	if _ := measure(opts, context.MonotonicClockRef{}, noop_workload) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_options
		unsafe { err.free() }
	}
	if _ := measure(opts, src, unsafe { nil }) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_options
		unsafe { err.free() }
	}

	// Successful measure
	mut rep := measure(opts, src, noop_workload) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert rep.domain() == .monotonic_manual
	assert rep.sample_count() == 3
	assert rep.min_ns() == 10
	assert rep.p50_ns() == 25
	assert rep.max_ns() == 40
	assert rep.jitter_ns() == 30
	assert rep.miss_count() == 1 // 40 > 25; 25 == 25 is not a miss
	assert !rep.is_wcet_certified()
	rep.destroy()

	// measure with OS MonotonicClock & ManualClock
	sys_src := clock.new_monotonic_clock().monotonic_source()
	mut sys_rep := measure(MeasureOptions{
		iterations:        2
		warmup_iterations: 1
		deadline_budget:   time.Duration(1_000_000_000)
		profile:           prof
	}, sys_src, noop_workload) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert sys_rep.domain() == .monotonic_local
	assert sys_rep.sample_count() == 2
	sys_rep.destroy()

	// measure_with_budget: Lease retention & release on destroy()
	per_sample := u64(sizeof(TimingSample)) + u64(sizeof(u64))
	exact_bytes := u64(3) * per_sample
	mut budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(exact_bytes)
			hard: resources.finite_limit(exact_bytes)
		}
		max_active_leases: 2
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		budget.destroy()
	}

	mut sc2 := SteppingClock{
		ticks_ns: [u64(100), 110, 200, 220, 300, 330]
	}
	defer {
		unsafe { sc2.ticks_ns.free() }
	}
	src2 := context.new_monotonic_source(stepping_now_cb, voidptr(&sc2), 8) or {
		unsafe { err.free() }
		assert false
		return
	}

	mut brep := measure_with_budget(opts, src2, mut budget, noop_workload) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert budget.used() == exact_bytes
	rem0 := budget.remaining() or {
		assert false
		return
	}
	assert rem0 == 0

	// Second call while first report holds lease must fail with err_budget_exceeded
	mut sc3 := SteppingClock{
		ticks_ns: [u64(100), 110, 200, 220, 300, 330]
	}
	defer {
		unsafe { sc3.ticks_ns.free() }
	}
	src3 := context.new_monotonic_source(stepping_now_cb, voidptr(&sc3), 9) or {
		unsafe { err.free() }
		assert false
		return
	}
	if _ := measure_with_budget(opts, src3, mut budget, noop_workload) {
		assert false
	} else {
		assert errors.code_of(err) == err_budget_exceeded
		unsafe { err.free() }
	}

	// Destroy releases retained lease back to budget
	brep.destroy()
	assert budget.used() == 0
	rem1 := budget.remaining() or {
		assert false
		return
	}
	assert rem1 == exact_bytes

	// Rollback on measured-iteration workload failure (warmup_iterations: 0 so iteration 0 runs and succeeds before iteration 1 fails)
	opts_no_warmup := MeasureOptions{
		iterations:        3
		warmup_iterations: 0
		deadline_budget:   time.Duration(25)
		profile:           prof
	}
	mut sc4 := SteppingClock{
		ticks_ns: [u64(100), 110, 200, 220, 300, 330]
	}
	defer {
		unsafe { sc4.ticks_ns.free() }
	}
	src4 := context.new_monotonic_source(stepping_now_cb, voidptr(&sc4), 10) or {
		unsafe { err.free() }
		assert false
		return
	}
	if _ := measure_with_budget(opts_no_warmup, src4, mut budget, failing_on_second_workload) {
		assert false
	} else {
		assert errors.code_of(err) == err_workload_failed
		unsafe { err.free() }
	}
	// Iteration 0 read t0 and t1 (idx 0->2), iteration 1 read t0 (idx 2->3) then failed before t1.
	assert sc4.idx == 3
	assert budget.used() == 0
	assert budget.active_leases() == 0

	// Warmup failure also leaves budget untouched
	mut sc5 := SteppingClock{
		ticks_ns: [u64(100), 110]
	}
	defer {
		unsafe { sc5.ticks_ns.free() }
	}
	src5 := context.new_monotonic_source(stepping_now_cb, voidptr(&sc5), 11) or {
		unsafe { err.free() }
		assert false
		return
	}
	if _ := measure_with_budget(opts, src5, mut budget, failing_warmup_workload) {
		assert false
	} else {
		assert errors.code_of(err) == err_workload_failed
		unsafe { err.free() }
	}
	assert sc5.idx == 0
	assert budget.used() == 0
	assert budget.active_leases() == 0
}

fn test_workload_owned_error_and_sentinel_teardown() {
	mut prof := new_profile('x86_64', 'linux', .gc_none, .soft_deadline) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		prof.destroy()
	}

	opts_warmup := MeasureOptions{
		iterations:        2
		warmup_iterations: 1
		deadline_budget:   time.Duration(100)
		profile:           prof
	}
	opts_measured := MeasureOptions{
		iterations:        2
		warmup_iterations: 0
		deadline_budget:   time.Duration(100)
		profile:           prof
	}

	mut sc := SteppingClock{
		ticks_ns: [u64(100), 110, 200, 210]
	}
	defer {
		unsafe { sc.ticks_ns.free() }
	}
	src := context.new_monotonic_source(stepping_now_cb, voidptr(&sc), 12) or {
		unsafe { err.free() }
		assert false
		return
	}

	per_sample := u64(sizeof(TimingSample)) + u64(sizeof(u64))
	exact_bytes := u64(2) * per_sample
	mut budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(exact_bytes)
			hard: resources.finite_limit(exact_bytes)
		}
		max_active_leases: 2
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		budget.destroy()
	}

	// Owned StructuredError with fields in warmup and measured paths (0 leaks under -gc none ASan+LSan)
	if _ := measure(opts_warmup, src, failing_with_fields_workload) {
		assert false
	} else {
		assert errors.code_of(err) == err_workload_failed
		unsafe { err.free() }
	}
	if _ := measure_with_budget(opts_measured, src, mut budget, failing_with_fields_workload) {
		assert false
	} else {
		assert errors.code_of(err) == err_workload_failed
		unsafe { err.free() }
	}
	assert budget.used() == 0
	assert budget.active_leases() == 0

	// Static error_sentinel in warmup and measured paths (0 bad-free under -gc none ASan+LSan)
	if _ := measure(opts_warmup, src, failing_sentinel_workload) {
		assert false
	} else {
		assert errors.code_of(err) == err_workload_failed
		unsafe { err.free() }
	}
	if _ := measure_with_budget(opts_measured, src, mut budget, failing_sentinel_workload) {
		assert false
	} else {
		assert errors.code_of(err) == err_workload_failed
		unsafe { err.free() }
	}
	assert budget.used() == 0
	assert budget.active_leases() == 0
}

struct MeasureState {
mut:
	mc   &clock.ManualClock = unsafe { nil }
	sum  int
	fail bool
}

fn stateful_step_workload(iter int, user_data voidptr) ! {
	mut st := unsafe { &MeasureState(user_data) }
	if st.fail {
		return errors.new(8099, 'stateful failure')
	}
	st.sum += iter + 1
	st.mc.advance(time.Duration(15))!
}

fn test_measure_with_data_and_budget() {
	mut prof := new_profile('x86_64', 'linux', .gc_none, .soft_deadline) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		prof.destroy()
	}
	wall := clock.new_timestamp(1700000000, 0, 0, .utc_z, 0, .manual) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut mc := clock.new_manual_clock(wall, u64(500)) or {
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
	opts := MeasureOptions{
		iterations:        3
		warmup_iterations: 1
		deadline_budget:   time.Duration(20)
		profile:           prof
	}

	// Reject nil workload
	if _ := measure_with_data(opts, src, unsafe { nil }, unsafe { nil }) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_options
		unsafe { err.free() }
	}

	per_sample := u64(sizeof(TimingSample)) + u64(sizeof(u64))
	exact_bytes := u64(3) * per_sample
	mut budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(exact_bytes)
			hard: resources.finite_limit(exact_bytes)
		}
		max_active_leases: 2
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		budget.destroy()
	}

	mut st := MeasureState{
		mc: &mc
	}
	mut rep := measure_with_budget_and_data(opts, src, mut budget, voidptr(&st), stateful_step_workload) or {
		unsafe { err.free() }
		assert false
		return
	}
	// warmup (iter 0 => +1) + 3 measured (iter 0,1,2 => +1+2+3) = 7
	assert st.sum == 7
	assert rep.sample_count() == 3
	assert rep.min_ns() == 15
	assert rep.max_ns() == 15
	assert rep.miss_count() == 0
	assert !rep.is_wcet_certified()
	assert budget.used() == exact_bytes
	rep.destroy()
	assert budget.used() == 0

	// Failing stateful workload releases budget lease cleanly with 0 leaks.
	st.fail = true
	if _ := measure_with_budget_and_data(opts, src, mut budget, voidptr(&st), stateful_step_workload) {
		assert false
	} else {
		assert errors.code_of(err) == err_workload_failed
		unsafe { err.free() }
	}
	assert budget.used() == 0
}

fn test_measure_options_rejects_allocation_overflow() {
	mut prof := new_profile('x86_64', 'linux', .gc_none, .soft_deadline) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		prof.destroy()
	}
	// Independent boundary probes: verify exact ceiling vs +1 overflow against byte-size math.
	div_samples := int(u64(max_int) / u64(sizeof(TimingSample)))
	first_ovf := if u64(div_samples) * u64(sizeof(TimingSample)) + u64(31) > u64(max_int) {
		div_samples
	} else {
		div_samples + 1
	}
	mut bad_iters := []int{cap: 3}
	bad_iters << max_int
	bad_iters << first_ovf
	if sizeof(int) == 8 {
		bad_iters << int(u64(1) << 59)
	}
	defer {
		unsafe { bad_iters.free() }
	}
	for iters in bad_iters {
		opts := MeasureOptions{
			iterations:        iters
			warmup_iterations: 0
			deadline_budget:   time.Duration(10)
			profile:           prof
		}
		if _ := opts.validate() {
			assert false, 'expected MeasureOptions.validate overflow rejection'
		} else {
			assert errors.code_of(err) == err_overflow
			unsafe { err.free() }
		}
		// Shared helper also guards summarize_samples().
		if _ := validate_sample_count(iters) {
			assert false, 'expected validate_sample_count overflow rejection'
		} else {
			assert errors.code_of(err) == err_overflow
			unsafe { err.free() }
		}
	}
	validate_sample_count(first_ovf - 1) or {
		unsafe { err.free() }
		assert false
	}
	validate_sample_count(1) or {
		unsafe { err.free() }
		assert false
	}
}
