module config

import os
import base.errors

// MemorySource provides deterministic in-memory configuration entries.
pub struct MemorySource {
pub:
	source_name string
	pairs       []EntryView
}

// name returns the declared source name.
pub fn (s MemorySource) name() string {
	return s.source_name
}

// kind returns SourceKind.memory.
pub fn (s MemorySource) kind() SourceKind {
	return .memory
}

// read_all returns owned Entry copies of s.pairs, rejecting duplicate keys with err_ambiguous_key.
pub fn (s MemorySource) read_all() !RawEntries {
	mut key_idx := new_key_index(s.pairs.len)!
	defer {
		key_idx.destroy()
	}
	mut items := []Entry{cap: s.pairs.len}
	for i in 0 .. s.pairs.len {
		p := s.pairs[i]
		if p.key.len == 0 || has_control_bytes(p.key) {
			destroy_entries(mut items)
			return errors.new_literal(err_parse_failed, .invalid_input, 'invalid memory entry key')
		}
		h := fnv1a_str(p.key)
		if key_idx.find_entry_hashed(items, p.key, h) >= 0 {
			destroy_entries(mut items)
			return errors.new_literal(err_ambiguous_key, .conflict, 'duplicate key in memory source')
		}
		origin := if p.origin.len > 0 { p.origin } else { s.source_name }
		new_idx := items.len
		items << new_entry(p.key, p.raw_value, origin, .memory)
		key_idx.put_new_hash(h, new_idx) or {
			destroy_entries(mut items)
			return err
		}
	}
	return RawEntries{
		items: items
	}
}

// EnvMapping maps an exact environment variable name to a canonical config key.
pub struct EnvMapping {
pub:
	env_name   string
	config_key string
}

// EnvPair provides an injected (env_name, value) pair for deterministic testing when use_os_env == false.
pub struct EnvPair {
pub:
	env_name string
	value    string
}

// EnvSource reads explicitly mapped environment variables (either from OS env when use_os_env == true,
// or from override_vals when use_os_env == false). Rejects duplicate mappings with err_ambiguous_key.
pub struct EnvSource {
pub:
	source_name   string
	mappings      []EnvMapping
	override_vals []EnvPair
	use_os_env    bool
}

// name returns the declared environment source name.
pub fn (s EnvSource) name() string {
	return s.source_name
}

// kind returns SourceKind.env.
pub fn (s EnvSource) kind() SourceKind {
	return .env
}

// read_all extracts mapped environment values into owned RawEntries.
pub fn (s EnvSource) read_all() !RawEntries {
	mut env_idx := new_key_index(s.mappings.len)!
	defer {
		env_idx.destroy()
	}
	mut key_idx := new_key_index(s.mappings.len)!
	defer {
		key_idx.destroy()
	}
	for i in 0 .. s.mappings.len {
		m := s.mappings[i]
		if m.env_name.len == 0 || has_control_bytes(m.env_name) || m.config_key.len == 0
			|| has_control_bytes(m.config_key) {
			return errors.new_literal(err_parse_failed, .invalid_input, 'invalid env mapping')
		}
		he := fnv1a_str(m.env_name)
		hk := fnv1a_str(m.config_key)
		if env_idx.find_env_mapping_name_hashed(s.mappings, m.env_name, he) >= 0
			|| key_idx.find_env_mapping_key_hashed(s.mappings, m.config_key, hk) >= 0 {
			return errors.new_literal(err_ambiguous_key, .conflict, 'duplicate env mapping')
		}
		env_idx.put_new_hash(he, i)!
		key_idx.put_new_hash(hk, i)!
	}
	mut ov_idx := KeyIndex{}
	defer {
		ov_idx.destroy()
	}
	if !s.use_os_env {
		ov_idx = new_key_index(s.override_vals.len)!
		for i in 0 .. s.override_vals.len {
			ov := s.override_vals[i]
			if ov.env_name.len == 0 || has_control_bytes(ov.env_name) {
				return errors.new_literal(err_parse_failed, .invalid_input, 'invalid env override name')
			}
			ho := fnv1a_str(ov.env_name)
			if ov_idx.find_env_pair_hashed(s.override_vals, ov.env_name, ho) >= 0 {
				return errors.new_literal(err_ambiguous_key, .conflict, 'duplicate env override')
			}
			ov_idx.put_new_hash(ho, i)!
		}
	}
	mut items := []Entry{cap: s.mappings.len}
	for i in 0 .. s.mappings.len {
		m := s.mappings[i]
		if s.use_os_env {
			if val := os.getenv_opt(m.env_name) {
				items << new_entry(m.config_key, val, s.source_name, .env)
				if val.len > 0 {
					unsafe { val.free() }
				}
			}
		} else {
			ov_i := ov_idx.find_env_pair(s.override_vals, m.env_name)
			if ov_i >= 0 {
				items << new_entry(m.config_key, s.override_vals[ov_i].value, s.source_name,
					.env)
			}
		}
	}
	return RawEntries{
		items: items
	}
}

// ArgsSource parses explicit --key=value flags from a caller-supplied argument list.
// Rejects malformed tokens (err_parse_failed) and duplicate keys (err_ambiguous_key).
pub struct ArgsSource {
pub:
	source_name string
	args        []string
}

// name returns the declared args source name.
pub fn (s ArgsSource) name() string {
	return s.source_name
}

// kind returns SourceKind.args.
pub fn (s ArgsSource) kind() SourceKind {
	return .args
}

// read_all parses s.args into owned RawEntries.
pub fn (s ArgsSource) read_all() !RawEntries {
	mut key_idx := new_key_index(s.args.len)!
	defer {
		key_idx.destroy()
	}
	mut items := []Entry{cap: s.args.len}
	for i in 0 .. s.args.len {
		arg := s.args[i]
		if arg.len < 4 || arg[0] != `-` || arg[1] != `-` || has_control_bytes(arg) {
			destroy_entries(mut items)
			return errors.new_literal(err_parse_failed, .invalid_input, 'invalid cli argument')
		}
		mut eq_idx := -1
		for p := 2; p < arg.len; p++ {
			if arg[p] == `=` {
				eq_idx = p
				break
			}
		}
		if eq_idx <= 2 {
			destroy_entries(mut items)
			return errors.new_literal(err_parse_failed, .invalid_input, 'invalid cli argument key')
		}
		h := fnv1a_span(arg, 2, eq_idx)
		if key_idx.find_entry_span_hashed(items, arg, 2, eq_idx, h) >= 0 {
			destroy_entries(mut items)
			return errors.new_literal(err_ambiguous_key, .conflict, 'duplicate key in args source')
		}
		new_idx := items.len
		items << Entry{
			k:   alloc_sub_string(arg, 2, eq_idx)
			val: alloc_sub_string(arg, eq_idx + 1, arg.len)
			org: own_str(s.source_name)
			knd: .args
		}
		key_idx.put_new_hash(h, new_idx) or {
			destroy_entries(mut items)
			return err
		}
	}
	return RawEntries{
		items: items
	}
}

fn read_source_spec(spec SourceSpec) !RawEntries {
	return match spec {
		MemorySource { spec.read_all() }
		TextSource { spec.read_all() }
		FileSource { spec.read_all() }
		EnvSource { spec.read_all() }
		ArgsSource { spec.read_all() }
	}
}

fn slice_eq_str(buf string, start int, end int, target string) bool {
	n := end - start
	if n != target.len {
		return false
	}
	for i := 0; i < n; i++ {
		if buf[start + i] != target[i] {
			return false
		}
	}
	return true
}

fn alloc_sub_string(src string, start int, end int) string {
	n := end - start
	if n <= 0 {
		return ''
	}
	unsafe {
		mut p := malloc_noscan(n + 1)
		vmemcpy(p, src.str + start, n)
		p[n] = 0
		return tos(p, n)
	}
}
