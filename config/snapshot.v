module config

import base.errors
import base.validate

struct ResolvedValue {
	key        string
	value_type ValueType
	str_val    string
	int_val    i64
	u64_val    u64
	bool_val   bool
	origin     string
	kind       SourceKind
	sensitive  bool
}

// Snapshot is an immutable, validated configuration view with zero mutable aliases.
// Zero value Snapshot{} has version() == 0 and len() == 0.
// Single owner; call destroy() under -gc none.
pub struct Snapshot {
	ver    u64
	values []ResolvedValue
}

// load_snapshot reads built-in SourceSpecs in explicit precedence order (later overrides earlier),
// validates against schema fail-closed, and returns an owned immutable Snapshot at version 1.
pub fn load_snapshot(sources []SourceSpec, schema Schema, opts LoadOptions) !Snapshot {
	if sources.len == 0 {
		return errors.new_literal(err_missing_source, .not_found, 'at least one source is required')
	}
	mut schema_idx := validate_schema_and_index(schema)!
	defer {
		schema_idx.destroy()
	}
	opts.validate()!
	initial_merge_cap := if opts.max_entries < schema.fields.len {
		opts.max_entries
	} else {
		schema.fields.len
	}
	mut merge_idx := new_key_index(initial_merge_cap)!
	defer {
		merge_idx.destroy()
	}
	mut merged := []Entry{cap: initial_merged_cap(opts.max_entries, schema.fields.len)}
	for i in 0 .. sources.len {
		mut raw := read_source_spec(sources[i]) or {
			destroy_entries(mut merged)
			return err
		}
		merge_raw_into(mut merged, mut merge_idx, raw, opts.max_entries) or {
			raw.destroy()
			destroy_entries(mut merged)
			return err
		}
		raw.destroy()
	}
	snap := build_snapshot_from_merged(merged, merge_idx, schema, schema_idx) or {
		destroy_entries(mut merged)
		return err
	}
	destroy_entries(mut merged)
	return snap
}

// load_from_sources reads borrowed custom Source implementations for the duration of the call,
// applying explicit slice precedence order and returning an owned immutable Snapshot at version 1.
pub fn load_from_sources(sources []Source, schema Schema, opts LoadOptions) !Snapshot {
	if sources.len == 0 {
		return errors.new_literal(err_missing_source, .not_found, 'at least one source is required')
	}
	mut schema_idx := validate_schema_and_index(schema)!
	defer {
		schema_idx.destroy()
	}
	opts.validate()!
	initial_merge_cap := if opts.max_entries < schema.fields.len {
		opts.max_entries
	} else {
		schema.fields.len
	}
	mut merge_idx := new_key_index(initial_merge_cap)!
	defer {
		merge_idx.destroy()
	}
	mut merged := []Entry{cap: initial_merged_cap(opts.max_entries, schema.fields.len)}
	for i in 0 .. sources.len {
		mut raw := sources[i].read_all() or {
			destroy_entries(mut merged)
			return err
		}
		merge_raw_into(mut merged, mut merge_idx, raw, opts.max_entries) or {
			raw.destroy()
			destroy_entries(mut merged)
			return err
		}
		raw.destroy()
	}
	snap := build_snapshot_from_merged(merged, merge_idx, schema, schema_idx) or {
		destroy_entries(mut merged)
		return err
	}
	destroy_entries(mut merged)
	return snap
}

// validate_entries validates merged EntryViews against schema without echoing sensitive values,
// returning an owned validate.Report.
pub fn validate_entries(entries []EntryView, schema Schema) !validate.Report {
	mut schema_idx := validate_schema_and_index(schema)!
	defer {
		schema_idx.destroy()
	}
	mut rep := validate.new_report(schema.max_violations)!
	mut seen := []bool{len: schema.fields.len}
	defer {
		if seen.cap > 0 {
			unsafe { seen.free() }
		}
	}
	validate_entries_into(entries, schema, schema_idx, mut seen, mut rep) or {
		if err.code() == validate.err_report_full {
			unsafe { err.free() }
			return rep
		}
		rep.destroy()
		return err
	}
	return rep
}

fn validate_entries_into(entries []EntryView, schema Schema, schema_idx KeyIndex, mut seen []bool, mut rep validate.Report) ! {
	for i in 0 .. entries.len {
		e := entries[i]
		f_idx := schema_idx.find_field(schema.fields, e.key)
		if f_idx < 0 {
			if !schema.allow_unknown {
				rep.add(e.key, err_unknown_key, 'unknown configuration key')!
			}
			continue
		}
		seen[f_idx] = true
		f := schema.fields[f_idx]
		match f.value_type {
			.str_val {
				if f.non_empty && e.raw_value.len == 0 {
					rep.add(f.key, err_validation_failed, 'configuration value must not be empty')!
				}
			}
			.int_val {
				iv := parse_strict_i64(e.raw_value) or {
					unsafe { err.free() }
					rep.add(f.key, err_type_mismatch, 'expected integer value')!
					continue
				}
				if (f.has_min && iv < f.min_val) || (f.has_max && iv > f.max_val) {
					rep.add(f.key, err_validation_failed, 'integer value out of bounds')!
				}
			}
			.u64_val {
				uv := parse_strict_u64(e.raw_value) or {
					errors.destroy_error(err)
					rep.add(f.key, err_type_mismatch, 'expected unsigned integer value')!
					continue
				}
				if (f.has_min && uv < f.min_u64) || (f.has_max && uv > f.max_u64) {
					rep.add(f.key, err_validation_failed, 'unsigned integer value out of bounds')!
				}
			}
			.bool_val {
				_ = parse_strict_bool(e.raw_value) or {
					unsafe { err.free() }
					rep.add(f.key, err_type_mismatch, 'expected boolean value')!
					continue
				}
			}
			.unset {}
		}
	}
	for i in 0 .. schema.fields.len {
		f := schema.fields[i]
		if !f.required || seen[i] {
			continue
		}
		rep.add(f.key, err_missing_key, 'missing required configuration key')!
	}
}

// version returns the monotonic snapshot revision (>= 1 on loaded snapshots; 0 on zero value).
pub fn (s Snapshot) version() u64 {
	return s.ver
}

// len returns the number of resolved keys in s.
pub fn (s Snapshot) len() int {
	return s.values.len
}

// has reports whether key is present in s.
pub fn (s Snapshot) has(key string) bool {
	return find_resolved_index(s.values, key) >= 0
}

// find_string returns a borrowed string view if key is present with ValueType.str_val, else none.
pub fn (s Snapshot) find_string(key string) ?string {
	idx := find_resolved_index(s.values, key)
	if idx < 0 || s.values[idx].value_type != .str_val {
		return none
	}
	return s.values[idx].str_val
}

// find_int returns the i64 value if key is present with ValueType.int_val, else none.
pub fn (s Snapshot) find_int(key string) ?i64 {
	idx := find_resolved_index(s.values, key)
	if idx < 0 || s.values[idx].value_type != .int_val {
		return none
	}
	return s.values[idx].int_val
}

// find_u64 returns the u64 value if key is present with ValueType.u64_val, else none.
pub fn (s Snapshot) find_u64(key string) ?u64 {
	idx := find_resolved_index(s.values, key)
	if idx < 0 || s.values[idx].value_type != .u64_val {
		return none
	}
	return s.values[idx].u64_val
}

// find_bool returns the bool value if key is present with ValueType.bool_val, else none.
pub fn (s Snapshot) find_bool(key string) ?bool {
	idx := find_resolved_index(s.values, key)
	if idx < 0 || s.values[idx].value_type != .bool_val {
		return none
	}
	return s.values[idx].bool_val
}

// get_string returns a borrowed view of the string value for key.
// Fails with err_missing_key if absent or err_type_mismatch if not ValueType.str_val.
pub fn (s Snapshot) get_string(key string) !string {
	idx := find_resolved_index(s.values, key)
	if idx < 0 {
		return errors.new_literal(err_missing_key, .not_found, 'configuration key not found')
	}
	if s.values[idx].value_type != .str_val {
		return errors.new_literal(err_type_mismatch, .invalid_input, 'configuration key is not a string')
	}
	return s.values[idx].str_val
}

// get_int returns the i64 value for key.
// Fails with err_missing_key if absent or err_type_mismatch if not ValueType.int_val.
pub fn (s Snapshot) get_int(key string) !i64 {
	idx := find_resolved_index(s.values, key)
	if idx < 0 {
		return errors.new_literal(err_missing_key, .not_found, 'configuration key not found')
	}
	if s.values[idx].value_type != .int_val {
		return errors.new_literal(err_type_mismatch, .invalid_input, 'configuration key is not an integer')
	}
	return s.values[idx].int_val
}

// get_u64 returns the u64 value for key.
// Fails with err_missing_key if absent or err_type_mismatch if not ValueType.u64_val.
pub fn (s Snapshot) get_u64(key string) !u64 {
	idx := find_resolved_index(s.values, key)
	if idx < 0 {
		return errors.new_literal(err_missing_key, .not_found, 'configuration key not found')
	}
	if s.values[idx].value_type != .u64_val {
		return errors.new_literal(err_type_mismatch, .invalid_input, 'configuration key is not an unsigned integer')
	}
	return s.values[idx].u64_val
}

// get_bool returns the bool value for key.
// Fails with err_missing_key if absent or err_type_mismatch if not ValueType.bool_val.
pub fn (s Snapshot) get_bool(key string) !bool {
	idx := find_resolved_index(s.values, key)
	if idx < 0 {
		return errors.new_literal(err_missing_key, .not_found, 'configuration key not found')
	}
	if s.values[idx].value_type != .bool_val {
		return errors.new_literal(err_type_mismatch, .invalid_input, 'configuration key is not a boolean')
	}
	return s.values[idx].bool_val
}

// origin_of returns a borrowed view of the winning source origin for key, or none if absent.
pub fn (s Snapshot) origin_of(key string) ?string {
	idx := find_resolved_index(s.values, key)
	if idx < 0 {
		return none
	}
	return s.values[idx].origin
}

// source_kind_of returns the winning SourceKind for key, or none if absent.
pub fn (s Snapshot) source_kind_of(key string) ?SourceKind {
	idx := find_resolved_index(s.values, key)
	if idx < 0 {
		return none
	}
	return s.values[idx].kind
}

// equals_values reports whether s and other have identical resolved keys, types, and values
// (independent of version and provenance).
pub fn (s Snapshot) equals_values(other Snapshot) bool {
	if s.values.len != other.values.len {
		return false
	}
	for i in 0 .. s.values.len {
		a := s.values[i]
		b := other.values[i]
		if a.key != b.key || a.value_type != b.value_type {
			return false
		}
		match a.value_type {
			.str_val {
				if a.str_val != b.str_val {
					return false
				}
			}
			.int_val {
				if a.int_val != b.int_val {
					return false
				}
			}
			.u64_val {
				if a.u64_val != b.u64_val {
					return false
				}
			}
			.bool_val {
				if a.bool_val != b.bool_val {
					return false
				}
			}
			.unset {}
		}
	}
	return true
}

// clone returns a deep independent owned copy of s.
pub fn (s Snapshot) clone() Snapshot {
	mut cloned := []ResolvedValue{cap: s.values.len}
	for i in 0 .. s.values.len {
		rv := s.values[i]
		cloned << ResolvedValue{
			key:        own_str(rv.key)
			value_type: rv.value_type
			str_val:    own_str(rv.str_val)
			int_val:    rv.int_val
			u64_val:    rv.u64_val
			bool_val:   rv.bool_val
			origin:     own_str(rv.origin)
			kind:       rv.kind
			sensitive:  rv.sensitive
		}
	}
	return Snapshot{
		ver:    s.ver
		values: cloned
	}
}

// format_redacted formats all entries deterministically in key order, replacing every
// sensitive value with the caller-supplied non-empty replacement string.
// Fails closed with err_invalid_input if replacement is empty.
// Caller owns the returned string under -gc none.
pub fn (s Snapshot) format_redacted(replacement string) !string {
	if replacement == '' {
		return errors.new_literal(err_invalid_input, .invalid_input, 'redaction replacement must be non-empty')
	}
	if s.values.len == 0 {
		return ''
	}
	mut num_buf := [32]u8{}
	mut total_len := u64(0)
	for i in 0 .. s.values.len {
		rv := s.values[i]
		if i > 0 {
			total_len++
		}
		total_len += u64(rv.key.len) + 1
		if rv.sensitive {
			total_len += u64(replacement.len)
		} else {
			match rv.value_type {
				.str_val { total_len += u64(rv.str_val.len) }
				.int_val { total_len += u64(format_i64_buf(rv.int_val, mut num_buf)) }
				.u64_val { total_len += u64(format_u64_buf(rv.u64_val, mut num_buf)) }
				.bool_val { total_len += if rv.bool_val { u64(4) } else { u64(5) } }
				.unset {}
			}
		}
		if total_len >= u64(max_int) {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'formatted snapshot exceeds max_int')
		}
	}
	out_len := int(total_len)
	unsafe {
		mut out := malloc_noscan(out_len + 1)
		mut pos := 0
		for i in 0 .. s.values.len {
			rv := s.values[i]
			if i > 0 {
				out[pos] = `\n`
				pos++
			}
			if rv.key.len > 0 {
				vmemcpy(out + pos, rv.key.str, rv.key.len)
				pos += rv.key.len
			}
			out[pos] = `=`
			pos++
			if rv.sensitive {
				vmemcpy(out + pos, replacement.str, replacement.len)
				pos += replacement.len
			} else {
				match rv.value_type {
					.str_val {
						if rv.str_val.len > 0 {
							vmemcpy(out + pos, rv.str_val.str, rv.str_val.len)
							pos += rv.str_val.len
						}
					}
					.int_val {
						n := format_i64_buf(rv.int_val, mut num_buf)
						vmemcpy(out + pos, &num_buf[0], n)
						pos += n
					}
					.u64_val {
						n := format_u64_buf(rv.u64_val, mut num_buf)
						vmemcpy(out + pos, &num_buf[0], n)
						pos += n
					}
					.bool_val {
						if rv.bool_val {
							vmemcpy(out + pos, c'true', 4)
							pos += 4
						} else {
							vmemcpy(out + pos, c'false', 5)
							pos += 5
						}
					}
					.unset {}
				}
			}
		}
		out[out_len] = 0
		return tos(out, out_len)
	}
}

// destroy releases all owned ResolvedValue strings and backing storage idempotently under -gc none.
pub fn (mut s Snapshot) destroy() {
	destroy_resolved_values(mut s.values)
	s = Snapshot{}
}

fn parse_strict_i64(raw string) !i64 {
	if raw == '' {
		return errors.new_literal(err_type_mismatch, .invalid_input, 'expected integer value')
	}
	mut idx := 0
	mut neg := false
	if raw[0] == `-` {
		neg = true
		idx = 1
	} else if raw[0] == `+` {
		idx = 1
	}
	if idx >= raw.len {
		return errors.new_literal(err_type_mismatch, .invalid_input, 'expected integer value')
	}
	limit := if neg { u64(9223372036854775808) } else { u64(9223372036854775807) }
	mut acc := u64(0)
	for idx < raw.len {
		b := raw[idx]
		if b < `0` || b > `9` {
			return errors.new_literal(err_type_mismatch, .invalid_input, 'expected integer value')
		}
		d := u64(b - `0`)
		if acc > (limit - d) / 10 {
			return errors.new_literal(err_type_mismatch, .invalid_input, 'integer overflow')
		}
		acc = acc * 10 + d
		idx++
	}
	if neg {
		if acc == u64(9223372036854775808) {
			return i64(-9223372036854775807 - 1)
		}
		return -i64(acc)
	}
	return i64(acc)
}

fn parse_strict_u64(raw string) !u64 {
	if raw == '' {
		return errors.new_literal(err_type_mismatch, .invalid_input, 'expected unsigned integer value')
	}
	mut acc := u64(0)
	for i := 0; i < raw.len; i++ {
		b := raw[i]
		if b < `0` || b > `9` {
			return errors.new_literal(err_type_mismatch, .invalid_input, 'expected unsigned integer value')
		}
		d := u64(b - `0`)
		if acc > (max_u64 - d) / 10 {
			return errors.new_literal(err_type_mismatch, .invalid_input, 'unsigned integer overflow')
		}
		acc = acc * 10 + d
	}
	return acc
}

fn parse_strict_bool(raw string) !bool {
	if raw == 'true' {
		return true
	}
	if raw == 'false' {
		return false
	}
	return errors.new_literal(err_type_mismatch, .invalid_input, 'expected boolean value')
}

fn format_i64_buf(v i64, mut buf [32]u8) int {
	if v == 0 {
		buf[0] = `0`
		return 1
	}
	mut neg := false
	mut mag := u64(0)
	if v < 0 {
		neg = true
		if v == i64(-9223372036854775807 - 1) {
			mag = u64(9223372036854775808)
		} else {
			mag = u64(-v)
		}
	} else {
		mag = u64(v)
	}
	mut rev := [32]u8{}
	mut rn := 0
	for mag > 0 {
		rev[rn] = u8(`0` + (mag % 10))
		mag /= 10
		rn++
	}
	mut pos := 0
	if neg {
		buf[pos] = `-`
		pos++
	}
	for i := rn - 1; i >= 0; i-- {
		buf[pos] = rev[i]
		pos++
	}
	return pos
}

fn format_u64_buf(v u64, mut buf [32]u8) int {
	if v == 0 {
		buf[0] = `0`
		return 1
	}
	mut mag := v
	mut rev := [32]u8{}
	mut rn := 0
	for mag > 0 {
		rev[rn] = u8(`0` + (mag % 10))
		mag /= 10
		rn++
	}
	mut pos := 0
	for i := rn - 1; i >= 0; i-- {
		buf[pos] = rev[i]
		pos++
	}
	return pos
}

fn destroy_resolved_values(mut items []ResolvedValue) {
	for i in 0 .. items.len {
		mut rv := items[i]
		if rv.key.len > 0 {
			unsafe { rv.key.free() }
		}
		if rv.str_val.len > 0 {
			unsafe { rv.str_val.free() }
		}
		if rv.origin.len > 0 {
			unsafe { rv.origin.free() }
		}
	}
	if items.cap > 0 {
		unsafe { items.free() }
	}
	items = []ResolvedValue{}
}

fn merge_raw_into(mut merged []Entry, mut merge_idx KeyIndex, raw RawEntries, max_entries int) ! {
	if raw.items.len == 0 {
		return
	}
	max_hint := key_index_max_cap / 2
	raw_needed := if max_entries - merged.len < raw.items.len {
		max_entries
	} else {
		merged.len + raw.items.len
	}
	hint := if raw_needed < max_hint { raw_needed } else { max_hint }
	merge_idx.ensure_entries(merged, hint)!
	for j in 0 .. raw.items.len {
		ev := raw.items[j].view()
		h := fnv1a_str(ev.key)
		found_idx := merge_idx.find_entry_hashed(merged, ev.key, h)
		if found_idx >= 0 {
			mut old := merged[found_idx]
			old.destroy()
			merged[found_idx] = raw.items[j].clone()
		} else {
			if merged.len >= max_entries {
				return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'merged entry count exceeds max_entries')
			}
			merge_idx.ensure_entries(merged, merged.len + 1)!
			new_idx := merged.len
			append_entry_bounded(mut merged, raw.items[j].clone(), max_entries)!
			merge_idx.put_new_hash(h, new_idx)!
		}
	}
}

fn find_resolved_index(values []ResolvedValue, key string) int {
	mut lo := 0
	mut hi := values.len - 1
	for lo <= hi {
		mid := lo + (hi - lo) / 2
		k := values[mid].key
		if k == key {
			return mid
		}
		if k < key {
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return -1
}

fn build_snapshot_from_merged(merged []Entry, merge_idx KeyIndex, schema Schema, schema_idx KeyIndex) !Snapshot {
	if !schema.allow_unknown {
		for i in 0 .. merged.len {
			if schema_idx.find_field(schema.fields, merged[i].k) < 0 {
				return errors.new_literal(err_unknown_key, .invalid_input, 'unknown configuration key')
			}
		}
	}
	mut resolved := []ResolvedValue{cap: merged.len}
	populate_resolved_from_merged(merged, merge_idx, schema, schema_idx, mut resolved) or {
		destroy_resolved_values(mut resolved)
		return err
	}
	sort_resolved_values(mut resolved)
	return Snapshot{
		ver:    1
		values: resolved
	}
}

fn populate_resolved_from_merged(merged []Entry, merge_idx KeyIndex, schema Schema, schema_idx KeyIndex, mut resolved []ResolvedValue) ! {
	for i in 0 .. schema.fields.len {
		f := schema.fields[i]
		e_idx := merge_idx.find_entry(merged, f.key)
		if e_idx < 0 {
			if f.required {
				return errors.new_literal(err_missing_key, .not_found, 'missing required configuration key')
			}
			continue
		}
		e := merged[e_idx]
		match f.value_type {
			.str_val {
				if f.non_empty && e.val.len == 0 {
					return errors.new_literal(err_validation_failed, .invalid_input, 'configuration value must not be empty')
				}
				resolved << ResolvedValue{
					key:        e.k.clone()
					value_type: .str_val
					str_val:    e.val.clone()
					origin:     e.org.clone()
					kind:       e.knd
					sensitive:  f.sensitive
				}
			}
			.int_val {
				iv := parse_strict_i64(e.val)!
				if (f.has_min && iv < f.min_val) || (f.has_max && iv > f.max_val) {
					return errors.new_literal(err_validation_failed, .invalid_input, 'integer value out of bounds')
				}
				resolved << ResolvedValue{
					key:        e.k.clone()
					value_type: .int_val
					int_val:    iv
					origin:     e.org.clone()
					kind:       e.knd
					sensitive:  f.sensitive
				}
			}
			.u64_val {
				uv := parse_strict_u64(e.val)!
				if (f.has_min && uv < f.min_u64) || (f.has_max && uv > f.max_u64) {
					return errors.new_literal(err_validation_failed, .invalid_input, 'unsigned integer value out of bounds')
				}
				resolved << ResolvedValue{
					key:        e.k.clone()
					value_type: .u64_val
					u64_val:    uv
					origin:     e.org.clone()
					kind:       e.knd
					sensitive:  f.sensitive
				}
			}
			.bool_val {
				bv := parse_strict_bool(e.val)!
				resolved << ResolvedValue{
					key:        e.k.clone()
					value_type: .bool_val
					bool_val:   bv
					origin:     e.org.clone()
					kind:       e.knd
					sensitive:  f.sensitive
				}
			}
			.unset {
				return errors.new_literal(err_invalid_schema, .invalid_input, 'field value_type cannot be unset')
			}
		}
	}
	if schema.allow_unknown {
		for i in 0 .. merged.len {
			e := merged[i]
			if schema_idx.find_field(schema.fields, e.k) < 0 {
				resolved << ResolvedValue{
					key:        e.k.clone()
					value_type: .str_val
					str_val:    e.val.clone()
					origin:     e.org.clone()
					kind:       e.knd
					sensitive:  true
				}
			}
		}
	}
}
