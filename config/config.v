// Module config provides typed, fail-closed configuration loading with explicit source
// precedence, origin tracking, policy-driven secret redaction, immutable Snapshots,
// and atomic Watcher reload. Mechanism separated from policy: zero hidden defaults.
module config

import base.errors

// Local stable error codes for module config (7000..7099).
// Context cancellation and deadline expiration propagate context.err_canceled (5001)
// and context.err_deadline_exceeded (5002) directly.
pub const err_missing_source = 7001
pub const err_parse_failed = 7002
pub const err_unknown_key = 7003
pub const err_missing_key = 7004
pub const err_type_mismatch = 7005
pub const err_ambiguous_key = 7006
pub const err_validation_failed = 7007
pub const err_closed = 7008
pub const err_invalid_schema = 7009
pub const err_limit_exceeded = 7011
pub const err_io_failed = 7012
pub const err_invalid_input = 7013

// SourceKind identifies the provenance class of a configuration entry.
pub enum SourceKind {
	memory
	file
	env
	args
}

// Entry represents a single raw configuration key/value pair tagged with its source origin.
// Single owner of cloned strings; call destroy() under -gc none.
pub struct Entry {
	k   string
	val string
	org string
	knd SourceKind
}

// EntryView is a non-owning read-only view of an Entry (no destroy() method).
pub struct EntryView {
pub:
	key       string
	raw_value string
	origin    string
	kind      SourceKind
}

// new_entry constructs an owned Entry by cloning key, raw_value, and origin.
pub fn new_entry(key string, raw_value string, origin string, kind SourceKind) Entry {
	return Entry{
		k:   key.clone()
		val: raw_value.clone()
		org: origin.clone()
		knd: kind
	}
}

// key returns a borrowed view of the entry key.
pub fn (e Entry) key() string {
	return e.k
}

// raw_value returns a borrowed view of the raw string value.
pub fn (e Entry) raw_value() string {
	return e.val
}

// origin returns a borrowed view of the source origin name.
pub fn (e Entry) origin() string {
	return e.org
}

// kind returns the SourceKind of e.
pub fn (e Entry) kind() SourceKind {
	return e.knd
}

// view returns a non-owning EntryView borrowing e's strings.
pub fn (e Entry) view() EntryView {
	return EntryView{
		key:       e.k
		raw_value: e.val
		origin:    e.org
		kind:      e.knd
	}
}

// clone returns an independent owned copy of e.
pub fn (e Entry) clone() Entry {
	return Entry{
		k:   e.k.clone()
		val: e.val.clone()
		org: e.org.clone()
		knd: e.knd
	}
}

// destroy releases owned string buffers idempotently under -gc none.
pub fn (mut e Entry) destroy() {
	if e.k.len > 0 {
		unsafe { e.k.free() }
	}
	if e.val.len > 0 {
		unsafe { e.val.free() }
	}
	if e.org.len > 0 {
		unsafe { e.org.free() }
	}
	e = Entry{}
}

// RawEntries owns a private slice of Entry records returned by source reads.
// Single owner; call destroy() under -gc none.
pub struct RawEntries {
mut:
	items []Entry
}

// len returns the number of entries in r.
pub fn (r RawEntries) len() int {
	return r.items.len
}

// at returns a non-owning EntryView at index, or none if out of bounds.
pub fn (r RawEntries) at(index int) ?EntryView {
	if index < 0 || index >= r.items.len {
		return none
	}
	return r.items[index].view()
}

// destroy releases every owned Entry and backing storage idempotently under -gc none.
pub fn (mut r RawEntries) destroy() {
	for i in 0 .. r.items.len {
		mut e := r.items[i]
		e.destroy()
	}
	if r.items.cap > 0 {
		unsafe { r.items.free() }
	}
	r = RawEntries{}
}

// Source produces a complete set of raw configuration entries from an input medium.
// Implemented by MemorySource, TextSource, FileSource, EnvSource, and ArgsSource.
pub interface Source {
	name() string
	kind() SourceKind
	read_all() !RawEntries
}

// SourceSpec is a closed sum type of built-in concrete sources enabling deep ownership and
// leak-free cloning inside long-lived Watchers without interface boxing under -gc none.
pub type SourceSpec = ArgsSource | EnvSource | FileSource | MemorySource | TextSource

// ValueType declares the expected scalar type for a Schema field.
// Zero value is .unset (fail-closed in Schema.validate()).
pub enum ValueType {
	unset
	str_val
	int_val
	bool_val
	u64_val
}

// FieldSpec defines a single typed configuration key without hidden fallback defaults.
pub struct FieldSpec {
pub:
	key        string
	value_type ValueType
	required   bool
	sensitive  bool
	has_min    bool
	min_val    i64
	has_max    bool
	max_val    i64
	min_u64    u64
	max_u64    u64
	non_empty  bool
}

// string_field constructs an explicit string FieldSpec (required and non_empty are explicit).
pub fn string_field(key string, required bool, non_empty bool) FieldSpec {
	return FieldSpec{
		key:        key
		value_type: .str_val
		required:   required
		non_empty:  non_empty
	}
}

// secret_string_field constructs a sensitive non-empty string FieldSpec redacted by format_redacted().
pub fn secret_string_field(key string, required bool) FieldSpec {
	return FieldSpec{
		key:        key
		value_type: .str_val
		required:   required
		sensitive:  true
		non_empty:  true
	}
}

// int_field constructs an explicit integer FieldSpec without numeric range bounds.
pub fn int_field(key string, required bool) FieldSpec {
	return FieldSpec{
		key:        key
		value_type: .int_val
		required:   required
	}
}

// int_range_field constructs an explicit integer FieldSpec bounded by [min_val, max_val].
// Inverted bounds (min_val > max_val) are rejected fail-closed by Schema.validate().
pub fn int_range_field(key string, min_val i64, max_val i64, required bool) FieldSpec {
	return FieldSpec{
		key:        key
		value_type: .int_val
		required:   required
		has_min:    true
		min_val:    min_val
		has_max:    true
		max_val:    max_val
	}
}

// u64_field constructs an explicit unsigned 64-bit integer FieldSpec without range bounds.
pub fn u64_field(key string, required bool) FieldSpec {
	return FieldSpec{
		key:        key
		value_type: .u64_val
		required:   required
	}
}

// u64_range_field constructs an explicit u64 FieldSpec bounded by [min_val, max_val].
// Inverted bounds (min_val > max_val) are rejected fail-closed by Schema.validate().
pub fn u64_range_field(key string, min_val u64, max_val u64, required bool) FieldSpec {
	return FieldSpec{
		key:        key
		value_type: .u64_val
		required:   required
		has_min:    true
		min_u64:    min_val
		has_max:    true
		max_u64:    max_val
	}
}

// bool_field constructs an explicit boolean FieldSpec.
pub fn bool_field(key string, required bool) FieldSpec {
	return FieldSpec{
		key:        key
		value_type: .bool_val
		required:   required
	}
}

// Schema declares the allowed/required configuration fields and strictness rules.
// Fail-closed: allow_unknown defaults to false, ValueType defaults to .unset, max_violations must be > 0.
pub struct Schema {
pub:
	fields         []FieldSpec
	allow_unknown  bool
	max_violations int
}

// validate verifies that s has unique non-empty field keys, non-unset value_type on every field,
// valid integer bounds (min_int <= max_int when both set), and max_violations > 0.
pub fn (s Schema) validate() ! {
	mut idx := validate_schema_and_index(s)!
	idx.destroy()
}

fn validate_schema_and_index(s Schema) !KeyIndex {
	if s.max_violations <= 0 {
		return errors.new_literal(err_invalid_schema, .invalid_input, 'max_violations must be positive')
	}
	mut idx := new_key_index(s.fields.len)!
	mut ok := false
	defer {
		if !ok {
			idx.destroy()
		}
	}
	for i in 0 .. s.fields.len {
		f := s.fields[i]
		if f.key.len == 0 || has_control_bytes(f.key) {
			return errors.new_literal(err_invalid_schema, .invalid_input, 'invalid schema field key')
		}
		if f.value_type == .unset {
			return errors.new_literal(err_invalid_schema, .invalid_input, 'field value_type cannot be unset')
		}
		if f.value_type == .u64_val {
			if f.has_min && f.has_max && f.min_u64 > f.max_u64 {
				return errors.new_literal(err_invalid_schema, .invalid_input, 'min_u64 cannot exceed max_u64')
			}
		} else if f.has_min && f.has_max && f.min_val > f.max_val {
			return errors.new_literal(err_invalid_schema, .invalid_input, 'min_val cannot exceed max_val')
		}
		h := fnv1a_str(f.key)
		if idx.find_field_hashed(s.fields, f.key, h) >= 0 {
			return errors.new_literal(err_invalid_schema, .invalid_input, 'duplicate schema field key')
		}
		idx.put_new_hash(h, i)!
	}
	ok = true
	return idx
}

// LoadOptions specifies explicit positive resource bounds for loading and merging sources.
pub struct LoadOptions {
pub:
	max_entries int
}

// validate verifies LoadOptions are strictly positive.
pub fn (o LoadOptions) validate() ! {
	if o.max_entries <= 0 {
		return errors.new_literal(err_invalid_schema, .invalid_input, 'max_entries must be positive')
	}
}

fn has_nul_byte(s string) bool {
	for i := 0; i < s.len; i++ {
		if s[i] == 0 {
			return true
		}
	}
	return false
}

fn own_str(s string) string {
	if s == '' {
		return ''
	}
	return s.clone()
}

fn has_control_bytes(s string) bool {
	for i := 0; i < s.len; i++ {
		b := s[i]
		if b < 0x20 || b == 0x7f {
			return true
		}
	}
	return false
}

const config_array_header_overhead = u64(31)

fn max_entry_slice_cap() int {
	return int((u64(max_int) - config_array_header_overhead) / u64(sizeof(Entry)))
}

fn initial_merged_cap(max_entries int, schema_fields_len int) int {
	max_alloc := max_entry_slice_cap()
	eff_limit := if max_entries < max_alloc { max_entries } else { max_alloc }
	hint := if schema_fields_len > 16 { schema_fields_len } else { 16 }
	capped_hint := if hint < 1024 { hint } else { 1024 }
	return if eff_limit < capped_hint { eff_limit } else { capped_hint }
}

fn append_entry_bounded(mut items []Entry, entry Entry, max_entries int) ! {
	max_alloc := max_entry_slice_cap()
	eff_limit := if max_entries < max_alloc { max_entries } else { max_alloc }
	if items.len >= eff_limit {
		mut e := entry
		e.destroy()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'entry count exceeds limit')
	}
	if items.len == items.cap {
		mut next_cap := if items.cap == 0 {
			if eff_limit < 16 { eff_limit } else { 16 }
		} else if items.cap > eff_limit / 2 {
			eff_limit
		} else {
			items.cap * 2
		}
		if next_cap <= items.len {
			mut e := entry
			e.destroy()
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'entry count exceeds limit')
		}
		mut next := []Entry{cap: next_cap}
		for i := 0; i < items.len; i++ {
			next << items[i]
		}
		unsafe {
			if items.cap > 0 {
				// Shallow move of Entry structs: release only the superseded backing slice, not Entry strings.
				items.free()
			}
			items = next
		}
	}
	items << entry
}

fn destroy_entries(mut items []Entry) {
	for i in 0 .. items.len {
		mut e := items[i]
		e.destroy()
	}
	if items.cap > 0 {
		unsafe { items.free() }
	}
	items = []Entry{}
}
