// Module realtime provides explicit execution profiles, local monotonic deadlines,
// and bounded observed timing reports with zero dependency on bench.
// Observed p99 and max are NEVER WCET certification (is_wcet_certified() always returns false).
module realtime

import time
import base.clock
import base.context
import base.errors
import base.resources

// Local stable error codes for module realtime (8000..8099).
pub const err_invalid_profile = 8001
pub const err_invalid_deadline = 8002
pub const err_invalid_options = 8003
pub const err_deadline_missed = 8004
pub const err_budget_exceeded = 8005
pub const err_workload_failed = 8006
pub const err_empty_samples = 8007
pub const err_overflow = 8008
pub const err_clock_domain_mismatch = 8009

// MemoryMode explicitly records the V memory management regime of a measured run.
// Zero value is .unset (fail-closed).
pub enum MemoryMode {
	unset
	gc_default
	gc_none
}

// SchedulingClass explicitly declares observed scheduling semantics.
// Zero value is .unset (fail-closed). Intentionally omits unverified hard-RT claims.
pub enum SchedulingClass {
	unset
	best_effort
	soft_deadline
	periodic_observed
}

// ClockDomain declares the monotonic clock domain of a Deadline or TimingReport.
// Zero value is .unset (fail-closed).
pub enum ClockDomain {
	unset
	monotonic_local
	monotonic_manual
}

// ExecutionProfile declares target hardware/arch, OS, memory mode, and scheduling class.
// Private fields enforce fail-closed validation; single owner; call destroy() under -gc none.
pub struct ExecutionProfile {
	target_str string
	os_str     string
	mem_mode   MemoryMode
	sched      SchedulingClass
	notes_str  string
}

// new_profile constructs a validated ExecutionProfile owning cloned strings.
// Fails closed with err_invalid_profile on empty target/os_name or .unset enums.
pub fn new_profile(target string, os_name string, memory_mode MemoryMode, scheduling SchedulingClass) !ExecutionProfile {
	return new_profile_with_notes(target, os_name, memory_mode, scheduling, '')
}

// new_profile_with_notes constructs a validated ExecutionProfile with optional human notes.
pub fn new_profile_with_notes(target string, os_name string, memory_mode MemoryMode, scheduling SchedulingClass, notes string) !ExecutionProfile {
	if target == '' || os_name == '' || memory_mode == .unset || scheduling == .unset {
		return errors.new_literal(err_invalid_profile, .invalid_input, 'incomplete execution profile')
	}
	return ExecutionProfile{
		target_str: target.clone()
		os_str:     os_name.clone()
		mem_mode:   memory_mode
		sched:      scheduling
		notes_str:  if notes != '' { notes.clone() } else { '' }
	}
}

// validate verifies all mandatory ExecutionProfile fields are explicitly populated.
pub fn (p ExecutionProfile) validate() ! {
	if p.target_str.len == 0 || p.os_str.len == 0 || p.mem_mode == .unset || p.sched == .unset {
		return errors.new_literal(err_invalid_profile, .invalid_input, 'incomplete execution profile')
	}
}

// target returns a borrowed view of the target architecture/hardware label.
pub fn (p ExecutionProfile) target() string {
	return p.target_str
}

// os_name returns a borrowed view of the OS label.
pub fn (p ExecutionProfile) os_name() string {
	return p.os_str
}

// memory_mode returns the declared MemoryMode.
pub fn (p ExecutionProfile) memory_mode() MemoryMode {
	return p.mem_mode
}

// scheduling returns the declared SchedulingClass.
pub fn (p ExecutionProfile) scheduling() SchedulingClass {
	return p.sched
}

// notes returns a borrowed view of optional profile notes.
pub fn (p ExecutionProfile) notes() string {
	return p.notes_str
}

// clone returns an independent owned copy of p.
pub fn (p ExecutionProfile) clone() ExecutionProfile {
	return ExecutionProfile{
		target_str: p.target_str.clone()
		os_str:     p.os_str.clone()
		mem_mode:   p.mem_mode
		sched:      p.sched
		notes_str:  p.notes_str.clone()
	}
}

// destroy releases owned string buffers idempotently under -gc none.
pub fn (mut p ExecutionProfile) destroy() {
	if p.target_str.len > 0 {
		unsafe { p.target_str.free() }
	}
	if p.os_str.len > 0 {
		unsafe { p.os_str.free() }
	}
	if p.notes_str.len > 0 {
		unsafe { p.notes_str.free() }
	}
	p = ExecutionProfile{}
}

// Deadline represents a local monotonic execution deadline bound to a clock domain_id.
// Private fields prevent invalid construction; zero value Deadline{} has valid == false (fail closed).
// Value type; 0 heap allocations.
pub struct Deadline {
	dom    ClockDomain
	dom_id u64
	tgt_ns u64
	bgt_ns u64
	valid  bool
}

// new_deadline creates a Deadline from a valid start Instant + positive budget on an explicit ClockDomain.
// Rejects invalid start or .unset domain or budget <= 0 with err_invalid_deadline,
// domain mismatch (monotonic_local requires domain_id == 0; monotonic_manual requires domain_id > 0)
// with err_clock_domain_mismatch, and u64 target overflow with err_overflow.
pub fn new_deadline(domain ClockDomain, start clock.Instant, budget time.Duration) !Deadline {
	if domain == .unset || !start.is_valid() || i64(budget) <= 0 {
		return errors.new_literal(err_invalid_deadline, .invalid_input, 'invalid deadline arguments')
	}
	if domain == .monotonic_local && start.domain_id() != 0 {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'monotonic_local requires domain_id == 0')
	}
	if domain == .monotonic_manual && start.domain_id() == 0 {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'monotonic_manual requires domain_id > 0')
	}
	b_ns := u64(budget)
	if b_ns > max_u64 - start.nanos() {
		return errors.new_literal(err_overflow, .invalid_input, 'deadline target overflow')
	}
	return Deadline{
		dom:    domain
		dom_id: start.domain_id()
		tgt_ns: start.nanos() + b_ns
		bgt_ns: b_ns
		valid:  true
	}
}

// is_valid reports whether d was constructed via new_deadline().
pub fn (d Deadline) is_valid() bool {
	return d.valid
}

// domain returns the declared ClockDomain.
pub fn (d Deadline) domain() ClockDomain {
	return d.dom
}

// target_ns returns the monotonic deadline timestamp in nanoseconds.
pub fn (d Deadline) target_ns() u64 {
	return d.tgt_ns
}

// budget_ns returns the deadline budget duration in nanoseconds.
pub fn (d Deadline) budget_ns() u64 {
	return d.bgt_ns
}

// is_missed reports whether now strictly exceeds target_ns.
// Fails closed with err_invalid_deadline on uninitialized Deadline or invalid Instant,
// and err_clock_domain_mismatch when now.domain_id() != deadline's clock domain_id.
pub fn (d Deadline) is_missed(now clock.Instant) !bool {
	if !d.valid || !now.is_valid() {
		return errors.new_literal(err_invalid_deadline, .invalid_input, 'invalid deadline or instant')
	}
	if now.domain_id() != d.dom_id {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'clock domain mismatch')
	}
	return now.nanos() > d.tgt_ns
}

// overrun_ns returns 0 when met, or (now.nanos() - target_ns) when missed.
pub fn (d Deadline) overrun_ns(now clock.Instant) !u64 {
	missed := d.is_missed(now)!
	if !missed {
		return u64(0)
	}
	return now.nanos() - d.tgt_ns
}

// slack_ns returns remaining nanoseconds (> 0 if ahead, 0 if exact, < 0 if overrun),
// saturated safely to [min_i64, max_i64] (overrun == max_i64 maps exactly to -max_i64).
pub fn (d Deadline) slack_ns(now clock.Instant) !i64 {
	if !d.valid || !now.is_valid() {
		return errors.new_literal(err_invalid_deadline, .invalid_input, 'invalid deadline or instant')
	}
	if now.domain_id() != d.dom_id {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'clock domain mismatch')
	}
	if now.nanos() <= d.tgt_ns {
		diff := d.tgt_ns - now.nanos()
		if diff > u64(max_i64) {
			return max_i64
		}
		return i64(diff)
	}
	over := now.nanos() - d.tgt_ns
	if over > u64(max_i64) {
		return min_i64
	}
	return -i64(over)
}

// check succeeds if now <= target_ns in the same clock domain, else returns err_deadline_missed
// (or err_invalid_deadline / err_clock_domain_mismatch).
pub fn (d Deadline) check(now clock.Instant) ! {
	if d.is_missed(now)! {
		return errors.new_literal(err_deadline_missed, .timeout, 'deadline missed')
	}
}

// MeasureOptions configures a bounded timing measurement run (fail-closed; no hidden defaults).
pub struct MeasureOptions {
pub:
	iterations        int
	warmup_iterations int
	deadline_budget   time.Duration
	profile           ExecutionProfile
}

fn validate_sample_count(count int) ! {
	// Guard V managed-array byte-size calculation (cap * sizeof(TimingSample) + 31 <= max_int).
	max_samples := (u64(max_int) - u64(31)) / u64(sizeof(TimingSample))
	if count <= 0 || u64(count) > max_samples {
		return errors.new_literal(err_overflow, .invalid_input, 'sample count exceeds allocation limit')
	}
}

// validate verifies iterations > 0, warmup_iterations >= 0, checked iteration sum,
// allocation bounds, deadline_budget > 0, and valid profile.
pub fn (o MeasureOptions) validate() ! {
	o.profile.validate()!
	if o.iterations <= 0 || o.warmup_iterations < 0 || i64(o.deadline_budget) <= 0 {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid measure options')
	}
	if o.iterations > max_int - o.warmup_iterations {
		return errors.new_literal(err_overflow, .invalid_input, 'iteration count overflow')
	}
	validate_sample_count(o.iterations)!
}

// TimingSample records one observed iteration's elapsed monotonic duration and deadline outcome.
pub struct TimingSample {
pub:
	iteration  int
	elapsed_ns u64
	missed     bool
	overrun_ns u64
}

// TimingReport summarizes observed latency samples, jitter (max_ns - min_ns), and misses.
// Private fields prevent forged statistics or WCET claims; is_wcet_certified() always returns false.
// Owns a cloned ExecutionProfile, samples slice, and optional retained resources.Lease.
// Single owner; call destroy() under -gc none (also releases any retained memory lease).
pub struct TimingReport {
	prof         ExecutionProfile
	dom          ClockDomain
	bgt_ns       u64
	cnt          int
	misses       int
	min_v        u64
	p50_v        u64
	p95_v        u64
	p99_v        u64
	max_v        u64
	jit_v        u64
	sample_items []TimingSample
mut:
	mem_lease resources.Lease
}

// is_wcet_certified ALWAYS returns false: observed p99 and max never certify worst-case execution time.
pub fn (r TimingReport) is_wcet_certified() bool {
	return false
}

// domain returns the monotonic ClockDomain recorded on this report.
pub fn (r TimingReport) domain() ClockDomain {
	return r.dom
}

// profile_target returns a borrowed view of the recorded profile target.
pub fn (r TimingReport) profile_target() string {
	return r.prof.target()
}

// budget_ns returns the deadline budget used to evaluate misses.
pub fn (r TimingReport) budget_ns() u64 {
	return r.bgt_ns
}

// sample_count returns the number of recorded samples.
pub fn (r TimingReport) sample_count() int {
	return r.cnt
}

// miss_count returns the number of samples strictly exceeding budget_ns.
pub fn (r TimingReport) miss_count() int {
	return r.misses
}

// min_ns returns the minimum observed duration in nanoseconds.
pub fn (r TimingReport) min_ns() u64 {
	return r.min_v
}

// p50_ns returns the nearest-rank 50th percentile duration in nanoseconds.
pub fn (r TimingReport) p50_ns() u64 {
	return r.p50_v
}

// p95_ns returns the nearest-rank 95th percentile duration in nanoseconds.
pub fn (r TimingReport) p95_ns() u64 {
	return r.p95_v
}

// p99_ns returns the nearest-rank 99th percentile duration in nanoseconds.
pub fn (r TimingReport) p99_ns() u64 {
	return r.p99_v
}

// max_ns returns the maximum observed duration in nanoseconds.
pub fn (r TimingReport) max_ns() u64 {
	return r.max_v
}

// jitter_ns returns max_ns - min_ns (observed range jitter; 0 for single sample).
pub fn (r TimingReport) jitter_ns() u64 {
	return r.jit_v
}

// sample_at returns the TimingSample at index, or none if out of bounds.
pub fn (r TimingReport) sample_at(index int) ?TimingSample {
	if index < 0 || index >= r.sample_items.len {
		return none
	}
	return r.sample_items[index]
}

// destroy releases owned ExecutionProfile strings, samples slice, and any retained resources.Lease
// idempotently under -gc none.
pub fn (mut r TimingReport) destroy() {
	r.mem_lease.close()
	mut p := r.prof
	p.destroy()
	if r.sample_items.cap > 0 {
		unsafe { r.sample_items.free() }
	}
	r = TimingReport{}
}

fn build_report_from_buffers(profile ExecutionProfile, domain ClockDomain, budget_ns u64, mut samples []TimingSample, mut sorted []u64, misses int) !TimingReport {
	defer {
		if sorted.cap > 0 {
			unsafe { sorted.free() }
			sorted = []u64{}
		}
	}
	if sorted.len == 0 || samples.len != sorted.len {
		if samples.cap > 0 {
			unsafe { samples.free() }
			samples = []TimingSample{}
		}
		return errors.new_literal(err_empty_samples, .invalid_input, 'empty samples')
	}

	sort_u64_inplace(mut sorted)
	n := sorted.len
	min_v := sorted[0]
	max_v := sorted[n - 1]
	return TimingReport{
		prof:         profile.clone()
		dom:          domain
		bgt_ns:       budget_ns
		cnt:          n
		misses:       misses
		min_v:        min_v
		p50_v:        nearest_rank_percentile(sorted, 50)
		p95_v:        nearest_rank_percentile(sorted, 95)
		p99_v:        nearest_rank_percentile(sorted, 99)
		max_v:        max_v
		jit_v:        max_v - min_v
		sample_items: samples
		mem_lease:    resources.Lease{}
	}
}

// summarize_samples deterministically computes nearest-rank quantiles, jitter (max - min),
// and deadline misses (strictly > budget_ns) from non-empty durations_ns without mutating input.
// Clones profile on success; frees temporary scratch before returning. Rejects budget_ns == 0.
pub fn summarize_samples(profile ExecutionProfile, domain ClockDomain, budget_ns u64, durations_ns []u64) !TimingReport {
	profile.validate()!
	if domain == .unset || budget_ns == 0 {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid domain or budget')
	}
	if durations_ns.len == 0 {
		return errors.new_literal(err_empty_samples, .invalid_input, 'empty samples')
	}
	validate_sample_count(durations_ns.len)!

	mut samples := []TimingSample{cap: durations_ns.len}
	mut sorted := []u64{cap: durations_ns.len}
	mut misses := 0
	for i, d in durations_ns {
		missed := d > budget_ns
		if missed {
			misses++
		}
		overrun := if missed { d - budget_ns } else { u64(0) }
		samples << TimingSample{
			iteration:  i
			elapsed_ns: d
			missed:     missed
			overrun_ns: overrun
		}
		sorted << d
	}

	return build_report_from_buffers(profile, domain, budget_ns, mut samples, mut sorted,
		misses)
}

// WorkloadFn executes one iteration of a measured workload receiving caller-owned user_data
// without closure heap allocations under -gc none.
pub type WorkloadFn = fn (int, voidptr) !

// measure runs warmup_iterations (unrecorded) followed by iterations recorded executions
// of workload against src (deriving ClockDomain automatically from src.domain_id()).
// Works with both clock.MonotonicClock.monotonic_source() and clock.ManualClock.monotonic_source().
// Rejects nil workload or invalid src with err_invalid_options.
pub fn measure(opts MeasureOptions, src context.MonotonicClockRef, workload fn (int) !) !TimingReport {
	opts.validate()!
	if !src.is_valid() || workload == unsafe { nil } {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid clock source or nil workload')
	}
	return run_measurement(opts, src, workload)
}

// measure_with_data is equivalent to measure() while threading caller-supplied user_data
// into workload(iter, user_data) with 0 closure heap allocations under -gc none.
pub fn measure_with_data(opts MeasureOptions, src context.MonotonicClockRef, user_data voidptr, workload WorkloadFn) !TimingReport {
	opts.validate()!
	if !src.is_valid() || workload == unsafe { nil } {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid clock source or nil workload')
	}
	return run_measurement_with_data(opts, src, user_data, workload)
}

fn reserve_measurement_lease(opts MeasureOptions, mut budget resources.Budget) !resources.Lease {
	per_sample := u64(sizeof(TimingSample)) + u64(sizeof(u64))
	n := u64(opts.iterations)
	if per_sample > 0 && n > max_u64 / per_sample {
		return errors.new_literal(err_overflow, .invalid_input, 'sample byte budget overflow')
	}
	total_bytes := n * per_sample
	return budget.acquire(total_bytes) or {
		code := errors.code_of(err)
		unsafe { err.free() }
		if code == resources.err_overflow {
			return errors.new_literal(err_overflow, .invalid_input, 'budget reservation overflow')
		}
		if code == resources.err_closed || code == resources.err_uninitialized {
			return errors.new_literal(err_invalid_options, .invalid_input, 'budget closed or uninitialized')
		}
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'sample memory budget exceeded')
	}
}

// measure_with_budget checks and reserves the exact sample + scratch byte cost
// (iterations * (sizeof(TimingSample) + sizeof(u64))) from budget before allocating storage.
// Retains the sample storage lease inside the returned TimingReport (released on report.destroy());
// releases the full lease immediately on any error before returning.
pub fn measure_with_budget(opts MeasureOptions, src context.MonotonicClockRef, mut budget resources.Budget, workload fn (int) !) !TimingReport {
	opts.validate()!
	if !src.is_valid() || workload == unsafe { nil } {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid clock source or nil workload')
	}
	mut lease := reserve_measurement_lease(opts, mut budget)!
	mut committed := false
	defer {
		if !committed {
			lease.close()
		}
	}

	mut rep := run_measurement(opts, src, workload)!
	rep.mem_lease = lease
	committed = true
	return rep
}

// measure_with_budget_and_data combines measure_with_budget() with caller-owned user_data
// passed to workload(iter, user_data) at 0 closure heap allocations under -gc none.
pub fn measure_with_budget_and_data(opts MeasureOptions, src context.MonotonicClockRef, mut budget resources.Budget, user_data voidptr, workload WorkloadFn) !TimingReport {
	opts.validate()!
	if !src.is_valid() || workload == unsafe { nil } {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid clock source or nil workload')
	}
	mut lease := reserve_measurement_lease(opts, mut budget)!
	mut committed := false
	defer {
		if !committed {
			lease.close()
		}
	}

	mut rep := run_measurement_with_data(opts, src, user_data, workload)!
	rep.mem_lease = lease
	committed = true
	return rep
}

fn run_measurement_with_data(opts MeasureOptions, src context.MonotonicClockRef, user_data voidptr, workload WorkloadFn) !TimingReport {
	domain := if src.domain_id() == 0 {
		ClockDomain.monotonic_local
	} else {
		ClockDomain.monotonic_manual
	}
	for w in 0 .. opts.warmup_iterations {
		workload(w, user_data) or {
			if err == error_sentinel {
				return errors.new_literal(err_workload_failed, .internal, 'warmup workload failed')
			}
			errors.destroy_error_payload(err)
			unsafe { err.free() }
			return errors.new_literal(err_workload_failed, .internal, 'warmup workload failed')
		}
	}
	mut samples := []TimingSample{cap: opts.iterations}
	mut sorted := []u64{cap: opts.iterations}
	mut committed := false
	defer {
		if !committed {
			if samples.cap > 0 {
				unsafe { samples.free() }
			}
			if sorted.cap > 0 {
				unsafe { sorted.free() }
			}
		}
	}
	budget_ns := u64(opts.deadline_budget)
	mut misses := 0
	for i in 0 .. opts.iterations {
		t0 := src.now_ns()
		workload(i, user_data) or {
			if err == error_sentinel {
				return errors.new_literal(err_workload_failed, .internal, 'workload failed')
			}
			errors.destroy_error_payload(err)
			unsafe { err.free() }
			return errors.new_literal(err_workload_failed, .internal, 'workload failed')
		}
		t1 := src.now_ns()
		elapsed := if t1 >= t0 { t1 - t0 } else { u64(0) }
		missed := elapsed > budget_ns
		if missed {
			misses++
		}
		overrun := if missed { elapsed - budget_ns } else { u64(0) }
		samples << TimingSample{
			iteration:  i
			elapsed_ns: elapsed
			missed:     missed
			overrun_ns: overrun
		}
		sorted << elapsed
	}
	rep := build_report_from_buffers(opts.profile, domain, budget_ns, mut samples, mut sorted,
		misses)!
	committed = true
	return rep
}

fn run_measurement(opts MeasureOptions, src context.MonotonicClockRef, workload fn (int) !) !TimingReport {
	domain := if src.domain_id() == 0 {
		ClockDomain.monotonic_local
	} else {
		ClockDomain.monotonic_manual
	}
	for w in 0 .. opts.warmup_iterations {
		workload(w) or {
			if err == error_sentinel {
				return errors.new_literal(err_workload_failed, .internal, 'warmup workload failed')
			}
			errors.destroy_error_payload(err)
			unsafe { err.free() }
			return errors.new_literal(err_workload_failed, .internal, 'warmup workload failed')
		}
	}
	mut samples := []TimingSample{cap: opts.iterations}
	mut sorted := []u64{cap: opts.iterations}
	mut committed := false
	defer {
		if !committed {
			if samples.cap > 0 {
				unsafe { samples.free() }
			}
			if sorted.cap > 0 {
				unsafe { sorted.free() }
			}
		}
	}
	budget_ns := u64(opts.deadline_budget)
	mut misses := 0
	for i in 0 .. opts.iterations {
		t0 := src.now_ns()
		workload(i) or {
			if err == error_sentinel {
				return errors.new_literal(err_workload_failed, .internal, 'workload failed')
			}
			errors.destroy_error_payload(err)
			unsafe { err.free() }
			return errors.new_literal(err_workload_failed, .internal, 'workload failed')
		}
		t1 := src.now_ns()
		elapsed := if t1 >= t0 { t1 - t0 } else { u64(0) }
		missed := elapsed > budget_ns
		if missed {
			misses++
		}
		overrun := if missed { elapsed - budget_ns } else { u64(0) }
		samples << TimingSample{
			iteration:  i
			elapsed_ns: elapsed
			missed:     missed
			overrun_ns: overrun
		}
		sorted << elapsed
	}
	rep := build_report_from_buffers(opts.profile, domain, budget_ns, mut samples, mut sorted,
		misses)!
	committed = true
	return rep
}

fn nearest_rank_percentile(sorted []u64, p u64) u64 {
	n := u64(sorted.len)
	rank := (p * n + 99) / 100
	idx := if rank == 0 {
		0
	} else if int(rank - 1) >= sorted.len {
		sorted.len - 1
	} else {
		int(rank - 1)
	}
	return sorted[idx]
}

fn sort_u64_inplace(mut a []u64) {
	n := a.len
	if n < 2 {
		return
	}
	mut start := n / 2
	for start > 0 {
		start--
		sift_down_u64(mut a, start, n)
	}
	mut end := n
	for end > 1 {
		end--
		tmp := a[0]
		a[0] = a[end]
		a[end] = tmp
		sift_down_u64(mut a, 0, end)
	}
}

fn sift_down_u64(mut a []u64, root_idx int, limit int) {
	if limit <= 1 {
		return
	}
	end := limit - 1
	mut root := root_idx
	for {
		if root > (end - 1) / 2 {
			break
		}
		left := 2 * root + 1
		mut swap_idx := root
		if a[swap_idx] < a[left] {
			swap_idx = left
		}
		right := left + 1
		if right < limit && a[swap_idx] < a[right] {
			swap_idx = right
		}
		if swap_idx == root {
			break
		}
		tmp := a[root]
		a[root] = a[swap_idx]
		a[swap_idx] = tmp
		root = swap_idx
	}
}
