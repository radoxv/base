// Module validate performs non-mutating boundary validation and deterministic violation
// aggregation. Does not redefine base.types.Range, base.types.Bounded, or base.types.Validated.
module validate

import base.types
import base.errors

// Local stable error codes for module validate (3000..3099).
pub const err_invalid_limit = 3001
pub const err_validation_failed = 3002
pub const err_report_full = 3003
pub const err_invalid_path = 3004
pub const err_step_limit_exceeded = 3005
pub const err_depth_limit_exceeded = 3006
pub const err_uninitialized = 3007
pub const err_nil_rule = 3008

// Violation records a single boundary validation failure with a stable path and numeric code.
// Private fields preserve path invariants; diagnostic messages must never contain raw secrets.
// Single owner of cloned strings; call destroy() under -gc none.
pub struct Violation {
	path_str string
	err_code int
	msg_str  string
}

// ViolationView is a non-owning read-only view of a Violation (no destroy() method).
// Valid only while the owning Report or Violation lives.
pub struct ViolationView {
pub:
	path    string
	code    int
	message string
}

fn is_valid_utf8(s string) bool {
	mut i := 0
	for i < s.len {
		b0 := s[i]
		if b0 <= 0x7f {
			i++
		} else if b0 >= 0xc2 && b0 <= 0xdf {
			if s.len - i < 2 || (s[i + 1] & 0xc0) != 0x80 {
				return false
			}
			i += 2
		} else if b0 >= 0xe0 && b0 <= 0xef {
			if s.len - i < 3 {
				return false
			}
			b1 := s[i + 1]
			b2 := s[i + 2]
			if (b2 & 0xc0) != 0x80 {
				return false
			}
			if b0 == 0xe0 {
				if b1 < 0xa0 || b1 > 0xbf {
					return false
				}
			} else if b0 == 0xed {
				if b1 < 0x80 || b1 > 0x9f {
					return false
				}
			} else if (b1 & 0xc0) != 0x80 {
				return false
			}
			i += 3
		} else if b0 >= 0xf0 && b0 <= 0xf4 {
			if s.len - i < 4 {
				return false
			}
			b1 := s[i + 1]
			b2 := s[i + 2]
			b3 := s[i + 3]
			if (b2 & 0xc0) != 0x80 || (b3 & 0xc0) != 0x80 {
				return false
			}
			if b0 == 0xf0 {
				if b1 < 0x90 || b1 > 0xbf {
					return false
				}
			} else if b0 == 0xf4 {
				if b1 < 0x80 || b1 > 0x8f {
					return false
				}
			} else if (b1 & 0xc0) != 0x80 {
				return false
			}
			i += 4
		} else {
			return false
		}
	}
	return true
}

fn is_valid_path(p string) bool {
	if p == '' {
		return false
	}
	for i := 0; i < p.len; i++ {
		b := p[i]
		if b < 0x20 || b == 0x7f {
			return false
		}
	}
	return is_valid_utf8(p)
}

fn is_valid_segment(s string) bool {
	if s == '' {
		return false
	}
	for i := 0; i < s.len; i++ {
		b := s[i]
		if b < 0x20 || b == 0x7f || b == 0x2e {
			return false
		}
	}
	return is_valid_utf8(s)
}

// new_violation constructs an owned Violation after checking that path is non-empty,
// valid UTF-8, and free of control/NUL bytes.
pub fn new_violation(path string, code int, message string) !Violation {
	if !is_valid_path(path) {
		return errors.new_literal(err_invalid_path, .invalid_input, 'invalid violation path')
	}
	return Violation{
		path_str: path.clone()
		err_code: code
		msg_str:  message.clone()
	}
}

// path returns a borrowed view of the violation path.
pub fn (v Violation) path() string {
	return v.path_str
}

// code returns the stable numeric violation code.
pub fn (v Violation) code() int {
	return v.err_code
}

// message returns a borrowed view of the safe diagnostic message.
pub fn (v Violation) message() string {
	return v.msg_str
}

// view returns a non-owning ViolationView borrowing v's strings.
pub fn (v Violation) view() ViolationView {
	return ViolationView{
		path:    v.path_str
		code:    v.err_code
		message: v.msg_str
	}
}

// clone returns an independent owned copy of v.
pub fn (v Violation) clone() Violation {
	return Violation{
		path_str: v.path_str.clone()
		err_code: v.err_code
		msg_str:  v.msg_str.clone()
	}
}

// destroy releases owned string buffers idempotently on the single owner under -gc none.
pub fn (mut v Violation) destroy() {
	if v.path_str.len > 0 {
		unsafe { v.path_str.free() }
	}
	if v.msg_str.len > 0 {
		unsafe { v.msg_str.free() }
	}
	v = Violation{}
}

// Report aggregates Violations up to an explicit positive cap in deterministic insertion order.
// Zero value Report{} has initialized == false and is_valid() == false (fail closed).
// Single owner; call destroy() under -gc none. Not thread-safe.
pub struct Report {
	max_violations int
	initialized    bool
mut:
	items     []Violation
	truncated bool
}

fn max_report_violations() u64 {
	// Guard V managed-array byte-size calculation (cap * sizeof(Violation) + 31 <= max_int).
	return (u64(max_int) - u64(31)) / u64(sizeof(Violation))
}

fn max_context_depth() u64 {
	// Guard V managed-array byte-size calculation (cap * sizeof(string) + 31 <= max_int).
	return (u64(max_int) - u64(31)) / u64(sizeof(string))
}

// new_report constructs a Report with explicit positive max_violations (no hidden default).
// Rejects max_violations <= 0 or allocation-overflowing values with err_invalid_limit. Pre-allocates exact capacity.
pub fn new_report(max_violations int) !Report {
	if max_violations <= 0 {
		return errors.new_literal(err_invalid_limit, .invalid_input, 'max_violations must be > 0')
	}
	if u64(max_violations) > max_report_violations() {
		return errors.new_literal(err_invalid_limit, .invalid_input, 'max_violations exceeds allocation limit')
	}
	return Report{
		max_violations: max_violations
		initialized:    true
		items:          []Violation{cap: max_violations}
		truncated:      false
	}
}

// add appends a Violation with stable path, code, and message.
// Fails with err_uninitialized on zero value, err_invalid_path on malformed path.
// When len == cap, sets truncated = true, leaves existing items unchanged, and returns err_report_full.
pub fn (mut r Report) add(path string, code int, message string) ! {
	if !r.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized validation report')
	}
	if !is_valid_path(path) {
		return errors.new_literal(err_invalid_path, .invalid_input, 'invalid violation path')
	}
	if r.items.len >= r.max_violations {
		r.truncated = true
		return errors.new_literal(err_report_full, .limit_exceeded, 'validation report is full')
	}
	v := new_violation(path, code, message)!
	r.items << v
}

// add_error extracts code and message from err without taking ownership of err.
// Caller remains responsible for releasing err under -gc none.
pub fn (mut r Report) add_error(path string, err IError) ! {
	if !r.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized validation report')
	}
	if err is none {
		return errors.new_literal(err_validation_failed, .invalid_input, 'nil error')
	}
	r.add(path, err.code(), err.msg())!
}

// is_valid reports true iff r is initialized, has 0 violations, and was not truncated.
pub fn (r Report) is_valid() bool {
	return r.initialized && r.items.len == 0 && !r.truncated
}

// is_truncated reports whether at least one violation was rejected due to max_violations.
pub fn (r Report) is_truncated() bool {
	return r.truncated
}

// len returns the number of recorded violations.
pub fn (r Report) len() int {
	return r.items.len
}

// cap returns the configured maximum violation capacity.
pub fn (r Report) cap() int {
	return r.max_violations
}

// at returns a non-owning ViolationView at index, or none if out of bounds.
// Valid only while r lives.
pub fn (r Report) at(index int) ?ViolationView {
	if index < 0 || index >= r.items.len {
		return none
	}
	return r.items[index].view()
}

// to_error returns none when is_valid(), otherwise an owned StructuredError
// with code err_validation_failed (or err_uninitialized if uninitialized).
// Release with errors.destroy_error() under -gc none.
pub fn (r Report) to_error() ?IError {
	if !r.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized validation report')
	}
	if r.is_valid() {
		return none
	}
	return errors.new_literal(err_validation_failed, .invalid_input, 'validation failed')
}

// destroy releases all owned violations and backing storage idempotently under -gc none.
pub fn (mut r Report) destroy() {
	for i in 0 .. r.items.len {
		mut item := r.items[i]
		item.destroy()
	}
	if r.items.cap > 0 {
		unsafe { r.items.free() }
	}
	r = Report{}
}

// Rule validates a value T (without library-side mutation of T), appending violations to Report.
pub type Rule[T] = fn (T, mut Report) !

// check runs a single rule on value and returns an owned Report.
// Rejects nil rule with err_nil_rule and max_violations <= 0 (or allocation overflow) with err_invalid_limit.
pub fn check[T](value T, rule Rule[T], max_violations int) !Report {
	if max_violations <= 0 {
		return errors.new_literal(err_invalid_limit, .invalid_input, 'max_violations must be > 0')
	}
	if u64(max_violations) > max_report_violations() {
		return errors.new_literal(err_invalid_limit, .invalid_input, 'max_violations exceeds allocation limit')
	}
	if rule == unsafe { nil } {
		return errors.new_literal(err_nil_rule, .invalid_input, 'validation rule cannot be nil')
	}
	mut rep_ptr := unsafe { &Report(vcalloc(sizeof(Report))) }
	if rep_ptr == unsafe { nil } {
		return errors.new_literal(errors.Code.unavailable.int(), .unavailable, 'failed to allocate validation report')
	}
	*rep_ptr = new_report(max_violations) or {
		unsafe { free(rep_ptr) }
		return err
	}
	rule(value, mut *rep_ptr) or {
		if err.code() == err_report_full && rep_ptr.is_truncated() {
			errors.destroy_error_payload(err)
			unsafe { err.free() }
			out := *rep_ptr
			unsafe { free(rep_ptr) }
			return out
		}
		rep_ptr.destroy()
		unsafe { free(rep_ptr) }
		return err
	}
	out := *rep_ptr
	unsafe { free(rep_ptr) }
	return out
}

// check_all runs rules in deterministic slice order.
// Rejects any nil rule with err_nil_rule. Stops cleanly if Report reaches max_violations
// (preserving truncated = true in the returned Report).
pub fn check_all[T](value T, rules []Rule[T], max_violations int) !Report {
	if max_violations <= 0 {
		return errors.new_literal(err_invalid_limit, .invalid_input, 'max_violations must be > 0')
	}
	if u64(max_violations) > max_report_violations() {
		return errors.new_literal(err_invalid_limit, .invalid_input, 'max_violations exceeds allocation limit')
	}
	for i := 0; i < rules.len; i++ {
		rule := rules[i]
		if rule == unsafe { nil } {
			return errors.new_literal(err_nil_rule, .invalid_input, 'validation rule cannot be nil')
		}
	}
	mut rep_ptr := unsafe { &Report(vcalloc(sizeof(Report))) }
	if rep_ptr == unsafe { nil } {
		return errors.new_literal(errors.Code.unavailable.int(), .unavailable, 'failed to allocate validation report')
	}
	*rep_ptr = new_report(max_violations) or {
		unsafe { free(rep_ptr) }
		return err
	}
	for i := 0; i < rules.len; i++ {
		rule := rules[i]
		rule(value, mut *rep_ptr) or {
			if err.code() == err_report_full && rep_ptr.is_truncated() {
				errors.destroy_error_payload(err)
				unsafe { err.free() }
				break
			}
			rep_ptr.destroy()
			unsafe { free(rep_ptr) }
			return err
		}
	}
	out := *rep_ptr
	unsafe { free(rep_ptr) }
	return out
}

// ValidationLimits configures explicit positive resource bounds for metered boundary validation.
// Zero values fail closed (no hidden defaults).
pub struct ValidationLimits {
pub:
	max_violations int
	max_steps      int
	max_depth      int
}

// validate verifies all three limits are strictly positive and within allocation bounds.
pub fn (l ValidationLimits) validate() ! {
	if l.max_violations <= 0 || l.max_steps <= 0 || l.max_depth <= 0 {
		return errors.new_literal(err_invalid_limit, .invalid_input, 'validation limits must be > 0')
	}
	if u64(l.max_violations) > max_report_violations() || u64(l.max_depth) > max_context_depth() {
		return errors.new_literal(err_invalid_limit, .invalid_input, 'validation limits exceed allocation limit')
	}
}

// ValidationContext tracks nested dot-joined path segments, explicitly metered step budget,
// and violation Report. Zero value and post-into_report() states have is_valid() == false.
// Single owner; call destroy() under -gc none.
pub struct ValidationContext {
	limits      ValidationLimits
	initialized bool
mut:
	steps  int
	path   []string
	report Report
}

// new_context creates a ValidationContext with explicit positive limits.
pub fn new_context(limits ValidationLimits) !ValidationContext {
	limits.validate()!
	rep := new_report(limits.max_violations)!
	return ValidationContext{
		limits:      limits
		initialized: true
		steps:       0
		path:        []string{cap: limits.max_depth}
		report:      rep
	}
}

// step charges one unit of metered work; fails with err_uninitialized if not initialized
// or err_step_limit_exceeded if steps >= max_steps (state unchanged on error).
pub fn (mut vc ValidationContext) step() ! {
	if !vc.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized validation context')
	}
	if vc.steps >= vc.limits.max_steps {
		return errors.new_literal(err_step_limit_exceeded, .limit_exceeded, 'validation step limit exceeded')
	}
	vc.steps++
}

// enter pushes a path segment onto the active prefix stack.
// Rejects empty, invalid UTF-8, control/NUL bytes, or '.' inside segment with err_invalid_path,
// and depth >= max_depth with err_depth_limit_exceeded (state unchanged on error).
pub fn (mut vc ValidationContext) enter(segment string) ! {
	if !vc.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized validation context')
	}
	if !is_valid_segment(segment) {
		return errors.new_literal(err_invalid_path, .invalid_input, 'invalid path segment')
	}
	if vc.path.len >= vc.limits.max_depth {
		return errors.new_literal(err_depth_limit_exceeded, .limit_exceeded, 'validation depth limit exceeded')
	}
	vc.path << segment.clone()
}

// leave pops and frees the innermost path segment (safe no-op if stack is empty).
pub fn (mut vc ValidationContext) leave() {
	if vc.path.len == 0 {
		return
	}
	mut last := vc.path.pop()
	unsafe { last.free() }
}

// add_violation records a violation at the current path prefix joined with field.
pub fn (mut vc ValidationContext) add_violation(field string, code int, message string) ! {
	if !vc.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized validation context')
	}
	if !is_valid_path(field) {
		return errors.new_literal(err_invalid_path, .invalid_input, 'invalid violation path')
	}
	if vc.path.len == 0 {
		vc.report.add(field, code, message)!
		return
	}
	mut total_len_u64 := u64(field.len)
	for seg in vc.path {
		total_len_u64 += u64(seg.len) + u64(1)
		if total_len_u64 >= u64(max_int) {
			return errors.new_literal(err_invalid_path, .invalid_input, 'violation path length overflow')
		}
	}
	total_len := int(total_len_u64)
	mut buf := unsafe { malloc_noscan(total_len + 1) }
	defer {
		unsafe { free(buf) }
	}
	mut pos := 0
	for seg in vc.path {
		unsafe { vmemcpy(buf + pos, seg.str, seg.len) }
		pos += seg.len
		unsafe {
			buf[pos] = `.`
		}
		pos++
	}
	unsafe {
		vmemcpy(buf + pos, field.str, field.len)
		buf[total_len] = 0
	}
	full_path := unsafe { tos(buf, total_len) }
	vc.report.add(full_path, code, message)!
}

// steps_used returns the number of work steps charged so far.
pub fn (vc ValidationContext) steps_used() int {
	return vc.steps
}

// depth returns the current path nesting depth.
pub fn (vc ValidationContext) depth() int {
	return vc.path.len
}

// is_valid reports whether vc is initialized and its embedded Report is valid.
pub fn (vc ValidationContext) is_valid() bool {
	return vc.initialized && vc.report.is_valid()
}

// report returns a read-only reference to the accumulated Report.
pub fn (vc &ValidationContext) report() &Report {
	return &vc.report
}

// into_report transfers ownership of the built Report out of vc and marks vc uninitialized.
// Caller must call vc.destroy() to free remaining path buffers, and report.destroy() on the result.
pub fn (mut vc ValidationContext) into_report() !Report {
	if !vc.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized validation context')
	}
	out := vc.report
	remaining_path := vc.path
	vc = ValidationContext{
		path: remaining_path
	}
	return out
}

// destroy releases path segments and any unextracted Report idempotently under -gc none.
pub fn (mut vc ValidationContext) destroy() {
	if vc.path.cap > 0 {
		// []string.free() frees each live element string once and the backing buffer.
		unsafe { vc.path.free() }
	}
	vc.report.destroy()
	vc = ValidationContext{}
}

// CrossFieldRule defines a multi-field invariant evaluated under a metered ValidationContext.
pub struct CrossFieldRule[T] {
pub:
	name     string
	fields   []string
	check_fn fn (T, mut ValidationContext) ! = unsafe { nil }
}

// check_cross_field evaluates cross-field rules in order within explicit ValidationLimits.
// Rejects any rule with nil check_fn (err_nil_rule), charges one step per rule before invocation,
// and returns an owned Report.
pub fn check_cross_field[T](value T, rules []CrossFieldRule[T], limits ValidationLimits) !Report {
	limits.validate()!
	for rule in rules {
		if rule.check_fn == unsafe { nil } {
			return errors.new_literal(err_nil_rule, .invalid_input, 'cross-field rule check_fn cannot be nil')
		}
	}
	mut vc_ptr := unsafe { &ValidationContext(vcalloc(sizeof(ValidationContext))) }
	if vc_ptr == unsafe { nil } {
		return errors.new_literal(errors.Code.unavailable.int(), .unavailable, 'failed to allocate validation context')
	}
	*vc_ptr = new_context(limits) or {
		unsafe { free(vc_ptr) }
		return err
	}
	for rule in rules {
		vc_ptr.step() or {
			vc_ptr.destroy()
			unsafe { free(vc_ptr) }
			return err
		}
		rule.check_fn(value, mut *vc_ptr) or {
			if err.code() == err_report_full && vc_ptr.report.is_truncated() {
				errors.destroy_error_payload(err)
				unsafe { err.free() }
				break
			}
			vc_ptr.destroy()
			unsafe { free(vc_ptr) }
			return err
		}
	}
	out := vc_ptr.into_report() or {
		vc_ptr.destroy()
		unsafe { free(vc_ptr) }
		return err
	}
	vc_ptr.destroy()
	unsafe { free(vc_ptr) }
	return out
}

// run_with_context executes check_fn against a metered ValidationContext whose lifecycle
// is managed internally so caller functions returning !Report remain 0-leak under -gc none.
// Rejects invalid limits (err_invalid_limit) or nil check_fn (err_nil_rule) without mutating value.
// Stops cleanly on err_report_full when report.is_truncated() is true.
pub fn run_with_context[T](value T, limits ValidationLimits, check_fn fn (T, mut ValidationContext) !) !Report {
	limits.validate()!
	if check_fn == unsafe { nil } {
		return errors.new_literal(err_nil_rule, .invalid_input, 'validation context callback cannot be nil')
	}
	mut vc_ptr := unsafe { &ValidationContext(vcalloc(sizeof(ValidationContext))) }
	if vc_ptr == unsafe { nil } {
		return errors.new_literal(errors.Code.unavailable.int(), .unavailable, 'failed to allocate validation context')
	}
	*vc_ptr = new_context(limits) or {
		unsafe { free(vc_ptr) }
		return err
	}
	check_fn(value, mut *vc_ptr) or {
		if err.code() != err_report_full || !vc_ptr.report.is_truncated() {
			vc_ptr.destroy()
			unsafe { free(vc_ptr) }
			return err
		}
		errors.destroy_error_payload(err)
		unsafe { err.free() }
	}
	out := vc_ptr.into_report() or {
		vc_ptr.destroy()
		unsafe { free(vc_ptr) }
		return err
	}
	vc_ptr.destroy()
	unsafe { free(vc_ptr) }
	return out
}

// check_range validates that value lies inside the half-open base.types.Range[T] bounds.
// Reuses base.types.Range[T] without redefining range semantics.
pub fn check_range[T](mut r Report, path string, value T, bounds types.Range[T]) ! {
	if !r.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized validation report')
	}
	if !is_valid_path(path) {
		return errors.new_literal(err_invalid_path, .invalid_input, 'invalid violation path')
	}
	if !bounds.is_valid() {
		r.add(path, types.err_invalid_range, 'invalid range')!
		return
	}
	if !bounds.contains(value) {
		r.add(path, types.err_out_of_bounds, 'value out of range')!
	}
}

// check_positive validates that value > 0 using base.types.positive semantics.
pub fn check_positive(mut r Report, path string, value i64) ! {
	if !r.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized validation report')
	}
	if !is_valid_path(path) {
		return errors.new_literal(err_invalid_path, .invalid_input, 'invalid violation path')
	}
	types.positive(value) or {
		code := err.code()
		errors.destroy_error(err)
		r.add(path, code, 'value must be positive')!
		return
	}
}

// check_non_empty_string validates non-empty valid UTF-8 using base.types.non_empty_string semantics.
pub fn check_non_empty_string(mut r Report, path string, value string) ! {
	if !r.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized validation report')
	}
	if !is_valid_path(path) {
		return errors.new_literal(err_invalid_path, .invalid_input, 'invalid violation path')
	}
	mut s := types.non_empty_string(value) or {
		code := err.code()
		errors.destroy_error(err)
		msg := if code == types.err_empty_input {
			'string cannot be empty'
		} else {
			'string contains invalid utf-8'
		}
		r.add(path, code, msg)!
		return
	}
	s.destroy()
}
