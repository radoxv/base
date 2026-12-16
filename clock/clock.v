// Module clock separates civil wall time (Timestamp, SystemClock), monotonic time
// (Instant, MonotonicClock), and deterministic virtual time (ManualClock), with strict
// zero-leak RFC3339 parsing/formatting preserving explicit UTC offsets and fractional precision.
module clock

import sync
import sync.stdatomic
import time
import base.context
import base.errors

// Local stable error codes for module clock (6000..6099).
// Context cancellation and deadline expiration propagate context.err_canceled (5001)
// and context.err_deadline_exceeded (5002) directly without re-coding.
pub const err_invalid_timestamp = 6001
pub const err_invalid_offset = 6002
pub const err_negative_advance = 6003
pub const err_overflow = 6004
pub const err_invalid_duration = 6007
pub const err_invalid_source = 6008
pub const err_clock_domain_mismatch = 6009

// TimeSource explicitly identifies the origin of a civil Timestamp.
// Zero value is .unset (fail-closed).
pub enum TimeSource {
	unset
	system_utc
	system_local
	manual
}

// OffsetKind preserves RFC3339 offset representation distinctly:
// - utc_z: 'Z'
// - fixed_offset: '+HH:MM' or '-HH:MM' (including '+00:00')
// - unknown_local: '-00:00' (RFC3339 UTC instant with unknown local offset)
pub enum OffsetKind {
	utc_z
	fixed_offset
	unknown_local
}

// Instant represents an opaque monotonic tick reading bound to a monotonic clock domain_id
// (0 = OS system monotonic, >0 = specific ManualClock instance).
// Private fields enforce domain separation; cannot be confused with civil Timestamp. Value type.
pub struct Instant {
	ticks_ns u64
	dom_id   u64
	valid    bool
}

// nanos returns the monotonic reading in nanoseconds.
pub fn (i Instant) nanos() u64 {
	return i.ticks_ns
}

// domain_id returns the clock domain identifier (0 = system monotonic, >0 = ManualClock instance).
pub fn (i Instant) domain_id() u64 {
	return i.dom_id
}

// is_valid reports whether i was produced by a clock reading.
pub fn (i Instant) is_valid() bool {
	return i.valid
}

// Timestamp represents a civil point in time with explicit source, inline UTC offset,
// and preserved RFC3339 fractional digit width (0..9).
// Private fields prevent invalid construction; zero value Timestamp{} has source == .unset (fail closed).
// Zero heap pointers (avoids vlib time.Time's leaking &Location under -gc none).
pub struct Timestamp {
	sec   i64
	nsec  int
	off_m int
	off_k OffsetKind
	fdig  u8
	src   TimeSource
}

// Civil calendar helpers (Howard Hinnant's exact Gregorian civil algorithm, 0 heap alloc).
fn is_leap_year(y int) bool {
	return (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
}

fn days_in_month(y int, m int) int {
	return match m {
		1, 3, 5, 7, 8, 10, 12 { 31 }
		4, 6, 9, 11 { 30 }
		2 {
			if is_leap_year(y) { 29 } else { 28 }
		}
		else { 0 }
	}
}

fn days_from_civil(y i64, m i64, d i64) i64 {
	yr := if m <= 2 { y - 1 } else { y }
	era := if yr >= 0 { yr / 400 } else { (yr - 399) / 400 }
	yoe := yr - era * 400
	mp := if m > 2 { m - 3 } else { m + 9 }
	doy := (153 * mp + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

fn civil_from_days(z i64) (i64, int, int) {
	zz := z + 719468
	era := if zz >= 0 { zz / 146097 } else { (zz - 146096) / 146097 }
	doe := zz - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	mut y := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d := doy - (153 * mp + 2) / 5 + 1
	m := if mp < 10 { mp + 3 } else { mp - 9 }
	if m <= 2 {
		y += 1
	}
	return y, int(m), int(d)
}

fn parse_2_digits(s string, pos int) !int {
	if pos < 0 || s.len - pos < 2 {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'unexpected end of timestamp')
	}
	b0 := s[pos]
	b1 := s[pos + 1]
	if b0 < `0` || b0 > `9` || b1 < `0` || b1 > `9` {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'non-digit in timestamp')
	}
	return int(b0 - `0`) * 10 + int(b1 - `0`)
}

fn parse_4_digits(s string, pos int) !int {
	if pos < 0 || s.len - pos < 4 {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'unexpected end of timestamp')
	}
	mut val := 0
	for i := 0; i < 4; i++ {
		b := s[pos + i]
		if b < `0` || b > `9` {
			return errors.new_literal(err_invalid_timestamp, .invalid_input, 'non-digit in year')
		}
		val = val * 10 + int(b - `0`)
	}
	return val
}

fn write_2_digits(mut buf &u8, pos int, val int) {
	unsafe {
		buf[pos] = u8(`0` + (val / 10) % 10)
		buf[pos + 1] = u8(`0` + val % 10)
	}
}

fn write_4_digits(mut buf &u8, pos int, val int) {
	unsafe {
		buf[pos] = u8(`0` + (val / 1000) % 10)
		buf[pos + 1] = u8(`0` + (val / 100) % 10)
		buf[pos + 2] = u8(`0` + (val / 10) % 10)
		buf[pos + 3] = u8(`0` + val % 10)
	}
}

fn format_rfc3339_with(sec i64, nsec int, off_m int, off_k OffsetKind, fdig u8) !string {
	off_s := i64(off_m) * 60
	if (off_s > 0 && sec > max_i64 - off_s) || (off_s < 0 && sec < min_i64 - off_s) {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'timestamp out of range')
	}
	local_sec := sec + off_s
	mut days := local_sec / 86400
	mut rem := local_sec % 86400
	if rem < 0 {
		rem += 86400
		days -= 1
	}
	year, month, day := civil_from_days(days)
	if year < 0 || year > 9999 {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'civil year out of 0000..9999')
	}
	hour := int(rem / 3600)
	minute := int((rem % 3600) / 60)
	second := int(rem % 60)

	frac_len := if fdig > 0 { 1 + int(fdig) } else { 0 }
	tz_len := if off_k == .utc_z { 1 } else { 6 }
	total_len := 19 + frac_len + tz_len

	mut buf := unsafe { malloc_noscan(total_len + 1) }
	if buf == unsafe { nil } {
		return errors.new_literal(err_overflow, .internal, 'allocation failed')
	}

	write_4_digits(mut buf, 0, int(year))
	unsafe { buf[4] = `-` }
	write_2_digits(mut buf, 5, month)
	unsafe { buf[7] = `-` }
	write_2_digits(mut buf, 8, day)
	unsafe { buf[10] = `T` }
	write_2_digits(mut buf, 11, hour)
	unsafe { buf[13] = `:` }
	write_2_digits(mut buf, 14, minute)
	unsafe { buf[16] = `:` }
	write_2_digits(mut buf, 17, second)

	mut idx := 19
	if fdig > 0 {
		unsafe { buf[idx] = `.` }
		idx++
		mut div := 1
		for _ in int(fdig) .. 9 {
			div *= 10
		}
		mut scaled := nsec / div
		for j := int(fdig) - 1; j >= 0; j-- {
			unsafe { buf[idx + j] = u8(`0` + scaled % 10) }
			scaled /= 10
		}
		idx += int(fdig)
	}

	if off_k == .utc_z {
		unsafe { buf[idx] = `Z` }
	} else if off_k == .unknown_local {
		unsafe {
			buf[idx] = `-`
			buf[idx + 1] = `0`
			buf[idx + 2] = `0`
			buf[idx + 3] = `:`
			buf[idx + 4] = `0`
			buf[idx + 5] = `0`
		}
	} else {
		sign_ch := if off_m < 0 { `-` } else { `+` }
		abs_m := if off_m < 0 { -off_m } else { off_m }
		unsafe { buf[idx] = sign_ch }
		write_2_digits(mut buf, idx + 1, abs_m / 60)
		unsafe { buf[idx + 3] = `:` }
		write_2_digits(mut buf, idx + 4, abs_m % 60)
	}

	unsafe { buf[total_len] = 0 }
	return unsafe { tos(buf, total_len) }
}

// new_timestamp constructs a validated Timestamp with explicit source, offset (-1439..+1439),
// OffsetKind, and fractional digit precision (0..9).
// Rejects .unset source (err_invalid_source), nanosecond outside 0..999_999_999 or frac_digits > 9
// (err_invalid_timestamp), or invalid offset/kind combination (err_invalid_offset).
pub fn new_timestamp(unix_sec i64, nanosecond int, offset_minutes int, offset_kind OffsetKind, frac_digits u8, source TimeSource) !Timestamp {
	if source == .unset {
		return errors.new_literal(err_invalid_source, .invalid_input, 'unset time source')
	}
	if nanosecond < 0 || nanosecond > 999_999_999 || frac_digits > 9 {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid nanosecond or frac_digits')
	}
	if offset_minutes < -1439 || offset_minutes > 1439 {
		return errors.new_literal(err_invalid_offset, .invalid_input, 'offset minutes out of range')
	}
	if (offset_kind == .utc_z || offset_kind == .unknown_local) && offset_minutes != 0 {
		return errors.new_literal(err_invalid_offset, .invalid_input, 'non-zero offset for utc_z or unknown_local')
	}
	return Timestamp{
		sec:   unix_sec
		nsec:  nanosecond
		off_m: offset_minutes
		off_k: offset_kind
		fdig:  frac_digits
		src:   source
	}
}

// parse strictly parses an RFC3339 timestamp string:
// YYYY-MM-DD(T|t)HH:MM:SS[.f{1..9}](Z|z|+HH:MM|-HH:MM).
// Validates years 0000..9999, Gregorian leap years, month lengths, hour 0..23, minute 0..59,
// second 0..59 (leap second 60 rejected), and offset 00:00..23:59.
// Preserves exact offset_minutes, OffsetKind (including -00:00 as .unknown_local), and frac_digits.
pub fn parse(text string) !Timestamp {
	if text.len < 20 {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'rfc3339 timestamp too short')
	}
	if text[4] != `-` || text[7] != `-` || (text[10] != `T` && text[10] != `t`)
		|| text[13] != `:` || text[16] != `:` {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid rfc3339 separators')
	}
	year := parse_4_digits(text, 0)!
	month := parse_2_digits(text, 5)!
	day := parse_2_digits(text, 8)!
	if month < 1 || month > 12 {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid month')
	}
	if day < 1 || day > days_in_month(year, month) {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid day of month')
	}
	hour := parse_2_digits(text, 11)!
	minute := parse_2_digits(text, 14)!
	second := parse_2_digits(text, 17)!
	if hour < 0 || hour > 23 || minute < 0 || minute > 59 || second < 0 || second > 59 {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid time of day')
	}

	mut pos := 19
	mut nsec := 0
	mut fdig := u8(0)
	if pos < text.len && text[pos] == `.` {
		pos++
		mut count := 0
		mut frac_val := 0
		for pos < text.len && text[pos] >= `0` && text[pos] <= `9` {
			count++
			if count > 9 {
				return errors.new_literal(err_invalid_timestamp, .invalid_input, 'too many fractional digits')
			}
			frac_val = frac_val * 10 + int(text[pos] - `0`)
			pos++
		}
		if count == 0 {
			return errors.new_literal(err_invalid_timestamp, .invalid_input, 'empty fractional seconds')
		}
		for _ in count .. 9 {
			frac_val *= 10
		}
		nsec = frac_val
		fdig = u8(count)
	}

	if pos >= text.len {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'missing timezone offset')
	}

	mut off_m := 0
	mut off_k := OffsetKind.utc_z
	if text[pos] == `Z` || text[pos] == `z` {
		pos++
		if pos != text.len {
			return errors.new_literal(err_invalid_timestamp, .invalid_input, 'trailing characters after Z')
		}
	} else if text[pos] == `+` || text[pos] == `-` {
		is_neg := text[pos] == `-`
		pos++
		if pos + 5 != text.len || text[pos + 2] != `:` {
			return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid timezone offset syntax')
		}
		oh := parse_2_digits(text, pos)!
		om := parse_2_digits(text, pos + 3)!
		if oh < 0 || oh > 23 || om < 0 || om > 59 {
			return errors.new_literal(err_invalid_offset, .invalid_input, 'timezone offset out of range')
		}
		if is_neg && oh == 0 && om == 0 {
			off_m = 0
			off_k = .unknown_local
		} else {
			total := oh * 60 + om
			off_m = if is_neg { -total } else { total }
			off_k = .fixed_offset
		}
	} else {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid timezone suffix')
	}

	utc_sec := days_from_civil(i64(year), i64(month), i64(day)) * 86400 + i64(hour) * 3600 +
		i64(minute) * 60 + i64(second) - i64(off_m) * 60
	return new_timestamp(utc_sec, nsec, off_m, off_k, fdig, .manual)
}

// is_valid reports whether ts has a non-unset TimeSource and valid nanosecond/offset bounds.
pub fn (ts Timestamp) is_valid() bool {
	return ts.src != .unset && ts.nsec >= 0 && ts.nsec <= 999_999_999 && ts.off_m >= -1439
		&& ts.off_m <= 1439 && ts.fdig <= 9
}

// unix_seconds returns UTC epoch seconds.
pub fn (ts Timestamp) unix_seconds() i64 {
	return ts.sec
}

// nanoseconds returns the fractional nanosecond component (0..999_999_999).
pub fn (ts Timestamp) nanoseconds() int {
	return ts.nsec
}

// offset_minutes returns the preserved UTC offset in minutes (-1439..+1439).
pub fn (ts Timestamp) offset_minutes() int {
	return ts.off_m
}

// offset_kind returns the preserved RFC3339 offset representation kind.
pub fn (ts Timestamp) offset_kind() OffsetKind {
	return ts.off_k
}

// frac_digits returns the preserved fractional digit width (0..9).
pub fn (ts Timestamp) frac_digits() u8 {
	return ts.fdig
}

// source returns the TimeSource of ts.
pub fn (ts Timestamp) source() TimeSource {
	return ts.src
}

// format_rfc3339 renders ts in canonical uppercase RFC3339 preserving OffsetKind ('Z', '+/-HH:MM',
// or '-00:00'), offset_minutes, and frac_digits precision.
// Fails with err_invalid_timestamp on invalid/zero Timestamp or civil year outside 0000..9999.
// Caller owns the returned string and must free it under -gc none.
pub fn (ts Timestamp) format_rfc3339() !string {
	if !ts.is_valid() {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid timestamp')
	}
	if (ts.off_k == .utc_z || ts.off_k == .unknown_local) && ts.off_m != 0 {
		return errors.new_literal(err_invalid_offset, .invalid_input, 'non-zero offset for utc_z or unknown_local')
	}
	return format_rfc3339_with(ts.sec, ts.nsec, ts.off_m, ts.off_k, ts.fdig)
}

// format_rfc3339_utc renders ts normalized to UTC 'Z' preserving frac_digits precision.
// Fails with err_invalid_timestamp on invalid/zero Timestamp or year outside 0000..9999.
// Caller owns the returned string and must free it under -gc none.
pub fn (ts Timestamp) format_rfc3339_utc() !string {
	if !ts.is_valid() {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid timestamp')
	}
	return format_rfc3339_with(ts.sec, ts.nsec, 0, .utc_z, ts.fdig)
}

// to_utc returns an equivalent Timestamp normalized to UTC 'Z' (offset_minutes == 0).
// Fails with err_invalid_timestamp on invalid/zero Timestamp.
pub fn (ts Timestamp) to_utc() !Timestamp {
	if !ts.is_valid() {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid timestamp')
	}
	return Timestamp{
		sec:   ts.sec
		nsec:  ts.nsec
		off_m: 0
		off_k: .utc_z
		fdig:  ts.fdig
		src:   ts.src
	}
}

// to_v_time converts a validated Timestamp into a vlib time.Time at the same UTC epoch instant.
// Fails closed with err_invalid_timestamp on invalid/zero Timestamp or UTC civil year outside 0000..9999.
pub fn (ts Timestamp) to_v_time() !time.Time {
	if !ts.is_valid() {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid timestamp')
	}
	if ts.sec < -62167219200 || ts.sec > 253402300799 {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'civil year out of 0000..9999')
	}
	return time.unix_nanosecond(ts.sec, ts.nsec)
}

// from_v_time converts a vlib time.Time into a Timestamp with an explicit non-unset TimeSource.
pub fn from_v_time(t time.Time, source TimeSource) !Timestamp {
	if source == .unset {
		return errors.new_literal(err_invalid_source, .invalid_input, 'unset time source')
	}
	if t.nanosecond < 0 || t.nanosecond > 999_999_999 {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid nanosecond')
	}
	return Timestamp{
		sec:   t.unix()
		nsec:  t.nanosecond
		off_m: 0
		off_k: .utc_z
		fdig:  9
		src:   source
	}
}

// equals_instant reports whether two valid Timestamps represent the exact same UTC instant
// regardless of their display offset or frac_digits.
pub fn (ts Timestamp) equals_instant(other Timestamp) bool {
	return ts.is_valid() && other.is_valid() && ts.sec == other.sec && ts.nsec == other.nsec
}

// SystemClock reads OS civil wall time with an explicit TimeSource (.system_utc or .system_local).
pub struct SystemClock {
	src TimeSource
}

// new_system_clock creates a SystemClock for .system_utc or .system_local.
// Rejects .unset and .manual with err_invalid_source.
pub fn new_system_clock(source TimeSource) !SystemClock {
	if source != .system_utc && source != .system_local {
		return errors.new_literal(err_invalid_source, .invalid_input, 'system clock requires system_utc or system_local')
	}
	return SystemClock{
		src: source
	}
}

// source returns the configured TimeSource.
pub fn (c SystemClock) source() TimeSource {
	return c.src
}

// now reads current civil wall time from the OS with accurate UTC or local offset (via time.offset()).
// Fails with err_invalid_source on zero-value SystemClock{}.
pub fn (c SystemClock) now() !Timestamp {
	if c.src == .system_utc {
		return now_utc()
	}
	if c.src == .system_local {
		t := time.utc()
		off_m := time.offset() / 60
		if off_m < -1439 || off_m > 1439 {
			return errors.new_literal(err_invalid_offset, .invalid_input, 'local offset out of range')
		}
		return Timestamp{
			sec:   t.unix()
			nsec:  t.nanosecond
			off_m: off_m
			off_k: .fixed_offset
			fdig:  9
			src:   .system_local
		}
	}
	return errors.new_literal(err_invalid_source, .invalid_input, 'invalid system clock source')
}

// now_utc returns the current OS UTC Timestamp in one call.
pub fn now_utc() Timestamp {
	t := time.utc()
	return Timestamp{
		sec:   t.unix()
		nsec:  t.nanosecond
		off_m: 0
		off_k: .utc_z
		fdig:  9
		src:   .system_utc
	}
}

// MonotonicClock reads OS monotonic ticks (domain_id == 0, unaffected by NTP). Value type (0 alloc).
pub struct MonotonicClock {}

// new_monotonic_clock returns a MonotonicClock handle.
pub fn new_monotonic_clock() MonotonicClock {
	return MonotonicClock{}
}

// monotonic_source returns a zero-allocation context.MonotonicClockRef backed by OS monotonic time.
pub fn (c MonotonicClock) monotonic_source() context.MonotonicClockRef {
	return context.system_monotonic_source()
}

// now returns the current OS monotonic Instant (domain_id == 0).
pub fn (c MonotonicClock) now() Instant {
	return Instant{
		ticks_ns: time.sys_mono_now()
		dom_id:   0
		valid:    true
	}
}

// elapsed returns the monotonic duration since start, clamped to [0, max_i64].
// Rejects uninitialized or non-system-domain Instant with err_clock_domain_mismatch.
pub fn (c MonotonicClock) elapsed(start Instant) !time.Duration {
	if !start.is_valid() || start.dom_id != 0 {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'clock domain mismatch')
	}
	cur := time.sys_mono_now()
	if cur <= start.ticks_ns {
		return time.Duration(0)
	}
	diff := cur - start.ticks_ns
	if diff > u64(max_i64) {
		return time.Duration(max_i64)
	}
	return time.Duration(diff)
}

// monotonic_now returns the current OS monotonic Instant.
pub fn monotonic_now() Instant {
	return MonotonicClock{}.now()
}

// elapsed returns the OS monotonic duration elapsed since start (domain_id == 0).
pub fn elapsed(start Instant) !time.Duration {
	return MonotonicClock{}.elapsed(start)
}

struct ManualDomainCounter {
mut:
	next u64 = 1
}

const manual_domain_counter = ManualDomainCounter{}

fn next_manual_domain_id() !u64 {
	ptr := unsafe { &u64(&manual_domain_counter.next) }
	for {
		cur := stdatomic.load_u64(ptr)
		if cur == max_u64 {
			return errors.new_literal(err_overflow, .invalid_input, 'manual clock domain id overflow')
		}
		if stdatomic.compare_and_swap_u64(ptr, cur, cur + 1) {
			return cur
		}
	}
	return 0
}

struct ManualClockState {
mut:
	mtx     &sync.Mutex = unsafe { nil }
	wall    Timestamp
	mono_ns u64
	dom_id  u64
}

// ManualClock is a thread-safe deterministic virtual clock for simulation and tests.
// Monotonic time never moves backwards; set_wall simulates NTP jumps without affecting monotonic ticks.
// Each instance receives a unique domain_id (>0). Call destroy() under -gc none AFTER all contexts
// referencing its monotonic_source() have been destroyed.
pub struct ManualClock {
mut:
	state &ManualClockState = unsafe { nil }
}

fn manual_clock_now_cb(user_data voidptr) u64 {
	if user_data == unsafe { nil } {
		return 0
	}
	mut st := unsafe { &ManualClockState(user_data) }
	st.mtx.lock()
	ns := st.mono_ns
	st.mtx.unlock()
	return ns
}

// new_manual_clock creates a ManualClock at explicit valid initial_wall and initial_mono_ns.
// Rejects invalid initial_wall with err_invalid_timestamp.
pub fn new_manual_clock(initial_wall Timestamp, initial_mono_ns u64) !ManualClock {
	if !initial_wall.is_valid() {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid initial wall timestamp')
	}
	dom_id := next_manual_domain_id()!
	mut st := &ManualClockState{
		mtx:     sync.new_mutex()
		wall:    Timestamp{
			sec:   initial_wall.sec
			nsec:  initial_wall.nsec
			off_m: initial_wall.off_m
			off_k: initial_wall.off_k
			fdig:  initial_wall.fdig
			src:   .manual
		}
		mono_ns: initial_mono_ns
		dom_id:  dom_id
	}
	return ManualClock{
		state: st
	}
}

// domain_id returns this ManualClock's unique domain identifier (0 on uninitialized/destroyed).
pub fn (c &ManualClock) domain_id() u64 {
	if c.state == unsafe { nil } {
		return 0
	}
	return c.state.dom_id
}

// monotonic_source returns a borrowed zero-allocation context.MonotonicClockRef bound to c.
// Fails with err_invalid_source if c is uninitialized/destroyed.
// Lifetime contract: c MUST stay alive until every derived Context/Cancel is destroyed.
pub fn (c &ManualClock) monotonic_source() !context.MonotonicClockRef {
	if c.state == unsafe { nil } {
		return errors.new_literal(err_invalid_source, .invalid_input, 'uninitialized manual clock')
	}
	return context.new_monotonic_source(manual_clock_now_cb, voidptr(c.state), c.state.dom_id)!
}

// now returns the current virtual civil Timestamp (with source == .manual).
pub fn (c &ManualClock) now() !Timestamp {
	if c.state == unsafe { nil } {
		return errors.new_literal(err_invalid_source, .invalid_input, 'uninitialized manual clock')
	}
	c.state.mtx.lock()
	w := c.state.wall
	c.state.mtx.unlock()
	return w
}

// monotonic_now returns the current virtual monotonic Instant bound to c.domain_id().
pub fn (c &ManualClock) monotonic_now() !Instant {
	if c.state == unsafe { nil } {
		return errors.new_literal(err_invalid_source, .invalid_input, 'uninitialized manual clock')
	}
	c.state.mtx.lock()
	ns := c.state.mono_ns
	dom := c.state.dom_id
	c.state.mtx.unlock()
	return Instant{
		ticks_ns: ns
		dom_id:   dom
		valid:    true
	}
}

// monotonic_now_ns returns virtual monotonic nanoseconds (0 on uninitialized).
pub fn (c &ManualClock) monotonic_now_ns() u64 {
	if c.state == unsafe { nil } {
		return 0
	}
	c.state.mtx.lock()
	ns := c.state.mono_ns
	c.state.mtx.unlock()
	return ns
}

// elapsed returns the virtual monotonic duration since start, clamped to [0, max_i64].
// Rejects Instant from a different clock domain with err_clock_domain_mismatch.
pub fn (c &ManualClock) elapsed(start Instant) !time.Duration {
	if c.state == unsafe { nil } {
		return errors.new_literal(err_invalid_source, .invalid_input, 'uninitialized manual clock')
	}
	c.state.mtx.lock()
	cur := c.state.mono_ns
	dom := c.state.dom_id
	c.state.mtx.unlock()
	if !start.is_valid() || start.dom_id != dom {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'clock domain mismatch')
	}
	if cur <= start.ticks_ns {
		return time.Duration(0)
	}
	diff := cur - start.ticks_ns
	if diff > u64(max_i64) {
		return time.Duration(max_i64)
	}
	return time.Duration(diff)
}

// advance moves both monotonic and wall time forward by delta.
// Invariant: rejects delta < 0 (including min_i64) with err_negative_advance and any wall/mono
// overflow with err_overflow BEFORE mutating either clock (atomic).
pub fn (mut c ManualClock) advance(delta time.Duration) ! {
	if c.state == unsafe { nil } {
		return errors.new_literal(err_invalid_source, .invalid_input, 'uninitialized manual clock')
	}
	if i64(delta) < 0 {
		return errors.new_literal(err_negative_advance, .invalid_input, 'negative advance')
	}
	d_ns := u64(delta)
	add_sec := i64(delta) / 1_000_000_000
	add_nsec := int(i64(delta) % 1_000_000_000)

	c.state.mtx.lock()
	if d_ns > max_u64 - c.state.mono_ns {
		c.state.mtx.unlock()
		return errors.new_literal(err_overflow, .invalid_input, 'monotonic clock overflow')
	}
	mut new_nsec := c.state.wall.nsec + add_nsec
	mut carry := i64(0)
	if new_nsec >= 1_000_000_000 {
		new_nsec -= 1_000_000_000
		carry = 1
	}
	if add_sec > max_i64 - carry {
		c.state.mtx.unlock()
		return errors.new_literal(err_overflow, .invalid_input, 'wall clock overflow')
	}
	total_add_sec := add_sec + carry
	if c.state.wall.sec > max_i64 - total_add_sec {
		c.state.mtx.unlock()
		return errors.new_literal(err_overflow, .invalid_input, 'wall clock overflow')
	}
	c.state.mono_ns += d_ns
	c.state.wall = Timestamp{
		sec:   c.state.wall.sec + total_add_sec
		nsec:  new_nsec
		off_m: c.state.wall.off_m
		off_k: c.state.wall.off_k
		fdig:  c.state.wall.fdig
		src:   .manual
	}
	c.state.mtx.unlock()
}

// set_wall replaces the civil wall Timestamp (e.g. simulating NTP jumps) without changing
// monotonic ticks. Rejects invalid wall Timestamp with err_invalid_timestamp.
pub fn (mut c ManualClock) set_wall(wall Timestamp) ! {
	if c.state == unsafe { nil } {
		return errors.new_literal(err_invalid_source, .invalid_input, 'uninitialized manual clock')
	}
	if !wall.is_valid() {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid wall timestamp')
	}
	c.state.mtx.lock()
	c.state.wall = Timestamp{
		sec:   wall.sec
		nsec:  wall.nsec
		off_m: wall.off_m
		off_k: wall.off_k
		fdig:  wall.fdig
		src:   .manual
	}
	c.state.mtx.unlock()
}

// destroy releases the internal mutex and state idempotently under -gc none.
// Caller must destroy all Contexts/Cancels borrowing monotonic_source() before calling destroy().
pub fn (mut c ManualClock) destroy() {
	if c.state == unsafe { nil } {
		return
	}
	mut st := c.state
	c.state = unsafe { nil }
	if st.mtx != unsafe { nil } {
		st.mtx.destroy()
		unsafe { free(st.mtx) }
		st.mtx = unsafe { nil }
	}
	unsafe { free(st) }
}

// sleep waits cooperatively for dur using poll_step intervals, propagating context.err_canceled (5001),
// context.err_deadline_exceeded (5002), or context.err_uninitialized (5006) directly.
// Rejects dur < 0 or poll_step <= 0 with err_invalid_duration, and monotonic target overflow
// (now_ns + dur > max_u64) with err_overflow.
pub fn sleep(ctx &context.Context, dur time.Duration, poll_step time.Duration) ! {
	if i64(dur) < 0 || i64(poll_step) <= 0 {
		return errors.new_literal(err_invalid_duration, .invalid_input, 'invalid sleep duration or poll_step')
	}
	ctx.check()!
	if i64(dur) == 0 {
		return
	}
	src := ctx.clock_source()
	start := src.now_ns()
	dur_ns := u64(dur)
	if dur_ns > max_u64 - start {
		return errors.new_literal(err_overflow, .invalid_input, 'sleep target overflow')
	}
	target := start + dur_ns
	for {
		ctx.check()!
		cur := src.now_ns()
		if cur >= target {
			return
		}
		rem := target - cur
		step := if rem < u64(poll_step) { time.Duration(rem) } else { poll_step }
		time.sleep(step)
	}
}

// wait_until waits cooperatively until src reaches target or ctx terminates.
// Rejects invalid src/target, domain mismatch (err_clock_domain_mismatch), or poll_step <= 0.
// Propagates context termination errors directly (5001/5002/5006).
pub fn wait_until(ctx &context.Context, src context.MonotonicClockRef, target Instant, poll_step time.Duration) ! {
	if !src.is_valid() {
		return errors.new_literal(err_invalid_source, .invalid_input, 'invalid monotonic clock source')
	}
	if !target.is_valid() {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid target instant')
	}
	if src.domain_id() != target.domain_id() {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'clock domain mismatch')
	}
	if i64(poll_step) <= 0 {
		return errors.new_literal(err_invalid_duration, .invalid_input, 'invalid poll_step')
	}
	ctx.check()!
	for {
		ctx.check()!
		cur := src.now_ns()
		if cur >= target.ticks_ns {
			return
		}
		rem := target.ticks_ns - cur
		step := if rem < u64(poll_step) { time.Duration(rem) } else { poll_step }
		time.sleep(step)
	}
}
