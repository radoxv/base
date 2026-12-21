// Module errors provides structured IError-compatible errors with stable semantic codes,
// structured fields with explicit policy-driven secret redaction, causal chaining,
// and bounded ErrorGroup. Zero internal imports; interoperates with V's native !T and IError.
module errors

// Maximum depth traversed by cause chain helpers to guarantee termination.
pub const max_cause_depth = 64

// Code defines the canonical semantic error categories (2000..2099) for base.errors
// and cross-module classification via category_of().
// Control flow must inspect numeric codes or categories rather than parsing diagnostic text.
pub enum Code {
	unknown        = 0
	invalid_input  = 2001
	not_found      = 2002
	closed         = 2003
	canceled       = 2004
	timeout        = 2005
	conflict       = 2006
	unavailable    = 2007
	limit_exceeded = 2008
	unsupported    = 2009
	corrupt        = 2010
	internal       = 2011
}

// int returns the stable integer representation of c.
pub fn (c Code) int() int {
	return int(c)
}

// code_from_int maps a known numeric code to Code, or Code.unknown if unrecognized.
pub fn code_from_int(n int) Code {
	return match n {
		2001 { .invalid_input }
		2002 { .not_found }
		2003 { .closed }
		2004 { .canceled }
		2005 { .timeout }
		2006 { .conflict }
		2007 { .unavailable }
		2008 { .limit_exceeded }
		2009 { .unsupported }
		2010 { .corrupt }
		2011 { .internal }
		else { .unknown }
	}
}

// code_name returns a static canonical ASCII label for a known Code.
pub fn code_name(c Code) string {
	return match c {
		.unknown { 'unknown' }
		.invalid_input { 'invalid_input' }
		.not_found { 'not_found' }
		.closed { 'closed' }
		.canceled { 'canceled' }
		.timeout { 'timeout' }
		.conflict { 'conflict' }
		.unavailable { 'unavailable' }
		.limit_exceeded { 'limit_exceeded' }
		.unsupported { 'unsupported' }
		.corrupt { 'corrupt' }
		.internal { 'internal' }
	}
}

// Field attaches structured key/value context to a StructuredError.
// Private fields preserve redaction invariants; single owner; call destroy() under -gc none.
pub struct Field {
	k        string
	v        string
	redacted bool
}

// FieldView is a non-owning read-only view of a Field (no destroy() method).
// Valid only while the owning StructuredError or Field lives.
pub struct FieldView {
pub:
	key      string
	value    string
	redacted bool
}

// RedactionPolicy configures explicit key-based secret redaction (mechanism separated from policy).
// Both sensitive_keys (at least one non-empty pattern) and replacement (non-empty) are mandatory.
pub struct RedactionPolicy {
pub:
	sensitive_keys []string
	replacement    string
}

// validate verifies that p defines at least one non-empty pattern and a non-empty replacement.
pub fn (p RedactionPolicy) validate() ! {
	if p.sensitive_keys.len == 0 || p.replacement.len == 0 {
		return new_literal(Code.invalid_input.int(), .invalid_input, 'invalid redaction policy')
	}
	for pat in p.sensitive_keys {
		if pat.len == 0 {
			return new_literal(Code.invalid_input.int(), .invalid_input, 'invalid redaction policy')
		}
	}
}

fn ascii_to_lower(b u8) u8 {
	if b >= `A` && b <= `Z` {
		return b + 32
	}
	return b
}

fn contains_ascii_ci(haystack string, needle string) bool {
	if needle == '' || needle.len > haystack.len {
		return false
	}
	limit := haystack.len - needle.len
	for i := 0; i <= limit; i++ {
		mut matched := true
		for j := 0; j < needle.len; j++ {
			if ascii_to_lower(haystack[i + j]) != ascii_to_lower(needle[j]) {
				matched = false
				break
			}
		}
		if matched {
			return true
		}
	}
	return false
}

// field constructs a non-secret owned Field by cloning key and value.
pub fn field(key string, value string) Field {
	return Field{
		k:        key.clone()
		v:        value.clone()
		redacted: false
	}
}

// secret_field constructs a redacted Field using policy.replacement without ever accepting
// or storing secret bytes in memory. Fails closed with Code.invalid_input if policy is invalid.
pub fn secret_field(key string, policy RedactionPolicy) !Field {
	policy.validate()!
	return Field{
		k:        key.clone()
		v:        policy.replacement.clone()
		redacted: true
	}
}

// field_with_policy creates an owned Field, replacing value with policy.replacement when key
// matches any pattern in policy.sensitive_keys (ASCII case-insensitive substring).
// Fails closed with Code.invalid_input if policy is invalid.
pub fn field_with_policy(key string, value string, policy RedactionPolicy) !Field {
	policy.validate()!
	for pat in policy.sensitive_keys {
		if contains_ascii_ci(key, pat) {
			return Field{
				k:        key.clone()
				v:        policy.replacement.clone()
				redacted: true
			}
		}
	}
	return Field{
		k:        key.clone()
		v:        value.clone()
		redacted: false
	}
}

// key returns a borrowed view of the field key.
pub fn (f Field) key() string {
	return f.k
}

// value returns a borrowed view of the field value (always the redaction marker when is_redacted()).
pub fn (f Field) value() string {
	return f.v
}

// is_redacted reports whether this field was redacted.
pub fn (f Field) is_redacted() bool {
	return f.redacted
}

// view returns a non-owning FieldView borrowing f's buffers.
pub fn (f Field) view() FieldView {
	return FieldView{
		key:      f.k
		value:    f.v
		redacted: f.redacted
	}
}

// clone returns an independent owned copy of f.
pub fn (f Field) clone() Field {
	return Field{
		k:        f.k.clone()
		v:        f.v.clone()
		redacted: f.redacted
	}
}

// destroy releases owned string buffers idempotently on the single owner under -gc none.
pub fn (mut f Field) destroy() {
	if f.k.len > 0 {
		unsafe { f.k.free() }
	}
	if f.v.len > 0 {
		unsafe { f.v.free() }
	}
	f = Field{}
}

// destroy_fields releases every owned Field in fields and frees the slice backing array
// idempotently under -gc none (useful after errors.with_fields, which clones fields).
pub fn destroy_fields(mut fields []Field) {
	for i in 0 .. fields.len {
		fields[i].destroy()
	}
	if fields.cap > 0 {
		unsafe { fields.free() }
	}
	fields = []Field{}
}

// StructuredError implements V's native IError with a stable numeric code,
// semantic category, safe message, optional structured fields, and optional owned causal error.
// Under -gc none, release via errors.destroy_error(err) so nested fields and causes are freed.
pub struct StructuredError {
	Error
	err_code     int
	err_category Code
mut:
	err_msg    string
	owns_msg   bool
	err_fields []Field
	has_cause  bool
	cause_err  IError = none
}

// code returns the stable numeric error code (IError contract).
pub fn (e StructuredError) code() int {
	return e.err_code
}

// category returns the semantic Code category attached to e.
pub fn (e StructuredError) category() Code {
	return e.err_category
}

// msg returns a borrowed view of the diagnostic message (IError contract).
pub fn (e StructuredError) msg() string {
	return e.err_msg
}

// field_count returns the number of structured context fields attached to e.
pub fn (e StructuredError) field_count() int {
	return e.err_fields.len
}

// field_at returns a non-owning FieldView at index, or none if out of bounds.
pub fn (e StructuredError) field_at(index int) ?FieldView {
	if index < 0 || index >= e.err_fields.len {
		return none
	}
	return e.err_fields[index].view()
}

// cause returns a borrowed view of the wrapped cause error, or none.
pub fn (e StructuredError) cause() ?IError {
	if !e.has_cause {
		return none
	}
	return e.cause_err
}

fn int_decimal_len(val int) int {
	if val == 0 {
		return 1
	}
	mut len := 0
	mut mag := u64(0)
	if val < 0 {
		len = 1
		mag = u64(-(i64(val) + 1)) + u64(1)
	} else {
		mag = u64(val)
	}
	for mag > 0 {
		len++
		mag /= 10
	}
	return len
}

fn write_int_to_buf(buf &u8, offset int, val int) int {
	mut pos := offset
	if val == 0 {
		unsafe {
			buf[pos] = `0`
		}
		return pos + 1
	}
	mut mag := u64(0)
	if val < 0 {
		unsafe {
			buf[pos] = `-`
		}
		pos++
		mag = u64(-(i64(val) + 1)) + u64(1)
	} else {
		mag = u64(val)
	}
	mut tmp := [20]u8{}
	mut idx := 0
	for mag > 0 {
		tmp[idx] = u8(`0` + (mag % 10))
		mag /= 10
		idx++
	}
	for idx > 0 {
		idx--
		unsafe {
			buf[pos] = tmp[idx]
		}
		pos++
	}
	return pos
}

fn write_str_to_buf(buf &u8, offset int, s string) int {
	if s == '' {
		return offset
	}
	unsafe {
		vmemcpy(buf + offset, s.str, s.len)
	}
	return offset + s.len
}

// format_safe formats code, message, and fields into an owned string without exposing redacted secrets.
// Caller owns the returned string and must free it under -gc none.
pub fn (e StructuredError) format_safe() string {
	code_len := u64(int_decimal_len(e.err_code))
	mut total := u64(1) + code_len + u64(2) + u64(e.err_msg.len)
	if e.err_fields.len > 0 {
		total += u64(3)
		for i, f in e.err_fields {
			if i > 0 {
				total += u64(2)
			}
			total += u64(f.k.len) + u64(1) + u64(f.v.len)
		}
	}
	if total >= u64(max_int) {
		panic('format_safe length overflow')
	}
	raw := unsafe { malloc_noscan(int(total) + 1) }
	mut pos := 0
	unsafe {
		raw[pos] = `[`
	}
	pos++
	pos = write_int_to_buf(raw, pos, e.err_code)
	pos = write_str_to_buf(raw, pos, '] ')
	pos = write_str_to_buf(raw, pos, e.err_msg)
	if e.err_fields.len > 0 {
		pos = write_str_to_buf(raw, pos, ' (')
		for i, f in e.err_fields {
			if i > 0 {
				pos = write_str_to_buf(raw, pos, ', ')
			}
			pos = write_str_to_buf(raw, pos, f.k)
			unsafe {
				raw[pos] = `=`
			}
			pos++
			pos = write_str_to_buf(raw, pos, f.v)
		}
		unsafe {
			raw[pos] = `)`
		}
		pos++
	}
	unsafe {
		raw[pos] = 0
		return tos(raw, pos)
	}
}

// new_literal constructs a StructuredError backed by an audited static string literal
// (no heap message/fields). Callers MUST only pass compile-time string literals.
// Safe to release with errors.destroy_error(err) (or unsafe { err.free() }) under -gc none.
pub fn new_literal(code int, category Code, literal_message string) IError {
	return IError(&StructuredError{
		err_code:     code
		err_category: category
		err_msg:      literal_message
		owns_msg:     false
	})
}

// new constructs a StructuredError owning a cloned copy of message with category inferred from code.
// Under -gc none, release with errors.destroy_error(err).
pub fn new(code int, message string) IError {
	return new_categorized(code, code_from_int(code), message)
}

// new_categorized constructs a StructuredError with an explicit local code and semantic category.
// Under -gc none, release with errors.destroy_error(err).
pub fn new_categorized(code int, category Code, message string) IError {
	return IError(&StructuredError{
		err_code:     code
		err_category: category
		err_msg:      message.clone()
		owns_msg:     true
	})
}

// invalid constructs a Code.invalid_input error tagged with the offending field name
// (storing only the safe diagnostic message, never raw caller input values).
// Under -gc none, release with errors.destroy_error(err).
pub fn invalid(field_name string, safe_message string) IError {
	mut fields := []Field{cap: 1}
	fields << field('field', field_name)
	return IError(&StructuredError{
		err_code:     Code.invalid_input.int()
		err_category: .invalid_input
		err_msg:      safe_message.clone()
		owns_msg:     true
		err_fields:   fields
	})
}

// with_fields constructs a StructuredError owning cloned copies of message and fields.
// Caller retains ownership of the input fields slice.
// Under -gc none, release with errors.destroy_error(err).
pub fn with_fields(code int, category Code, message string, fields []Field) IError {
	mut cloned := []Field{cap: fields.len}
	for i in 0 .. fields.len {
		f := fields[i]
		cloned << Field{
			k:        if f.k.len > 0 { f.k.clone() } else { '' }
			v:        if f.v.len > 0 { f.v.clone() } else { '' }
			redacted: f.redacted
		}
	}
	return IError(&StructuredError{
		err_code:     code
		err_category: category
		err_msg:      message.clone()
		owns_msg:     true
		err_fields:   cloned
	})
}

// wrap wraps cause with message while preserving cause.code() and category_of(cause).
// Ownership transfer: the returned error owns cause (valid for StructuredError and static-literal
// MessageError; foreign custom IError with private heap buffers must be adapted first).
// Calling destroy_error(outer) frees the full causal chain.
pub fn wrap(cause IError, message string) IError {
	return wrap_with_code(cause, code_of(cause), category_of(cause), message)
}

// wrap_with_code wraps cause with an explicit outer code, category, and message.
// Ownership transfer: the returned error owns cause; destroy_error(outer) frees the full chain.
pub fn wrap_with_code(cause IError, code int, category Code, message string) IError {
	return IError(&StructuredError{
		err_code:     code
		err_category: category
		err_msg:      message.clone()
		owns_msg:     true
		has_cause:    cause !is none
		cause_err:    cause
	})
}

// code_of returns err.code() (0 for none).
pub fn code_of(err IError) int {
	if err is none {
		return 0
	}
	return err.code()
}

// category_of returns the semantic Code category of err (inferring from code_from_int for non-StructuredError).
pub fn category_of(err IError) Code {
	if err is none {
		return .unknown
	}
	if err is StructuredError {
		return err.err_category
	}
	return code_from_int(err.code())
}

// cause_of returns a borrowed handle to err's immediate wrapped cause, or none.
pub fn cause_of(err IError) ?IError {
	if err is StructuredError {
		return err.cause()
	}
	return none
}

// root_cause walks the causal chain (up to max_cause_depth) and returns a borrowed handle
// to the deepest underlying error.
pub fn root_cause(err IError) IError {
	if err is none {
		return err
	}
	mut cur := err
	for _ in 0 .. max_cause_depth {
		next := cause_of(cur) or { break }
		cur = next
	}
	return cur
}

// has_code reports whether err or any error in its causal chain (up to max_cause_depth)
// has the given stable numeric code.
pub fn has_code(err IError, code int) bool {
	if err is none {
		return false
	}
	mut cur := err
	for _ in 0 .. max_cause_depth + 1 {
		if code_of(cur) == code {
			return true
		}
		cur = cause_of(cur) or { break }
	}
	return false
}

// has_category reports whether err or any error in its causal chain (up to max_cause_depth)
// has the given semantic Code category.
pub fn has_category(err IError, category Code) bool {
	if err is none {
		return false
	}
	mut cur := err
	for _ in 0 .. max_cause_depth + 1 {
		if category_of(cur) == category {
			return true
		}
		cur = cause_of(cur) or { break }
	}
	return false
}

// field_count_of returns the number of structured fields on err (0 if not StructuredError).
pub fn field_count_of(err IError) int {
	if err is StructuredError {
		return err.err_fields.len
	}
	return 0
}

// field_at_of returns a non-owning FieldView at index on err, or none.
pub fn field_at_of(err IError, index int) ?FieldView {
	if err is StructuredError {
		return err.field_at(index)
	}
	return none
}

// format_safe formats any IError into an owned string without exposing redacted fields.
// For StructuredError, delegates to StructuredError.format_safe(); for other errors,
// renders "[<code>] <msg>". Returns an empty string on none.
// Caller owns any non-empty returned string and must free it under -gc none.
pub fn format_safe(err IError) string {
	if err is none {
		return ''
	}
	if err is StructuredError {
		return err.format_safe()
	}
	code := err.code()
	msg := err.msg()
	code_len := u64(int_decimal_len(code))
	total := u64(1) + code_len + u64(2) + u64(msg.len)
	if total >= u64(max_int) {
		panic('format_safe length overflow')
	}
	raw := unsafe { malloc_noscan(int(total) + 1) }
	mut pos := 0
	unsafe {
		raw[pos] = `[`
	}
	pos++
	pos = write_int_to_buf(raw, pos, code)
	pos = write_str_to_buf(raw, pos, '] ')
	pos = write_str_to_buf(raw, pos, msg)
	unsafe {
		raw[pos] = 0
		return tos(raw, pos)
	}
}

// destroy_error_payload releases owned internal buffers (message, fields, and full wrapped
// cause chain) of a StructuredError idempotently while leaving the outer IError box intact
// so callers inside an `or {}` block can follow it with `unsafe { err.free() }` cleanly under vlint VL006.
// Safe no-op on none, error_sentinel, or non-StructuredError.
pub fn destroy_error_payload(err IError) {
	if err is none || err == error_sentinel {
		return
	}
	mut e := err
	if mut e is StructuredError {
		has_next := e.has_cause
		next := e.cause_err
		if e.owns_msg && e.err_msg.len > 0 {
			msg := e.err_msg
			unsafe { msg.free() }
		}
		for i in 0 .. e.err_fields.len {
			mut f := e.err_fields[i]
			f.destroy()
		}
		if e.err_fields.cap > 0 {
			fields := e.err_fields
			unsafe { fields.free() }
		}
		e.err_msg = ''
		e.owns_msg = false
		e.err_fields = []Field{}
		e.has_cause = false
		e.cause_err = none
		if has_next {
			destroy_error(next)
		}
	}
}

// destroy_error releases err (recursively freeing owned message, fields, and entire wrapped
// cause chain for StructuredError, then freeing the IError box) under -gc none.
// Safe no-op on none and static error_sentinel.
pub fn destroy_error(err IError) {
	mut cur := err
	for cur !is none {
		if cur == error_sentinel {
			return
		}
		c := cur
		if c is StructuredError {
			has_next := c.has_cause
			next := c.cause_err
			if c.owns_msg && c.err_msg.len > 0 {
				msg := c.err_msg
				unsafe { msg.free() }
			}
			for i in 0 .. c.err_fields.len {
				mut f := c.err_fields[i]
				f.destroy()
			}
			if c.err_fields.cap > 0 {
				fields := c.err_fields
				unsafe { fields.free() }
			}
			unsafe { cur.free() }
			if !has_next {
				return
			}
			cur = next
			continue
		}
		unsafe { cur.free() }
		return
	}
}

// destroy_owned_message_error releases an exclusively owned builtin MessageError
// and its separately owned heap message under -gc none. Call only when the
// producer is known to transfer both allocations; a MessageError type check
// cannot establish ownership. Safe no-op on none, error_sentinel, or other types.
// Use destroy_error instead for a MessageError with a borrowed or literal message.
pub fn destroy_owned_message_error(err IError) {
	if err is none || err == error_sentinel || err !is MessageError {
		return
	}
	msg := err.msg()
	unsafe {
		err.free()
		msg.free()
	}
}

// ErrorGroup aggregates up to max_errors owned errors in deterministic insertion order.
// Single owner; do not destroy shallow copies; call destroy() under -gc none. Not thread-safe.
pub struct ErrorGroup {
	max_errors  int
	initialized bool
mut:
	items []IError
}

// new_group creates an ErrorGroup with an explicit positive capacity limit.
// Rejects max_errors <= 0 or allocation-overflowing values with Code.invalid_input (no hidden default).
pub fn new_group(max_errors int) !ErrorGroup {
	if max_errors <= 0 {
		return new_literal(Code.invalid_input.int(), .invalid_input, 'max_errors must be positive')
	}
	// Guard V managed-array byte-size calculation (cap * sizeof(IError) + 31 <= max_int).
	max_items := (u64(max_int) - u64(31)) / u64(sizeof(IError))
	if u64(max_errors) > max_items {
		return new_literal(Code.invalid_input.int(), .invalid_input, 'max_errors exceeds allocation limit')
	}
	return ErrorGroup{
		max_errors:  max_errors
		initialized: true
		items:       []IError{cap: max_errors}
	}
}

// add appends err to the group in insertion order.
// On success, the group takes ownership of err (StructuredError or static-literal MessageError).
// Rejects uninitialized group or none with Code.invalid_input, and full group with Code.limit_exceeded
// (leaving group unchanged; caller retains ownership of rejected err).
pub fn (mut g ErrorGroup) add(err IError) ! {
	if !g.initialized || err is none {
		return new_literal(Code.invalid_input.int(), .invalid_input, 'invalid error group or none error')
	}
	if g.items.len >= g.max_errors {
		return new_literal(Code.limit_exceeded.int(), .limit_exceeded, 'error group capacity exceeded')
	}
	g.items << err
}

// len returns the number of collected errors.
pub fn (g ErrorGroup) len() int {
	return g.items.len
}

// cap returns the configured maximum error capacity.
pub fn (g ErrorGroup) cap() int {
	return g.max_errors
}

// is_empty reports whether no errors have been added.
pub fn (g ErrorGroup) is_empty() bool {
	return g.items.len == 0
}

// code_at returns the error code at index, or none if out of bounds.
pub fn (g ErrorGroup) code_at(index int) ?int {
	if index < 0 || index >= g.items.len {
		return none
	}
	return code_of(g.items[index])
}

// msg_at returns a borrowed view of the error message at index, or none if out of bounds.
pub fn (g ErrorGroup) msg_at(index int) ?string {
	if index < 0 || index >= g.items.len {
		return none
	}
	return g.items[index].msg()
}

// destroy releases every owned error in the group and frees backing storage idempotently.
pub fn (mut g ErrorGroup) destroy() {
	for i in 0 .. g.items.len {
		destroy_error(g.items[i])
	}
	if g.items.cap > 0 {
		unsafe { g.items.free() }
	}
	g = ErrorGroup{}
}
