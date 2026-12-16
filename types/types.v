// Module base.types is the zero-dependency canonical owner of verified domain value types
// for the V6 ecosystem. Does not duplicate V's native ?T, !T, or IError.
module types

import base.errors
import math

// Local stable error codes for module base.types (1000..1099).
pub const err_invalid_input = 1001
pub const err_empty_input = 1002
pub const err_non_positive = 1003
pub const err_out_of_bounds = 1004
pub const err_invalid_range = 1005
pub const err_nan_or_inf = 1006
pub const err_validation_failed = 1007
pub const err_overflow = 1008

fn utf8_rune_count(s string) (int, bool) {
	mut runes := 0
	mut i := 0
	for i < s.len {
		b0 := s[i]
		if b0 <= 0x7f {
			i++
			runes++
		} else if b0 >= 0xc2 && b0 <= 0xdf {
			if s.len - i < 2 {
				return 0, false
			}
			b1 := s[i + 1]
			if (b1 & 0xc0) != 0x80 {
				return 0, false
			}
			i += 2
			runes++
		} else if b0 >= 0xe0 && b0 <= 0xef {
			if s.len - i < 3 {
				return 0, false
			}
			b1 := s[i + 1]
			b2 := s[i + 2]
			if (b2 & 0xc0) != 0x80 {
				return 0, false
			}
			if b0 == 0xe0 {
				if b1 < 0xa0 || b1 > 0xbf {
					return 0, false
				}
			} else if b0 == 0xed {
				if b1 < 0x80 || b1 > 0x9f {
					return 0, false
				}
			} else {
				if (b1 & 0xc0) != 0x80 {
					return 0, false
				}
			}
			i += 3
			runes++
		} else if b0 >= 0xf0 && b0 <= 0xf4 {
			if s.len - i < 4 {
				return 0, false
			}
			b1 := s[i + 1]
			b2 := s[i + 2]
			b3 := s[i + 3]
			if (b2 & 0xc0) != 0x80 || (b3 & 0xc0) != 0x80 {
				return 0, false
			}
			if b0 == 0xf0 {
				if b1 < 0x90 || b1 > 0xbf {
					return 0, false
				}
			} else if b0 == 0xf4 {
				if b1 < 0x80 || b1 > 0x8f {
					return 0, false
				}
			} else {
				if (b1 & 0xc0) != 0x80 {
					return 0, false
				}
			}
			i += 4
			runes++
		} else {
			return 0, false
		}
	}
	return runes, true
}

// TypedId is a domain-tagged non-empty UTF-8 identifier.
// The phantom type parameter T enforces compile-time separation between domains.
// Zero value TypedId[T]{} is invalid (is_valid() == false).
// Single owner of its internal string; do not destroy shallow copies; call destroy() under -gc none.
pub struct TypedId[T] {
	raw string
}

// id constructs a TypedId[T] after verifying raw is non-empty, valid UTF-8,
// and free of NUL and ASCII control bytes (< 0x20 or 0x7f).
// Clones raw; O(n) time and allocation.
pub fn id[T](raw string) !TypedId[T] {
	if raw == '' {
		return errors.new_literal(err_empty_input, .invalid_input, 'id cannot be empty')
	}
	for i := 0; i < raw.len; i++ {
		b := raw[i]
		if b < 0x20 || b == 0x7f {
			return errors.new_literal(err_invalid_input, .invalid_input, 'id contains control or NUL byte')
		}
	}
	_, ok := utf8_rune_count(raw)
	if !ok {
		return errors.new_literal(err_invalid_input, .invalid_input, 'id contains invalid utf-8')
	}
	return TypedId[T]{
		raw: raw.clone()
	}
}

// value returns a borrowed view of the identifier string.
// Time O(1); no allocation. Valid only while the owning TypedId lives.
pub fn (t TypedId[T]) value() string {
	return t.raw
}

// is_valid reports whether t holds a non-empty constructed identifier.
pub fn (t TypedId[T]) is_valid() bool {
	return t.raw.len > 0
}

// clone returns an independent owned copy of t (empty on zero value).
// Caller must call destroy() on the returned copy under -gc none.
pub fn (t TypedId[T]) clone() TypedId[T] {
	return TypedId[T]{
		raw: t.raw.clone()
	}
}

// destroy releases the owned string buffer idempotently on the single owner under -gc none.
pub fn (mut t TypedId[T]) destroy() {
	if t.raw.len > 0 {
		unsafe { t.raw.free() }
	}
	t = TypedId[T]{}
}

// PositiveInt holds a strictly positive 64-bit integer (val > 0).
// Zero value PositiveInt{} has val == 0 and is_valid() == false.
// Value type; 0 heap allocations.
pub struct PositiveInt {
	val i64
}

// positive constructs a PositiveInt; rejects value <= 0 with err_non_positive.
// Time O(1); 0 allocations.
pub fn positive(value i64) !PositiveInt {
	if value <= 0 {
		return errors.new_literal(err_non_positive, .invalid_input, 'value must be positive')
	}
	return PositiveInt{
		val: value
	}
}

// value returns the underlying positive integer (0 on uninitialized zero value).
pub fn (p PositiveInt) value() i64 {
	return p.val
}

// checked_value returns the underlying positive integer, failing closed with
// err_validation_failed on an uninitialized zero value PositiveInt{}.
pub fn (p PositiveInt) checked_value() !i64 {
	if p.val <= 0 {
		return errors.new_literal(err_validation_failed, .invalid_input, 'uninitialized positive int')
	}
	return p.val
}

// is_valid reports whether p satisfies val > 0.
pub fn (p PositiveInt) is_valid() bool {
	return p.val > 0
}

// checked_add returns p + other, failing with err_overflow on i64 overflow
// or err_non_positive if either operand is uninitialized (val <= 0).
// Time O(1); 0 allocations.
pub fn (p PositiveInt) checked_add(other PositiveInt) !PositiveInt {
	if p.val <= 0 || other.val <= 0 {
		return errors.new_literal(err_non_positive, .invalid_input, 'positive int operand must be > 0')
	}
	if p.val > max_i64 - other.val {
		return errors.new_literal(err_overflow, .invalid_input, 'positive int addition overflow')
	}
	return PositiveInt{
		val: p.val + other.val
	}
}

// NonEmptyString holds a valid UTF-8 string with at least one byte (len_bytes >= 1).
// Length semantics are explicit: len_bytes() counts UTF-8 bytes and len_runes() counts
// Unicode scalar values (not UAX #29 extended grapheme clusters).
// Zero value NonEmptyString{} is invalid (is_valid() == false).
// Single owner; do not destroy shallow copies; call destroy() under -gc none.
pub struct NonEmptyString {
	raw        string
	rune_count int
}

// non_empty_string validates non-empty valid UTF-8 and clones text.
// Rejects empty text with err_empty_input and invalid UTF-8 with err_invalid_input.
// Time O(n); allocates cloned string.
pub fn non_empty_string(text string) !NonEmptyString {
	if text == '' {
		return errors.new_literal(err_empty_input, .invalid_input, 'string cannot be empty')
	}
	runes, ok := utf8_rune_count(text)
	if !ok {
		return errors.new_literal(err_invalid_input, .invalid_input, 'string contains invalid utf-8')
	}
	return NonEmptyString{
		raw:        text.clone()
		rune_count: runes
	}
}

// non_empty_trimmed_string validates valid UTF-8 containing at least one
// non-ASCII-whitespace byte and clones text verbatim.
// Rejects empty/whitespace-only text with err_empty_input and invalid UTF-8 with err_invalid_input.
pub fn non_empty_trimmed_string(text string) !NonEmptyString {
	runes, ok := utf8_rune_count(text)
	if !ok {
		return errors.new_literal(err_invalid_input, .invalid_input, 'string contains invalid utf-8')
	}
	if text == '' {
		return errors.new_literal(err_empty_input, .invalid_input, 'string cannot be empty')
	}
	mut has_non_ws := false
	for i := 0; i < text.len; i++ {
		b := text[i]
		if b != 0x20 && b != 0x09 && b != 0x0a && b != 0x0d && b != 0x0b && b != 0x0c {
			has_non_ws = true
			break
		}
	}
	if !has_non_ws {
		return errors.new_literal(err_empty_input, .invalid_input, 'string cannot be whitespace-only')
	}
	return NonEmptyString{
		raw:        text.clone()
		rune_count: runes
	}
}

// value returns a borrowed view of the underlying string.
// Time O(1); 0 allocations. Invalidated on destroy().
pub fn (s NonEmptyString) value() string {
	return s.raw
}

// len_bytes returns the UTF-8 byte length (>= 1 for valid instances).
pub fn (s NonEmptyString) len_bytes() int {
	return s.raw.len
}

// len_runes returns the Unicode scalar value count (>= 1 for valid instances).
pub fn (s NonEmptyString) len_runes() int {
	return s.rune_count
}

// is_valid reports whether s holds a constructed non-empty string.
pub fn (s NonEmptyString) is_valid() bool {
	return s.raw.len > 0 && s.rune_count > 0
}

// clone returns an independent owned copy of s.
pub fn (s NonEmptyString) clone() NonEmptyString {
	return NonEmptyString{
		raw:        s.raw.clone()
		rune_count: s.rune_count
	}
}

// destroy releases the owned string buffer idempotently on the single owner under -gc none.
pub fn (mut s NonEmptyString) destroy() {
	if s.raw.len > 0 {
		unsafe { s.raw.free() }
	}
	s = NonEmptyString{}
}

// NonEmptyArray[T] guarantees len >= 1 for every constructed instance.
// No method can empty a valid NonEmptyArray[T].
// Zero value NonEmptyArray[T]{} has len() == 0 and is_valid() == false.
// Owns only its backing slice (shallow copy of T elements); destroy() releases backing
// storage without freeing elements (safe even when T == string with caller-owned strings).
// Not thread-safe on mutation.
pub struct NonEmptyArray[T] {
mut:
	items []T
}

// non_empty copies items into a newly allocated backing slice.
// Rejects empty items with err_empty_input. Time O(n); 1 backing allocation.
pub fn non_empty[T](items []T) !NonEmptyArray[T] {
	if items.len == 0 {
		return errors.new_literal(err_empty_input, .invalid_input, 'array cannot be empty')
	}
	mut out := []T{cap: items.len}
	for item in items {
		out << item
	}
	return NonEmptyArray[T]{
		items: out
	}
}

fn max_non_empty_cap[T]() int {
	elem := u64(sizeof(T))
	if elem == 0 {
		return max_int
	}
	// Guard V managed-array byte-size calculation (cap * sizeof(T) + 31 <= max_int).
	return int((u64(max_int) - u64(31)) / elem)
}

// non_empty_from_first constructs a NonEmptyArray[T] from a mandatory first element and rest.
// Fails with err_overflow if 1 + rest.len overflows allocation capacity.
pub fn non_empty_from_first[T](first T, rest []T) !NonEmptyArray[T] {
	max_cap := max_non_empty_cap[T]()
	if rest.len >= max_cap {
		return errors.new_literal(err_overflow, .invalid_input, 'array capacity overflow')
	}
	mut out := []T{cap: 1 + rest.len}
	out << first
	for item in rest {
		out << item
	}
	return NonEmptyArray[T]{
		items: out
	}
}

// len returns the number of elements (>= 1 for constructed instances; 0 for zero value).
pub fn (a NonEmptyArray[T]) len() int {
	return a.items.len
}

// is_valid reports whether a holds at least one element.
pub fn (a NonEmptyArray[T]) is_valid() bool {
	return a.items.len > 0
}

// first returns the first element, or none on an uninitialized zero value.
pub fn (a NonEmptyArray[T]) first() ?T {
	if a.items.len == 0 {
		return none
	}
	return a.items[0]
}

// last returns the last element, or none on an uninitialized zero value.
pub fn (a NonEmptyArray[T]) last() ?T {
	if a.items.len == 0 {
		return none
	}
	return a.items[a.items.len - 1]
}

// at returns the element at index, or none if out of bounds.
pub fn (a NonEmptyArray[T]) at(index int) ?T {
	if index < 0 || index >= a.items.len {
		return none
	}
	return a.items[index]
}

// copy_into copies elements into dst (which must have len >= a.len()) without exposing internal storage.
// Fails with err_empty_input if a is zero-value or err_out_of_bounds if dst.len < a.len().
pub fn (a NonEmptyArray[T]) copy_into(mut dst []T) !int {
	if a.items.len == 0 {
		return errors.new_literal(err_empty_input, .invalid_input, 'array is uninitialized')
	}
	if dst.len < a.items.len {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'destination slice too small')
	}
	for i := 0; i < a.items.len; i++ {
		dst[i] = a.items[i]
	}
	return a.items.len
}

// set replaces the element at index.
// Fails with err_out_of_bounds (state unchanged) if index is out of range or zero value.
pub fn (mut a NonEmptyArray[T]) set(index int, value T) ! {
	if index < 0 || index >= a.items.len {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'index out of bounds')
	}
	a.items[index] = value
}

// push appends value, growing backing storage explicitly without leaking superseded buffers under -gc none.
// Fails with err_empty_input if called on an uninitialized zero value, or err_overflow on capacity overflow.
pub fn (mut a NonEmptyArray[T]) push(value T) ! {
	if a.items.len == 0 {
		return errors.new_literal(err_empty_input, .invalid_input, 'cannot push to uninitialized array')
	}
	if a.items.len == a.items.cap {
		max_cap := max_non_empty_cap[T]()
		if a.items.cap >= max_cap {
			return errors.new_literal(err_overflow, .invalid_input, 'array capacity overflow')
		}
		new_cap := if a.items.cap > max_cap / 2 { max_cap } else { a.items.cap * 2 }
		mut grown := []T{cap: new_cap}
		for item in a.items {
			grown << item
		}
		a.items.clear()
		unsafe { a.items.free() }
		a.items = grown
	}
	a.items << value
}

// destroy releases ONLY the backing slice storage (preserving element ownership even for T == string)
// idempotently on the single owner under -gc none.
pub fn (mut a NonEmptyArray[T]) destroy() {
	if a.items.cap > 0 {
		a.items.clear()
		unsafe { a.items.free() }
	}
	a = NonEmptyArray[T]{}
}

// Range[T] represents a half-open interval [lo, hi) over numeric ordered types with invariant lo <= hi.
// Rejects NaN and +/-Inf for f32/f64; normalizes -0.0 via standard IEEE-754 numeric ordering.
// Zero value Range[T]{} is the valid empty half-open range [0, 0). Value type; 0 heap allocations.
pub struct Range[T] {
	lo T
	hi T
}

// range constructs a half-open Range[T] [lo, hi).
// Rejects NaN/Inf with err_nan_or_inf and lo > hi with err_invalid_range.
pub fn range[T](lo T, hi T) !Range[T] {
	$if T is f32 {
		if math.is_nan(f64(lo)) || math.is_nan(f64(hi)) || math.is_inf(f64(lo), 0)
			|| math.is_inf(f64(hi), 0) {
			return errors.new_literal(err_nan_or_inf, .invalid_input, 'range bounds must be finite')
		}
	} $else $if T is f64 {
		if math.is_nan(lo) || math.is_nan(hi) || math.is_inf(lo, 0) || math.is_inf(hi, 0) {
			return errors.new_literal(err_nan_or_inf, .invalid_input, 'range bounds must be finite')
		}
	}
	if lo > hi {
		return errors.new_literal(err_invalid_range, .invalid_input, 'range lower bound exceeds upper bound')
	}
	return Range[T]{
		lo: lo
		hi: hi
	}
}

// start returns the inclusive lower bound lo.
pub fn (r Range[T]) start() T {
	return r.lo
}

// end returns the exclusive upper bound hi.
pub fn (r Range[T]) end() T {
	return r.hi
}

// is_empty reports whether lo == hi.
pub fn (r Range[T]) is_empty() bool {
	return r.lo == r.hi
}

// is_valid reports whether r satisfies lo <= hi with finite non-NaN bounds.
pub fn (r Range[T]) is_valid() bool {
	$if T is f32 {
		if math.is_nan(f64(r.lo)) || math.is_nan(f64(r.hi)) || math.is_inf(f64(r.lo), 0)
			|| math.is_inf(f64(r.hi), 0) {
			return false
		}
	} $else $if T is f64 {
		if math.is_nan(r.lo) || math.is_nan(r.hi) || math.is_inf(r.lo, 0) || math.is_inf(r.hi, 0) {
			return false
		}
	}
	return r.lo <= r.hi
}

// contains reports whether lo <= value && value < hi (false on NaN).
pub fn (r Range[T]) contains(value T) bool {
	$if T is f32 {
		if math.is_nan(f64(value)) {
			return false
		}
	} $else $if T is f64 {
		if math.is_nan(value) {
			return false
		}
	}
	return r.lo <= value && value < r.hi
}

// overlaps reports whether two half-open ranges share at least one point.
pub fn (r Range[T]) overlaps(other Range[T]) bool {
	if r.is_empty() || other.is_empty() {
		return false
	}
	return r.lo < other.hi && other.lo < r.hi
}

// intersect returns the non-empty intersection of two half-open ranges, or none if disjoint or empty.
pub fn (r Range[T]) intersect(other Range[T]) ?Range[T] {
	lo := if r.lo >= other.lo { r.lo } else { other.lo }
	hi := if r.hi <= other.hi { r.hi } else { other.hi }
	if lo >= hi {
		return none
	}
	return Range[T]{
		lo: lo
		hi: hi
	}
}

// span_i64 computes the checked discrete width hi - lo as i64 for Range[i64].
// Fails with err_overflow if hi - lo exceeds max_i64 or err_invalid_range if lo > hi.
pub fn span_i64(r Range[i64]) !i64 {
	if r.lo > r.hi {
		return errors.new_literal(err_invalid_range, .invalid_input, 'range lower bound exceeds upper bound')
	}
	width := u64(r.hi) - u64(r.lo)
	if width > u64(max_i64) {
		return errors.new_literal(err_overflow, .invalid_input, 'range span overflows i64')
	}
	return i64(width)
}

// Bounded[T] holds a numeric value constrained to the closed interval [min, max].
// Rejects NaN and +/-Inf for f32/f64. Zero value Bounded[T]{} has is_valid() == false (fail closed).
// Value type; 0 heap allocations.
pub struct Bounded[T] {
	val   T
	lo    T
	hi    T
	valid bool
}

// bounded constructs a Bounded[T] verifying finite min <= value <= max.
// Rejects NaN/Inf with err_nan_or_inf, min > max with err_invalid_range,
// and out-of-range value with err_out_of_bounds.
pub fn bounded[T](value T, min T, max T) !Bounded[T] {
	$if T is f32 {
		if math.is_nan(f64(value)) || math.is_nan(f64(min)) || math.is_nan(f64(max))
			|| math.is_inf(f64(value), 0) || math.is_inf(f64(min), 0)
			|| math.is_inf(f64(max), 0) {
			return errors.new_literal(err_nan_or_inf, .invalid_input, 'bounded values must be finite')
		}
	} $else $if T is f64 {
		if math.is_nan(value) || math.is_nan(min) || math.is_nan(max) || math.is_inf(value, 0)
			|| math.is_inf(min, 0) || math.is_inf(max, 0) {
			return errors.new_literal(err_nan_or_inf, .invalid_input, 'bounded values must be finite')
		}
	}
	if min > max {
		return errors.new_literal(err_invalid_range, .invalid_input, 'bounded min exceeds max')
	}
	if value < min || value > max {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'value out of bounds')
	}
	return Bounded[T]{
		val:   value
		lo:    min
		hi:    max
		valid: true
	}
}

// value returns the constrained value, failing closed with err_validation_failed on zero value.
pub fn (b Bounded[T]) value() !T {
	if !b.valid {
		return errors.new_literal(err_validation_failed, .invalid_input, 'uninitialized bounded value')
	}
	return b.val
}

// min returns the inclusive lower bound (valid only when is_valid()).
pub fn (b Bounded[T]) min() T {
	return b.lo
}

// max returns the inclusive upper bound (valid only when is_valid()).
pub fn (b Bounded[T]) max() T {
	return b.hi
}

// is_valid reports whether b was constructed via bounded() with finite min <= val <= max.
pub fn (b Bounded[T]) is_valid() bool {
	return b.valid
}

// with_value returns a new Bounded[T] with the same [min, max] bounds and next value.
// Fails with err_validation_failed on zero value, err_nan_or_inf, or err_out_of_bounds.
pub fn (b Bounded[T]) with_value(next T) !Bounded[T] {
	if !b.valid {
		return errors.new_literal(err_validation_failed, .invalid_input, 'uninitialized bounded value')
	}
	return bounded[T](next, b.lo, b.hi)
}

// Validated[T] wraps a value proven to satisfy a caller-supplied validation rule at construction.
// Note: Validated[T] does not carry rule identity at the type level; for nominal domain tagging
// use TypedId[Tag] or a distinct domain struct.
// Zero value Validated[T]{} has is_valid() == false and value() fails closed.
pub struct Validated[T] {
	val   T
	valid bool
}

// validated constructs Validated[T] if rule != nil and rule(value) returns true, else err_validation_failed.
pub fn validated[T](value T, rule fn (T) bool) !Validated[T] {
	if rule == unsafe { nil } {
		return errors.new_literal(err_validation_failed, .invalid_input, 'validation rule cannot be nil')
	}
	if !rule(value) {
		return errors.new_literal(err_validation_failed, .invalid_input, 'validation rule failed')
	}
	return Validated[T]{
		val:   value
		valid: true
	}
}

// validated_with constructs Validated[T] if rule != nil and rule(value) succeeds, propagating rule's error.
pub fn validated_with[T](value T, rule fn (T) !) !Validated[T] {
	if rule == unsafe { nil } {
		return errors.new_literal(err_validation_failed, .invalid_input, 'validation rule cannot be nil')
	}
	rule(value)!
	return Validated[T]{
		val:   value
		valid: true
	}
}

// is_valid reports whether v was created through a passing validation constructor.
pub fn (v Validated[T]) is_valid() bool {
	return v.valid
}

// value returns the validated payload, failing closed with err_validation_failed on zero value.
pub fn (v Validated[T]) value() !T {
	if !v.valid {
		return errors.new_literal(err_validation_failed, .invalid_input, 'uninitialized validated value')
	}
	return v.val
}
