module config

import base.errors

// DiffKind classifies a key-level difference between two validated Snapshots.
// Zero value is .unset (fail-closed).
pub enum DiffKind {
	unset
	added
	removed
	changed
}

// DiffOptions configures diff_snapshots fail-closed: both redaction_replacement
// (non-empty) and max_changes (> 0) must be provided explicitly.
pub struct DiffOptions {
pub:
	redaction_replacement string
	max_changes           int
}

// validate verifies DiffOptions are explicit and valid.
pub fn (o DiffOptions) validate() ! {
	if o.redaction_replacement == '' {
		return errors.new_literal(err_invalid_input, .invalid_input, 'redaction replacement must be non-empty')
	}
	if o.max_changes <= 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'max_changes must be positive')
	}
}

// DiffEntryView is a non-owning read-only view of one SnapshotDiff entry (no destroy() method).
// Borrows string memory from its owning SnapshotDiff until SnapshotDiff.destroy() is called.
// Sensitive keys (marked sensitive in either snapshot) always carry the caller-supplied
// redaction_replacement in present value fields and sensitive == true.
pub struct DiffEntryView {
pub:
	key       string
	kind      DiffKind
	old_type  ValueType
	new_type  ValueType
	old_value string
	new_value string
	sensitive bool
}

struct DiffEntry {
	key_off   int
	key_len   int
	old_off   int
	old_len   int
	new_off   int
	new_len   int
	kind      DiffKind
	old_type  ValueType
	new_type  ValueType
	old_bool  bool
	new_bool  bool
	sensitive bool
}

// SnapshotDiff is an immutable, owned, deterministically key-sorted summary of differences
// between two validated Snapshots. Raw sensitive values are never stored inside SnapshotDiff.
// Single owner; call destroy() idempotently under -gc none.
pub struct SnapshotDiff {
mut:
	entries       []DiffEntry
	count         int
	buf           []u8
	buf_used      int
	redaction_off int
	redaction_len int
	added_n       int
	removed_n     int
	changed_n     int
}

struct DiffBuilder {
	repl        string
	max_changes int
mut:
	entries       []DiffEntry
	count         int
	buf           []u8
	pos           int
	redaction_off int
	redaction_len int
	has_redaction bool
	added_n       int
	removed_n     int
	changed_n     int
}

fn (mut db DiffBuilder) destroy() {
	if db.entries.cap > 0 {
		unsafe { db.entries.free() }
	}
	if db.buf.cap > 0 {
		unsafe { db.buf.free() }
	}
	db.entries = []DiffEntry{}
	db.buf = []u8{}
	db.count = 0
	db.pos = 0
}

// V managed-array allocator adds up to 31 bytes of header/alignment overhead before narrowing to int.
const diff_array_header_overhead = u64(31)
const diff_max_buf_cap = int(u64(max_int) - diff_array_header_overhead)

fn max_diff_entries_cap() int {
	return int((u64(max_int) - diff_array_header_overhead) / u64(sizeof(DiffEntry)))
}

fn (mut db DiffBuilder) ensure_entry_slot() !int {
	max_entries := max_diff_entries_cap()
	eff_limit := if db.max_changes < max_entries { db.max_changes } else { max_entries }
	if db.count >= eff_limit {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'snapshot diff exceeds max_changes')
	}
	if db.count == db.entries.len {
		mut next_cap := if db.entries.len == 0 {
			if eff_limit < 16 { eff_limit } else { 16 }
		} else if db.entries.len > eff_limit / 2 {
			eff_limit
		} else {
			db.entries.len * 2
		}
		if next_cap <= db.count {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'snapshot diff exceeds max_changes')
		}
		mut next := []DiffEntry{len: next_cap, cap: next_cap}
		if db.count > 0 {
			unsafe {
				vmemcpy(next.data, db.entries.data, db.count * int(sizeof(DiffEntry)))
			}
		}
		if db.entries.cap > 0 {
			unsafe { db.entries.free() }
		}
		db.entries = next
	}
	idx := db.count
	db.count++
	return idx
}

fn (mut db DiffBuilder) ensure_buf_space(extra u64) ! {
	if extra == 0 {
		return
	}
	if extra > u64(diff_max_buf_cap) - u64(db.pos) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'snapshot diff buffer exceeds limit')
	}
	need := db.pos + int(extra)
	if need <= db.buf.len {
		return
	}
	mut next_cap := if db.buf.len == 0 { 256 } else { db.buf.len }
	for next_cap < need {
		if next_cap > diff_max_buf_cap / 2 {
			next_cap = diff_max_buf_cap
			break
		}
		next_cap += next_cap
	}
	if next_cap < need {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'snapshot diff buffer exceeds limit')
	}
	mut next := []u8{len: next_cap, cap: next_cap}
	if db.pos > 0 {
		unsafe {
			vmemcpy(next.data, db.buf.data, db.pos)
		}
	}
	if db.buf.cap > 0 {
		unsafe { db.buf.free() }
	}
	db.buf = next
}

fn (mut db DiffBuilder) write_str(s string) !int {
	db.ensure_buf_space(u64(s.len) + u64(1))!
	off := db.pos
	if s != '' {
		unsafe {
			vmemcpy(&db.buf[db.pos], s.str, s.len)
		}
		db.pos += s.len
	}
	db.buf[db.pos] = 0
	db.pos++
	return off
}

fn (mut db DiffBuilder) write_i64(v i64) !(int, int) {
	n := i64_decimal_len(v)
	db.ensure_buf_space(u64(n) + u64(1))!
	off := db.pos
	if v == 0 {
		db.buf[off] = `0`
		db.buf[off + 1] = 0
		db.pos = off + 2
		return off, 1
	}
	mut mag := u64(0)
	if v < 0 {
		db.buf[off] = `-`
		if v == i64(-9223372036854775807 - 1) {
			mag = u64(9223372036854775808)
		} else {
			mag = u64(-v)
		}
	} else {
		mag = u64(v)
	}
	mut idx := off + n - 1
	for mag > 0 {
		db.buf[idx] = u8(`0` + (mag % 10))
		mag /= 10
		idx--
	}
	db.buf[off + n] = 0
	db.pos = off + n + 1
	return off, n
}

fn (mut db DiffBuilder) write_u64(v u64) !(int, int) {
	n := u64_decimal_len(v)
	db.ensure_buf_space(u64(n) + u64(1))!
	off := db.pos
	if v == 0 {
		db.buf[off] = `0`
		db.buf[off + 1] = 0
		db.pos = off + 2
		return off, 1
	}
	mut mag := v
	mut idx := off + n - 1
	for mag > 0 {
		db.buf[idx] = u8(`0` + (mag % 10))
		mag /= 10
		idx--
	}
	db.buf[off + n] = 0
	db.pos = off + n + 1
	return off, n
}

fn (mut db DiffBuilder) write_value(rv &ResolvedValue) !(int, int) {
	match rv.value_type {
		.str_val {
			if rv.str_val.len == 0 {
				return 0, 0
			}
			off := db.write_str(rv.str_val)!
			return off, rv.str_val.len
		}
		.int_val {
			return db.write_i64(rv.int_val)
		}
		.u64_val {
			return db.write_u64(rv.u64_val)
		}
		.bool_val, .unset {
			return 0, 0
		}
	}
}

fn (mut db DiffBuilder) ensure_redaction() ! {
	if db.has_redaction {
		return
	}
	db.redaction_off = db.write_str(db.repl)!
	db.redaction_len = db.repl.len
	db.has_redaction = true
}

fn (mut db DiffBuilder) push_removed(ra &ResolvedValue) ! {
	idx := db.ensure_entry_slot()!
	sens := ra.sensitive
	if sens {
		db.ensure_redaction()!
	}
	k_off := db.write_str(ra.key)!
	mut o_off := 0
	mut o_len := 0
	if !sens {
		o_off, o_len = db.write_value(ra)!
	}
	db.entries[idx] = DiffEntry{
		key_off:   k_off
		key_len:   ra.key.len
		old_off:   o_off
		old_len:   o_len
		kind:      .removed
		old_type:  ra.value_type
		new_type:  .unset
		old_bool:  if sens { false } else { ra.bool_val }
		sensitive: sens
	}
	db.removed_n++
}

fn (mut db DiffBuilder) push_added(rb &ResolvedValue) ! {
	idx := db.ensure_entry_slot()!
	sens := rb.sensitive
	if sens {
		db.ensure_redaction()!
	}
	k_off := db.write_str(rb.key)!
	mut n_off := 0
	mut n_len := 0
	if !sens {
		n_off, n_len = db.write_value(rb)!
	}
	db.entries[idx] = DiffEntry{
		key_off:   k_off
		key_len:   rb.key.len
		new_off:   n_off
		new_len:   n_len
		kind:      .added
		old_type:  .unset
		new_type:  rb.value_type
		new_bool:  if sens { false } else { rb.bool_val }
		sensitive: sens
	}
	db.added_n++
}

fn (mut db DiffBuilder) push_changed(ra &ResolvedValue, rb &ResolvedValue) ! {
	idx := db.ensure_entry_slot()!
	sens := ra.sensitive || rb.sensitive
	if sens {
		db.ensure_redaction()!
	}
	k_off := db.write_str(ra.key)!
	mut o_off := 0
	mut o_len := 0
	mut n_off := 0
	mut n_len := 0
	if !sens {
		o_off, o_len = db.write_value(ra)!
		n_off, n_len = db.write_value(rb)!
	}
	db.entries[idx] = DiffEntry{
		key_off:   k_off
		key_len:   ra.key.len
		old_off:   o_off
		old_len:   o_len
		new_off:   n_off
		new_len:   n_len
		kind:      .changed
		old_type:  ra.value_type
		new_type:  rb.value_type
		old_bool:  if sens { false } else { ra.bool_val }
		new_bool:  if sens { false } else { rb.bool_val }
		sensitive: sens
	}
	db.changed_n++
}

// diff_snapshots computes the linear single-pass O(|a| + |b|) sorted-merge diff from snapshot a
// to snapshot b. Fails closed with err_invalid_input on nil/uninitialized snapshots (version == 0),
// unset value types, or invalid DiffOptions; fails closed with err_limit_exceeded if changes exceed
// opts.max_changes (error atomicity: zero leaked allocations on any failure).
// Parity invariant: diff.is_empty() == a.equals_values(*b) for all valid loaded snapshots a, b.
pub fn diff_snapshots(a &Snapshot, b &Snapshot, opts DiffOptions) !SnapshotDiff {
	opts.validate()!
	if a == unsafe { nil } || b == unsafe { nil } || a.ver == 0 || b.ver == 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'uninitialized snapshot')
	}
	na := a.values.len
	nb := b.values.len
	av_ptr := unsafe { &ResolvedValue(a.values.data) }
	bv_ptr := unsafe { &ResolvedValue(b.values.data) }

	mut ok := false
	mut db := DiffBuilder{
		repl:        opts.redaction_replacement
		max_changes: opts.max_changes
	}
	defer {
		if !ok {
			db.destroy()
		}
	}

	mut i := 0
	mut j := 0
	for i < na && j < nb {
		ra := unsafe { &av_ptr[i] }
		rb := unsafe { &bv_ptr[j] }
		if ra.value_type == .unset || rb.value_type == .unset {
			return errors.new_literal(err_invalid_input, .invalid_input, 'snapshot contains unset value type')
		}
		cmp := cmp_str(ra.key, rb.key)
		if cmp == 0 {
			if !resolved_values_equal(ra, rb) {
				db.push_changed(ra, rb)!
			}
			i++
			j++
		} else if cmp < 0 {
			db.push_removed(ra)!
			i++
		} else {
			db.push_added(rb)!
			j++
		}
	}
	for i < na {
		ra := unsafe { &av_ptr[i] }
		if ra.value_type == .unset {
			return errors.new_literal(err_invalid_input, .invalid_input, 'snapshot contains unset value type')
		}
		db.push_removed(ra)!
		i++
	}
	for j < nb {
		rb := unsafe { &bv_ptr[j] }
		if rb.value_type == .unset {
			return errors.new_literal(err_invalid_input, .invalid_input, 'snapshot contains unset value type')
		}
		db.push_added(rb)!
		j++
	}
	ok = true
	if db.count == 0 {
		return SnapshotDiff{}
	}
	return SnapshotDiff{
		entries:       db.entries
		count:         db.count
		buf:           db.buf
		buf_used:      db.pos
		redaction_off: db.redaction_off
		redaction_len: db.redaction_len
		added_n:       db.added_n
		removed_n:     db.removed_n
		changed_n:     db.changed_n
	}
}

// len returns the total number of diff entries (added + removed + changed).
pub fn (d SnapshotDiff) len() int {
	return d.count
}

// is_empty reports whether d contains zero differences.
pub fn (d SnapshotDiff) is_empty() bool {
	return d.count == 0
}

// added_count returns the number of keys present only in the target snapshot.
pub fn (d SnapshotDiff) added_count() int {
	return d.added_n
}

// removed_count returns the number of keys present only in the source snapshot.
pub fn (d SnapshotDiff) removed_count() int {
	return d.removed_n
}

// changed_count returns the number of keys present in both snapshots with differing type or value.
pub fn (d SnapshotDiff) changed_count() int {
	return d.changed_n
}

// at returns a non-owning DiffEntryView at sorted index, or none if out of bounds.
pub fn (d SnapshotDiff) at(index int) ?DiffEntryView {
	if index < 0 || index >= d.count {
		return none
	}
	return d.entry_view(d.entries[index])
}

// find performs an O(log |d|) binary search for key, returning a non-owning DiffEntryView or none.
pub fn (d SnapshotDiff) find(key string) ?DiffEntryView {
	mut lo := 0
	mut hi := d.count - 1
	for lo <= hi {
		mid := lo + (hi - lo) / 2
		e := d.entries[mid]
		k := diff_buf_view(d.buf, e.key_off, e.key_len)
		cmp := cmp_str(k, key)
		if cmp == 0 {
			return d.entry_view(e)
		}
		if cmp < 0 {
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return none
}

// clone returns an independent deep owned copy of d.
pub fn (d SnapshotDiff) clone() SnapshotDiff {
	if d.count == 0 {
		return SnapshotDiff{}
	}
	mut entries := []DiffEntry{len: d.count, cap: d.count}
	unsafe {
		vmemcpy(entries.data, d.entries.data, d.count * int(sizeof(DiffEntry)))
	}
	mut buf := []u8{len: d.buf_used, cap: d.buf_used}
	if d.buf_used > 0 {
		unsafe {
			vmemcpy(buf.data, d.buf.data, d.buf_used)
		}
	}
	return SnapshotDiff{
		entries:       entries
		count:         d.count
		buf:           buf
		buf_used:      d.buf_used
		redaction_off: d.redaction_off
		redaction_len: d.redaction_len
		added_n:       d.added_n
		removed_n:     d.removed_n
		changed_n:     d.changed_n
	}
}

// format_redacted formats all diff entries deterministically in sorted key order:
// "+ key=new" for added, "- key=old" for removed, and "~ key=old -> new" for changed.
// Sensitive entries are already redacted at construction time and never expose raw secrets.
// Caller owns the returned string under -gc none (empty string on empty diff is a literal).
pub fn (d SnapshotDiff) format_redacted() !string {
	if d.count == 0 {
		return ''
	}
	mut total_len := u64(0)
	for i in 0 .. d.count {
		ev := d.entry_view(d.entries[i])
		if i > 0 {
			total_len++
		}
		// Prefix ("+ ", "- ", "~ ") + key + "="
		total_len += u64(2) + u64(ev.key.len) + 1
		match ev.kind {
			.added {
				total_len += u64(ev.new_value.len)
			}
			.removed {
				total_len += u64(ev.old_value.len)
			}
			.changed {
				total_len += u64(ev.old_value.len) + 4 + u64(ev.new_value.len)
			}
			.unset {}
		}
		if total_len >= u64(max_int) {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'formatted diff exceeds max_int')
		}
	}
	out_len := int(total_len)
	unsafe {
		mut out := malloc_noscan(out_len + 1)
		mut pos := 0
		for i in 0 .. d.count {
			ev := d.entry_view(d.entries[i])
			if i > 0 {
				out[pos] = `\n`
				pos++
			}
			match ev.kind {
				.added {
					out[pos] = `+`
				}
				.removed {
					out[pos] = `-`
				}
				.changed {
					out[pos] = `~`
				}
				.unset {
					out[pos] = `?`
				}
			}
			pos++
			out[pos] = ` `
			pos++
			if ev.key.len > 0 {
				vmemcpy(out + pos, ev.key.str, ev.key.len)
				pos += ev.key.len
			}
			out[pos] = `=`
			pos++
			match ev.kind {
				.added {
					if ev.new_value.len > 0 {
						vmemcpy(out + pos, ev.new_value.str, ev.new_value.len)
						pos += ev.new_value.len
					}
				}
				.removed {
					if ev.old_value.len > 0 {
						vmemcpy(out + pos, ev.old_value.str, ev.old_value.len)
						pos += ev.old_value.len
					}
				}
				.changed {
					if ev.old_value.len > 0 {
						vmemcpy(out + pos, ev.old_value.str, ev.old_value.len)
						pos += ev.old_value.len
					}
					vmemcpy(out + pos, c' -> ', 4)
					pos += 4
					if ev.new_value.len > 0 {
						vmemcpy(out + pos, ev.new_value.str, ev.new_value.len)
						pos += ev.new_value.len
					}
				}
				.unset {}
			}
		}
		out[out_len] = 0
		return tos(out, out_len)
	}
}

// destroy releases all owned storage idempotently under -gc none.
pub fn (mut d SnapshotDiff) destroy() {
	if d.entries.cap > 0 {
		unsafe { d.entries.free() }
	}
	if d.buf.cap > 0 {
		unsafe { d.buf.free() }
	}
	d = SnapshotDiff{}
}

fn (d SnapshotDiff) entry_view(e DiffEntry) DiffEntryView {
	red := if e.sensitive { diff_buf_view(d.buf, d.redaction_off, d.redaction_len) } else { '' }
	old_v := match e.kind {
		.removed, .changed {
			if e.sensitive {
				red
			} else if e.old_type == .bool_val {
				if e.old_bool { 'true' } else { 'false' }
			} else {
				diff_buf_view(d.buf, e.old_off, e.old_len)
			}
		}
		else {
			''
		}
	}
	new_v := match e.kind {
		.added, .changed {
			if e.sensitive {
				red
			} else if e.new_type == .bool_val {
				if e.new_bool { 'true' } else { 'false' }
			} else {
				diff_buf_view(d.buf, e.new_off, e.new_len)
			}
		}
		else {
			''
		}
	}
	return DiffEntryView{
		key:       diff_buf_view(d.buf, e.key_off, e.key_len)
		kind:      e.kind
		old_type:  e.old_type
		new_type:  e.new_type
		old_value: old_v
		new_value: new_v
		sensitive: e.sensitive
	}
}

@[inline]
fn cmp_str(a string, b string) i32 {
	min_len := if a.len < b.len { a.len } else { b.len }
	if min_len > 0 {
		r := unsafe { C.memcmp(a.str, b.str, uint(min_len)) }
		if r != 0 {
			return r
		}
	}
	if a.len < b.len {
		return -1
	}
	if a.len > b.len {
		return 1
	}
	return 0
}

@[inline]
fn resolved_values_equal(a &ResolvedValue, b &ResolvedValue) bool {
	if a.value_type != b.value_type {
		return false
	}
	return match a.value_type {
		.str_val { a.str_val == b.str_val }
		.int_val { a.int_val == b.int_val }
		.u64_val { a.u64_val == b.u64_val }
		.bool_val { a.bool_val == b.bool_val }
		.unset { true }
	}
}

fn u64_decimal_len(v u64) int {
	if v == 0 {
		return 1
	}
	mut n := 0
	mut mag := v
	for mag > 0 {
		mag /= 10
		n++
	}
	return n
}

fn i64_decimal_len(v i64) int {
	if v == 0 {
		return 1
	}
	mut n := 0
	mut mag := u64(0)
	if v < 0 {
		n = 1
		if v == i64(-9223372036854775807 - 1) {
			mag = u64(9223372036854775808)
		} else {
			mag = u64(-v)
		}
	} else {
		mag = u64(v)
	}
	for mag > 0 {
		mag /= 10
		n++
	}
	return n
}

fn diff_buf_view(buf []u8, off int, n int) string {
	if n <= 0 {
		return ''
	}
	return unsafe { tos(&buf[off], n) }
}
