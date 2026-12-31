module config

import os
import base.context
import base.errors
import base.validate

struct LawRng {
mut:
	state u64
}

fn (mut r LawRng) next_u32() u32 {
	r.state = r.state * 6364136223846793005 + 1442695040888963407
	return u32(r.state >> 32)
}

fn (mut r LawRng) next_int(bound int) int {
	return int(r.next_u32() % u32(bound))
}

fn test_law_precedence_determinism_and_reversal() {
	seed := u64(0x517cc1b727220a95)
	mut rng := LawRng{
		state: seed
	}
	keys := ['k0', 'k1', 'k2', 'k3', 'k4']
	schema := Schema{
		fields:         [
			FieldSpec{
				key:        'k0'
				value_type: .int_val
			},
			FieldSpec{
				key:        'k1'
				value_type: .int_val
			},
			FieldSpec{
				key:        'k2'
				value_type: .int_val
			},
			FieldSpec{
				key:        'k3'
				value_type: .int_val
			},
			FieldSpec{
				key:        'k4'
				value_type: .int_val
			},
		]
		max_violations: 8
	}
	src_names := ['s0', 's1', 's2', 's3', 's4']
	val_strs := ['10', '20', '30', '40', '50', '60', '70', '80', '90', '100']
	defer {
		unsafe {
			(&array(&keys)).free()
			schema.fields.free()
			(&array(&src_names)).free()
			(&array(&val_strs)).free()
		}
	}
	for trial in 0 .. 25 {
		num_sources := 2 + rng.next_int(4)
		mut specs := []SourceSpec{cap: num_sources}
		mut exp_has := [false, false, false, false, false]
		mut exp_val := [i64(0), 0, 0, 0, 0]
		mut exp_org := ['', '', '', '', '']
		for s_idx in 0 .. num_sources {
			mut pairs := []EntryView{cap: keys.len}
			for k_idx in 0 .. keys.len {
				if rng.next_int(2) == 1 {
					v_idx := rng.next_int(val_strs.len)
					pairs << EntryView{
						key:       keys[k_idx]
						raw_value: val_strs[v_idx]
						origin:    src_names[s_idx]
					}
					exp_has[k_idx] = true
					exp_val[k_idx] = i64((v_idx + 1) * 10)
					exp_org[k_idx] = src_names[s_idx]
				}
			}
			specs << SourceSpec(MemorySource{
				source_name: src_names[s_idx]
				pairs:       pairs
			})
		}
		mut snap := load_snapshot(specs, schema, LoadOptions{ max_entries: 16 })!
		for k_idx in 0 .. keys.len {
			if exp_has[k_idx] {
				assert snap.has(keys[k_idx])
				assert snap.get_int(keys[k_idx])! == exp_val[k_idx]
				assert snap.origin_of(keys[k_idx]) or { '' } == exp_org[k_idx]
			} else {
				assert !snap.has(keys[k_idx])
			}
		}
		snap.destroy()

		// Reverse sources and compute independent reversed oracle.
		mut rev_specs := []SourceSpec{cap: num_sources}
		mut rev_has := [false, false, false, false, false]
		mut rev_val := [i64(0), 0, 0, 0, 0]
		mut rev_org := ['', '', '', '', '']
		for r_i := num_sources - 1; r_i >= 0; r_i-- {
			rev_specs << specs[r_i]
			sp := specs[r_i]
			if sp is MemorySource {
				for p in sp.pairs {
					for k_idx in 0 .. keys.len {
						if p.key == keys[k_idx] {
							rev_has[k_idx] = true
							rev_val[k_idx] = parse_strict_i64(p.raw_value) or { 0 }
							rev_org[k_idx] = p.origin
						}
					}
				}
			}
		}
		mut rev_snap := load_snapshot(rev_specs, schema, LoadOptions{ max_entries: 16 })!
		for k_idx in 0 .. keys.len {
			if rev_has[k_idx] {
				assert rev_snap.get_int(keys[k_idx])! == rev_val[k_idx]
				assert rev_snap.origin_of(keys[k_idx]) or { '' } == rev_org[k_idx]
			} else {
				assert !rev_snap.has(keys[k_idx])
			}
		}
		rev_snap.destroy()
		for sp in specs {
			if sp is MemorySource {
				unsafe { sp.pairs.free() }
			}
		}
		unsafe {
			specs.free()
			rev_specs.free()
			exp_has.free()
			exp_val.free()
			(&array(&exp_org)).free()
			rev_has.free()
			rev_val.free()
			(&array(&rev_org)).free()
		}
	}
}

fn assert_canceled_reload_preserves(mut w Watcher, mut bg context.Context) ! {
	mut cctx, mut cancel := context.with_cancel(mut bg, context.ContextOptions{
		max_callbacks: 2
		max_children:  2
	})!
	cancel.cancel()
	if mut cs := w.reload(cctx) {
		cs.destroy()
		assert false
	} else {
		assert err.code() == context.err_canceled
		errors.destroy_error(err)
	}
	cctx.destroy()
	cancel.close()
}

fn test_law_atomic_reload_preservation() {
	run_atomic_reload_law()!
}

fn make_law_temp_path(tag string) string {
	tmp := os.temp_dir()
	pid := os.getpid()
	clean := if tmp.len > 1 && (tmp[tmp.len - 1] == `/` || tmp[tmp.len - 1] == `\\`) {
		tmp[..tmp.len - 1]
	} else {
		tmp
	}
	res := '${clean}/types_law_${tag}_${pid}.cfg'
	if tmp.len > 0 {
		unsafe { tmp.free() }
	}
	return res
}

fn run_atomic_reload_law() ! {
	path := make_law_temp_path('watcher')
	defer {
		os.rm(path) or { unsafe { err.free() } }
		unsafe { path.free() }
	}
	os.write_file(path, 'port = 8000\nenabled = true\n')!
	schema := Schema{
		fields:         [
			FieldSpec{
				key:        'port'
				value_type: .int_val
				required:   true
				has_min:    true
				min_val:    1
				has_max:    true
				max_val:    65535
			},
			FieldSpec{
				key:        'enabled'
				value_type: .bool_val
				required:   true
			},
		]
		max_violations: 8
	}
	w_sources := [
		SourceSpec(FileSource{
			path:        path
			max_bytes:   4096
			max_entries: 16
		}),
	]
	defer {
		unsafe {
			w_sources.free()
			schema.fields.free()
		}
	}
	mut w := open_watcher(w_sources, schema, LoadOptions{ max_entries: 16 })!
	mut bg := context.background()
	defer {
		w.destroy()
		bg.destroy()
	}
	run_atomic_reload_loop(mut w, mut bg, path)!
}

fn run_atomic_reload_loop(mut w Watcher, mut bg context.Context, path string) ! {
	mut rng := LawRng{
		state: u64(0x9e3779b97f4a7c15)
	}
	mut exp_ver := u64(1)
	mut exp_port := i64(8000)
	mut exp_enabled := true

	valid_ports := [i64(8000), 8080, 9000, 9090]
	valid_true := [
		'port = 8000\nenabled = true\n',
		'port = 8080\nenabled = true\n',
		'port = 9000\nenabled = true\n',
		'port = 9090\nenabled = true\n',
	]
	valid_false := [
		'port = 8000\nenabled = false\n',
		'port = 8080\nenabled = false\n',
		'port = 9000\nenabled = false\n',
		'port = 9090\nenabled = false\n',
	]
	invalid_payloads := [
		'port = not_int\nenabled = true\n',
		'port = 70000\nenabled = true\n',
		'port = 8080\nenabled = maybe\n',
		'enabled = true\n',
		'port = 8080\nenabled = true\nextra = 1\n',
		'port = "unterminated\n',
	]
	defer {
		unsafe {
			valid_ports.free()
			(&array(&valid_true)).free()
			(&array(&valid_false)).free()
			(&array(&invalid_payloads)).free()
		}
	}

	for _ in 0 .. 20 {
		op := rng.next_int(3)
		if op == 0 {
			// Valid update (may or may not change values)
			pi := rng.next_int(valid_ports.len)
			nb := rng.next_int(2) == 1
			payload := if nb { valid_true[pi] } else { valid_false[pi] }
			os.write_file(path, payload)!
			mut s := w.reload(bg)!
			defer {
				s.destroy()
			}
			if valid_ports[pi] != exp_port || nb != exp_enabled {
				exp_ver++
				exp_port = valid_ports[pi]
				exp_enabled = nb
			}
			assert s.version() == exp_ver
			assert s.get_int('port')! == exp_port
			assert s.get_bool('enabled')! == exp_enabled
		} else if op == 1 {
			// Invalid file -> must fail and preserve exp_ver, exp_port, exp_enabled
			bad_idx := rng.next_int(invalid_payloads.len)
			os.write_file(path, invalid_payloads[bad_idx])!
			if mut bad := w.reload(bg) {
				bad.destroy()
				assert false
			} else {
				errors.destroy_error(err)
			}
		} else {
			// Canceled context -> must fail with 5001 and preserve state
			assert_canceled_reload_preserves(mut w, mut bg)!
		}
		mut cur := w.snapshot()!
		defer {
			cur.destroy()
		}
		assert cur.version() == exp_ver
		assert cur.get_int('port')! == exp_port
		assert cur.get_bool('enabled')! == exp_enabled
	}
}

fn oracle_validate_schema(s Schema) ! {
	if s.max_violations <= 0 {
		return errors.new_literal(err_invalid_schema, .invalid_input, 'max_violations must be positive')
	}
	for i in 0 .. s.fields.len {
		f := s.fields[i]
		if f.key.len == 0 || has_control_bytes(f.key) {
			return errors.new_literal(err_invalid_schema, .invalid_input, 'invalid schema field key')
		}
		if f.value_type == .unset {
			return errors.new_literal(err_invalid_schema, .invalid_input, 'field value_type cannot be unset')
		}
		if f.has_min && f.has_max && f.min_val > f.max_val {
			return errors.new_literal(err_invalid_schema, .invalid_input, 'min_val cannot exceed max_val')
		}
		for j in 0 .. i {
			if s.fields[j].key == f.key {
				return errors.new_literal(err_invalid_schema, .invalid_input, 'duplicate schema field key')
			}
		}
	}
}

fn oracle_find_field(fields []FieldSpec, key string) int {
	for i in 0 .. fields.len {
		if fields[i].key == key {
			return i
		}
	}
	return -1
}

fn oracle_read_memory(s MemorySource) !RawEntries {
	mut items := []Entry{cap: s.pairs.len}
	for i in 0 .. s.pairs.len {
		p := s.pairs[i]
		if p.key.len == 0 || has_control_bytes(p.key) {
			destroy_entries(mut items)
			return errors.new_literal(err_parse_failed, .invalid_input, 'invalid memory entry key')
		}
		for j in 0 .. items.len {
			if items[j].k == p.key {
				destroy_entries(mut items)
				return errors.new_literal(err_ambiguous_key, .conflict, 'duplicate key in memory source')
			}
		}
		origin := if p.origin.len > 0 { p.origin } else { s.source_name }
		items << new_entry(p.key, p.raw_value, origin, .memory)
	}
	return RawEntries{
		items: items
	}
}

fn oracle_read_env(s EnvSource) !RawEntries {
	for i in 0 .. s.mappings.len {
		m := s.mappings[i]
		if m.env_name.len == 0 || has_control_bytes(m.env_name) || m.config_key.len == 0
			|| has_control_bytes(m.config_key) {
			return errors.new_literal(err_parse_failed, .invalid_input, 'invalid env mapping')
		}
		for j in 0 .. i {
			prev := s.mappings[j]
			if prev.env_name == m.env_name || prev.config_key == m.config_key {
				return errors.new_literal(err_ambiguous_key, .conflict, 'duplicate env mapping')
			}
		}
	}
	if !s.use_os_env {
		for i in 0 .. s.override_vals.len {
			ov := s.override_vals[i]
			if ov.env_name.len == 0 || has_control_bytes(ov.env_name) {
				return errors.new_literal(err_parse_failed, .invalid_input, 'invalid env override name')
			}
			for j in 0 .. i {
				if s.override_vals[j].env_name == ov.env_name {
					return errors.new_literal(err_ambiguous_key, .conflict, 'duplicate env override')
				}
			}
		}
	}
	mut items := []Entry{cap: s.mappings.len}
	for i in 0 .. s.mappings.len {
		m := s.mappings[i]
		if !s.use_os_env {
			for j in 0 .. s.override_vals.len {
				if s.override_vals[j].env_name == m.env_name {
					items << new_entry(m.config_key, s.override_vals[j].value, s.source_name,
						.env)
					break
				}
			}
		}
	}
	return RawEntries{
		items: items
	}
}

fn oracle_read_args(s ArgsSource) !RawEntries {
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
		for j in 0 .. items.len {
			if slice_eq_str(arg, 2, eq_idx, items[j].k) {
				destroy_entries(mut items)
				return errors.new_literal(err_ambiguous_key, .conflict, 'duplicate key in args source')
			}
		}
		items << Entry{
			k:   alloc_sub_string(arg, 2, eq_idx)
			val: alloc_sub_string(arg, eq_idx + 1, arg.len)
			org: own_str(s.source_name)
			knd: .args
		}
	}
	return RawEntries{
		items: items
	}
}

fn oracle_parse_file_lines(content string, path string, max_entries int, mut items []Entry, section_ptr &string) ! {
	mut sec_ref := unsafe { section_ptr }
	mut pos := 0
	for pos < content.len {
		mut line_end := pos
		for line_end < content.len && content[line_end] != `\n` {
			line_end++
		}
		next_pos := if line_end < content.len { line_end + 1 } else { line_end }
		if line_end > pos && content[line_end - 1] == `\r` {
			line_end--
		}
		mut p := skip_hws(content, pos, line_end)
		if p >= line_end || content[p] == `#` {
			pos = next_pos
			continue
		}
		if content[p] == `[` {
			mut close_idx := -1
			for q := p + 1; q < line_end; q++ {
				if content[q] == `]` {
					close_idx = q
					break
				}
				if content[q] == `#` {
					break
				}
			}
			if close_idx < 0 {
				return errors.new_literal(err_parse_failed, .invalid_input, 'unterminated section header')
			}
			sec_start := skip_hws(content, p + 1, close_idx)
			sec_end := trim_right_hws(content, sec_start, close_idx)
			if *sec_ref != '' {
				unsafe { (*sec_ref).free() }
			}
			unsafe {
				*sec_ref = alloc_sub_string(content, sec_start, sec_end)
			}
			pos = next_pos
			continue
		}
		k_start := p
		for p < line_end && content[p] != ` ` && content[p] != `\t` && content[p] != `=` {
			p++
		}
		k_end := p
		p = skip_hws(content, p, line_end)
		if p >= line_end || content[p] != `=` {
			return errors.new_literal(err_parse_failed, .invalid_input, 'expected = after config key')
		}
		p = skip_hws(content, p + 1, line_end)
		if items.len >= max_entries {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'config entry count exceeds max_entries')
		}
		// Independent O(N^2) linear duplicate check without KeyIndex or FNV-1a.
		for j in 0 .. items.len {
			if slice_eq_section_key(content, *sec_ref, k_start, k_end, items[j].k) {
				return errors.new_literal(err_ambiguous_key, .conflict, 'duplicate key in config file')
			}
		}
		mut v_end := p
		for v_end < line_end && content[v_end] != `#` {
			v_end++
		}
		v_end = trim_right_hws(content, p, v_end)
		items << Entry{
			k:   alloc_joined_key(*sec_ref, content, k_start, k_end)
			val: alloc_sub_string(content, p, v_end)
			org: own_str(path)
			knd: .file
		}
		pos = next_pos
	}
}

fn oracle_read_file(s FileSource) !RawEntries {
	content := os.read_file(s.path) or {
		errors.destroy_error(err)
		return errors.new_literal(err_missing_source, .not_found, 'config file not found')
	}
	defer {
		if content.len > 0 {
			unsafe { content.free() }
		}
	}
	if content.len > s.max_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'config file exceeds max_bytes')
	}
	mut items := []Entry{cap: s.max_entries}
	mut sec := ''
	oracle_parse_file_lines(content, s.path, s.max_entries, mut items, &sec) or {
		if sec != '' {
			unsafe { sec.free() }
		}
		destroy_entries(mut items)
		return err
	}
	if sec != '' {
		unsafe { sec.free() }
	}
	return RawEntries{
		items: items
	}
}

fn oracle_read_spec(spec SourceSpec) !RawEntries {
	return match spec {
		MemorySource { oracle_read_memory(spec) }
		TextSource { spec.read_all() }
		EnvSource { oracle_read_env(spec) }
		ArgsSource { oracle_read_args(spec) }
		FileSource { oracle_read_file(spec) }
	}
}

fn oracle_merge_raw_into(mut merged []Entry, raw RawEntries, max_entries int) ! {
	for j in 0 .. raw.items.len {
		ev := raw.items[j].view()
		mut found_idx := -1
		for idx in 0 .. merged.len {
			if merged[idx].k == ev.key {
				found_idx = idx
				break
			}
		}
		if found_idx >= 0 {
			mut old := merged[found_idx]
			old.destroy()
			merged[found_idx] = raw.items[j].clone()
		} else {
			if merged.len >= max_entries {
				return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'merged entry count exceeds max_entries')
			}
			merged << raw.items[j].clone()
		}
	}
}

fn oracle_populate_resolved(merged []Entry, schema Schema, mut resolved []ResolvedValue) ! {
	for i in 0 .. schema.fields.len {
		f := schema.fields[i]
		mut e_idx := -1
		for j in 0 .. merged.len {
			if merged[j].k == f.key {
				e_idx = j
				break
			}
		}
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
			if oracle_find_field(schema.fields, e.k) < 0 {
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

fn oracle_load_snapshot(sources []SourceSpec, schema Schema, opts LoadOptions) !Snapshot {
	if sources.len == 0 {
		return errors.new_literal(err_missing_source, .not_found, 'at least one source is required')
	}
	oracle_validate_schema(schema)!
	opts.validate()!
	mut merged := []Entry{cap: opts.max_entries}
	for i in 0 .. sources.len {
		mut raw := oracle_read_spec(sources[i]) or {
			destroy_entries(mut merged)
			return err
		}
		oracle_merge_raw_into(mut merged, raw, opts.max_entries) or {
			raw.destroy()
			destroy_entries(mut merged)
			return err
		}
		raw.destroy()
	}
	if !schema.allow_unknown {
		for i in 0 .. merged.len {
			if oracle_find_field(schema.fields, merged[i].k) < 0 {
				destroy_entries(mut merged)
				return errors.new_literal(err_unknown_key, .invalid_input, 'unknown configuration key')
			}
		}
	}
	mut resolved := []ResolvedValue{cap: merged.len}
	oracle_populate_resolved(merged, schema, mut resolved) or {
		destroy_resolved_values(mut resolved)
		destroy_entries(mut merged)
		return err
	}
	destroy_entries(mut merged)
	for i := 1; i < resolved.len; i++ {
		item := resolved[i]
		mut j := i - 1
		for j >= 0 && resolved[j].key > item.key {
			resolved[j + 1] = resolved[j]
			j--
		}
		resolved[j + 1] = item
	}
	return Snapshot{
		ver:    1
		values: resolved
	}
}

fn oracle_validate_entries_into(entries []EntryView, schema Schema, mut rep validate.Report) ! {
	for i in 0 .. entries.len {
		e := entries[i]
		f_idx := oracle_find_field(schema.fields, e.key)
		if f_idx < 0 {
			if !schema.allow_unknown {
				rep.add(e.key, err_unknown_key, 'unknown configuration key')!
			}
			continue
		}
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
		if !f.required {
			continue
		}
		mut found := false
		for j in 0 .. entries.len {
			if entries[j].key == f.key {
				found = true
				break
			}
		}
		if !found {
			rep.add(f.key, err_missing_key, 'missing required configuration key')!
		}
	}
}

fn oracle_validate_entries(entries []EntryView, schema Schema) !validate.Report {
	oracle_validate_schema(schema)!
	mut rep := validate.new_report(schema.max_violations)!
	oracle_validate_entries_into(entries, schema, mut rep) or {
		if err.code() == validate.err_report_full {
			unsafe { err.free() }
			return rep
		}
		rep.destroy()
		return err
	}
	return rep
}

fn assert_snapshots_equal_oracle(actual Snapshot, expected Snapshot) ! {
	assert actual.version() == expected.version()
	assert actual.len() == expected.len()
	assert actual.equals_values(expected)
	assert expected.equals_values(actual)
	for i in 0 .. expected.values.len {
		k := expected.values[i].key
		assert actual.has(k)
		assert (actual.origin_of(k) or { '' }) == (expected.origin_of(k) or { '' })
		assert (actual.source_kind_of(k) or { SourceKind.memory }) == (expected.source_kind_of(k) or {
			SourceKind.memory
		})
	}
	act_red := actual.format_redacted('[MASKED]')!
	defer {
		if act_red.len > 0 {
			unsafe { act_red.free() }
		}
	}
	exp_red := expected.format_redacted('[MASKED]')!
	defer {
		if exp_red.len > 0 {
			unsafe { exp_red.free() }
		}
	}
	assert act_red == exp_red
}

fn alloc_law_prefixed_num(prefix string, idx int) string {
	mut num_buf := [32]u8{}
	n_len := format_i64_buf(i64(idx), mut num_buf)
	total := prefix.len + n_len
	unsafe {
		mut p := malloc_noscan(total + 1)
		if prefix != '' {
			vmemcpy(p, prefix.str, prefix.len)
		}
		vmemcpy(p + prefix.len, &num_buf[0], n_len)
		p[total] = 0
		return tos(p, total)
	}
}

fn alloc_law_cli_arg(key string, val string) string {
	total := 2 + key.len + 1 + val.len
	unsafe {
		mut p := malloc_noscan(total + 1)
		p[0] = `-`
		p[1] = `-`
		if key != '' {
			vmemcpy(p + 2, key.str, key.len)
		}
		p[2 + key.len] = `=`
		if val != '' {
			vmemcpy(p + 3 + key.len, val.str, val.len)
		}
		p[total] = 0
		return tos(p, total)
	}
}

fn free_law_strings(mut xs []string) {
	for i in 0 .. xs.len {
		if xs[i].len > 0 {
			unsafe { xs[i].free() }
		}
	}
	if xs.cap > 0 {
		unsafe { (&array(&xs)).free() }
	}
	xs = []string{}
}

fn make_law_sep_temp_path(tag string) string {
	tmp := os.temp_dir()
	pid := os.getpid()
	mut base_len := tmp.len
	if base_len > 1 && (tmp[base_len - 1] == `/` || tmp[base_len - 1] == `\\`) {
		base_len--
	}
	sep := os.path_separator
	mid := 'types_law_'
	ext := '.cfg'
	mut pid_buf := [32]u8{}
	pid_len := format_i64_buf(i64(pid), mut pid_buf)
	total := base_len + sep.len + mid.len + tag.len + 1 + pid_len + ext.len
	unsafe {
		mut p := malloc_noscan(total + 1)
		mut wp := 0
		if base_len > 0 {
			vmemcpy(p + wp, tmp.str, base_len)
			wp += base_len
		}
		vmemcpy(p + wp, sep.str, sep.len)
		wp += sep.len
		vmemcpy(p + wp, mid.str, mid.len)
		wp += mid.len
		if tag != '' {
			vmemcpy(p + wp, tag.str, tag.len)
			wp += tag.len
		}
		p[wp] = `_`
		wp++
		vmemcpy(p + wp, &pid_buf[0], pid_len)
		wp += pid_len
		vmemcpy(p + wp, ext.str, ext.len)
		wp += ext.len
		p[wp] = 0
		if tmp.len > 0 {
			tmp.free()
		}
		return tos(p, total)
	}
}

fn test_law_differential_oracle_multi_source_and_redaction() {
	mut rng := LawRng{
		state: u64(0xd1b54a32d192ed03)
	}
	n_keys := 72
	mut keys := []string{cap: n_keys}
	mut env_names := []string{cap: n_keys}
	mut vals_a := []string{cap: n_keys}
	mut vals_b := []string{cap: n_keys}
	mut vals_c := []string{cap: n_keys}
	mut cli_args_all := []string{cap: n_keys}
	defer {
		free_law_strings(mut keys)
		free_law_strings(mut env_names)
		free_law_strings(mut vals_a)
		free_law_strings(mut vals_b)
		free_law_strings(mut vals_c)
		free_law_strings(mut cli_args_all)
	}
	for i in 0 .. n_keys {
		// Deterministic unsorted key pool covering >64 keys (multiple merge-sort & rehash passes).
		id := (i * 37 + 13) % n_keys
		k := if id % 4 == 0 {
			alloc_law_prefixed_num('sec.k_', id)
		} else {
			alloc_law_prefixed_num('app.k_', id)
		}
		en := alloc_law_prefixed_num('ENV_K_', id)
		keys << k
		env_names << en
		if id % 3 == 0 {
			vals_a << alloc_law_prefixed_num('', id + 10)
			vals_b << alloc_law_prefixed_num('', id + 200)
			vals_c << alloc_law_prefixed_num('', id + 500)
		} else if id % 3 == 1 {
			vals_a << alloc_law_prefixed_num('sec_a_', id)
			vals_b << alloc_law_prefixed_num('sec_b_', id)
			vals_c << alloc_law_prefixed_num('sec_c_', id)
		} else {
			vals_a << own_str(if id % 2 == 0 { 'true' } else { 'false' })
			vals_b << own_str(if id % 2 == 0 { 'false' } else { 'true' })
			vals_c << own_str('true')
		}
		cli_args_all << alloc_law_cli_arg(keys[i], vals_c[i])
	}

	// Build schema over first 60 keys; last 12 keys exercise unknown-key behavior.
	declared := 60
	mut fields := []FieldSpec{cap: declared}
	defer {
		unsafe { fields.free() }
	}
	for i in 0 .. declared {
		id := (i * 37 + 13) % n_keys
		if id % 3 == 0 {
			fields << int_range_field(keys[i], 0, 2000, i < 20)
		} else if id % 3 == 1 {
			if i % 2 == 0 {
				fields << secret_string_field(keys[i], i < 20)
			} else {
				fields << string_field(keys[i], i < 20, true)
			}
		} else {
			fields << bool_field(keys[i], i < 20)
		}
	}

	// Write a FileSource with both flat keys and [sec] section headers.
	path := make_law_sep_temp_path('diff_oracle')
	defer {
		os.rm(path) or { errors.destroy_error(err) }
		unsafe { path.free() }
	}
	mut file_payload := []u8{cap: 4096}
	defer {
		unsafe { file_payload.free() }
	}
	// Put first 24 declared keys into file: flat app.* first, then [sec] section for sec.*.
	for i in 0 .. 24 {
		k := keys[i]
		v := vals_a[i]
		if k.starts_with('app.') {
			for b in 0 .. k.len {
				file_payload << k[b]
			}
			file_payload << u8(`=`)
			for b in 0 .. v.len {
				file_payload << v[b]
			}
			file_payload << u8(`\n`)
		}
	}
	sec_hdr := '[sec]\n'
	for b in 0 .. sec_hdr.len {
		file_payload << sec_hdr[b]
	}
	for i in 0 .. 24 {
		k := keys[i]
		v := vals_a[i]
		if k.starts_with('sec.') {
			for b in 4 .. k.len {
				file_payload << k[b]
			}
			file_payload << u8(`=`)
			for b in 0 .. v.len {
				file_payload << v[b]
			}
			file_payload << u8(`\n`)
		}
	}
	file_str := unsafe { tos(file_payload.data, file_payload.len) }
	os.write_file(path, file_str)!

	allow_unk_cases := [false, true]
	defer {
		unsafe { allow_unk_cases.free() }
	}
	for allow_unk in allow_unk_cases {
		schema := Schema{
			fields:         fields
			allow_unknown:  allow_unk
			max_violations: 32
		}
		limit := if allow_unk { n_keys } else { declared }
		for _ in 0 .. 6 {
			mut mem_pairs := []EntryView{cap: limit}
			mut env_maps := []EnvMapping{cap: limit}
			mut env_ovs := []EnvPair{cap: limit}
			mut cli_args := []string{cap: limit}
			for i in 0 .. limit {
				// Guarantee required keys (i < 20) appear in at least one source.
				if i < 20 || rng.next_int(3) != 0 {
					mem_pairs << EntryView{
						key:       keys[i]
						raw_value: vals_a[i]
						origin:    'mem'
						kind:      .memory
					}
				}
				if rng.next_int(2) == 1 {
					env_maps << EnvMapping{
						env_name:   env_names[i]
						config_key: keys[i]
					}
					env_ovs << EnvPair{
						env_name: env_names[i]
						value:    vals_b[i]
					}
				}
				if rng.next_int(3) == 1 {
					cli_args << cli_args_all[i]
				}
			}
			specs := [
				SourceSpec(MemorySource{
					source_name: 'mem'
					pairs:       mem_pairs
				}),
				SourceSpec(FileSource{
					path:        path
					max_bytes:   8192
					max_entries: n_keys
				}),
				SourceSpec(EnvSource{
					source_name:   'env'
					mappings:      env_maps
					override_vals: env_ovs
					use_os_env:    false
				}),
				SourceSpec(ArgsSource{
					source_name: 'cli'
					args:        cli_args
				}),
			]
			opts := LoadOptions{
				max_entries: n_keys
			}
			mut actual := load_snapshot(specs, schema, opts)!
			mut expected := oracle_load_snapshot(specs, schema, opts)!
			assert_snapshots_equal_oracle(actual, expected)!
			actual.destroy()
			expected.destroy()

			// Also verify load_from_sources parity on the same multi-source inputs.
			mem_s := &MemorySource{
				source_name: 'mem'
				pairs:       mem_pairs
			}
			env_s := &EnvSource{
				source_name:   'env'
				mappings:      env_maps
				override_vals: env_ovs
				use_os_env:    false
			}
			args_s := &ArgsSource{
				source_name: 'cli'
				args:        cli_args
			}
			iface_sources := [Source(mem_s), Source(env_s), Source(args_s)]
			iface_specs := [specs[0], specs[2], specs[3]]
			mut actual_if := load_from_sources(iface_sources, schema, opts)!
			mut expected_if := oracle_load_snapshot(iface_specs, schema, opts)!
			assert_snapshots_equal_oracle(actual_if, expected_if)!
			actual_if.destroy()
			expected_if.destroy()

			unsafe {
				iface_sources.free()
				iface_specs.free()
				free(mem_s)
				free(env_s)
				free(args_s)
				specs.free()
				mem_pairs.free()
				env_maps.free()
				env_ovs.free()
				(&array(&cli_args)).free()
			}
		}
	}
}

fn assert_same_load_error(specs []SourceSpec, schema Schema, opts LoadOptions, want_code int) {
	mut act_code := 0
	mut act_msg := ''
	if mut s := load_snapshot(specs, schema, opts) {
		s.destroy()
		assert false
	} else {
		act_code = err.code()
		act_msg = own_str(err.msg())
		errors.destroy_error(err)
	}
	defer {
		if act_msg.len > 0 {
			unsafe { act_msg.free() }
		}
	}
	mut exp_code := 0
	mut exp_msg := ''
	if mut s := oracle_load_snapshot(specs, schema, opts) {
		s.destroy()
		assert false
	} else {
		exp_code = err.code()
		exp_msg = own_str(err.msg())
		errors.destroy_error(err)
	}
	defer {
		if exp_msg.len > 0 {
			unsafe { exp_msg.free() }
		}
	}
	assert act_code == want_code
	assert act_code == exp_code
	assert act_msg == exp_msg
}

fn test_law_differential_oracle_errors_limits_and_validate_entries() {
	n := 40
	mut keys := []string{cap: n}
	mut vals := []string{cap: n}
	mut args_ok := []string{cap: n}
	defer {
		free_law_strings(mut keys)
		free_law_strings(mut vals)
		free_law_strings(mut args_ok)
	}
	for i in 0 .. n {
		keys << alloc_law_prefixed_num('k_', i)
		vals << alloc_law_prefixed_num('', i + 1)
		args_ok << alloc_law_cli_arg(keys[i], vals[i])
	}
	mut fields := []FieldSpec{cap: n}
	defer {
		unsafe { fields.free() }
	}
	for i in 0 .. n {
		fields << int_range_field(keys[i], 1, 100, i < 5)
	}
	schema := Schema{
		fields:         fields
		allow_unknown:  false
		max_violations: 16
	}

	// 1. Exact max_entries boundary: 100% overlap at max_entries succeeds; +1 distinct key fails 7011.
	mut pairs_a := []EntryView{cap: 20}
	mut pairs_b := []EntryView{cap: 21}
	defer {
		unsafe {
			pairs_a.free()
			pairs_b.free()
		}
	}
	for i in 0 .. 20 {
		pairs_a << EntryView{
			key:       keys[i]
			raw_value: vals[i]
			origin:    'a'
		}
		pairs_b << EntryView{
			key:       keys[i]
			raw_value: vals[i + 1]
			origin:    'b'
		}
	}
	exact_specs := [
		SourceSpec(MemorySource{
			source_name: 'a'
			pairs:       pairs_a
		}),
		SourceSpec(MemorySource{
			source_name: 'b'
			pairs:       pairs_b
		}),
	]
	defer {
		unsafe { exact_specs.free() }
	}
	mut act_exact := load_snapshot(exact_specs, schema, LoadOptions{ max_entries: 20 })!
	mut exp_exact := oracle_load_snapshot(exact_specs, schema, LoadOptions{ max_entries: 20 })!
	assert_snapshots_equal_oracle(act_exact, exp_exact)!
	act_exact.destroy()
	exp_exact.destroy()

	pairs_b << EntryView{
		key:       keys[20]
		raw_value: vals[20]
		origin:    'b'
	}
	over_specs := [
		SourceSpec(MemorySource{
			source_name: 'a'
			pairs:       pairs_a
		}),
		SourceSpec(MemorySource{
			source_name: 'b'
			pairs:       pairs_b
		}),
	]
	defer {
		unsafe { over_specs.free() }
	}
	assert_same_load_error(over_specs, schema, LoadOptions{ max_entries: 20 }, err_limit_exceeded)

	// 2. Duplicate in ArgsSource (>32 entries) -> err_ambiguous_key (7006)
	mut dup_args := []string{cap: 36}
	for i in 0 .. 35 {
		dup_args << args_ok[i]
	}
	dup_args << args_ok[7]
	dup_args_specs := [
		SourceSpec(ArgsSource{
			source_name: 'cli'
			args:        dup_args
		}),
	]
	assert_same_load_error(dup_args_specs, schema, LoadOptions{ max_entries: n }, err_ambiguous_key)
	unsafe {
		dup_args_specs.free()
		(&array(&dup_args)).free()
	}

	// 3. Duplicate in EnvSource mappings (config_key AND env_name) and overrides (>32 entries) -> 7006.
	mut dup_maps := []EnvMapping{cap: 36}
	mut env_names := []string{cap: 36}
	defer {
		free_law_strings(mut env_names)
		unsafe { dup_maps.free() }
	}
	for i in 0 .. 35 {
		env_names << alloc_law_prefixed_num('E_', i)
		dup_maps << EnvMapping{
			env_name:   env_names[i]
			config_key: keys[i]
		}
	}
	dup_maps << EnvMapping{
		env_name:   'E_EXTRA'
		config_key: keys[12]
	}
	dup_env_specs := [
		SourceSpec(EnvSource{
			source_name: 'env'
			mappings:    dup_maps
			use_os_env:  false
		}),
	]
	assert_same_load_error(dup_env_specs, schema, LoadOptions{ max_entries: n }, err_ambiguous_key)
	unsafe { dup_env_specs.free() }

	// Duplicate env_name in EnvSource mappings (>32 entries) -> 7006.
	dup_maps[35] = EnvMapping{
		env_name:   env_names[9]
		config_key: keys[35]
	}
	dup_env_name_specs := [
		SourceSpec(EnvSource{
			source_name: 'env'
			mappings:    dup_maps
			use_os_env:  false
		}),
	]
	assert_same_load_error(dup_env_name_specs, schema, LoadOptions{ max_entries: n },
		err_ambiguous_key)
	unsafe { dup_env_name_specs.free() }

	// Duplicate env_name in EnvSource override_vals (>32 entries) -> 7006.
	dup_maps[35] = EnvMapping{
		env_name:   'E_UNIQUE_35'
		config_key: keys[35]
	}
	mut dup_ovs := []EnvPair{cap: 36}
	defer {
		unsafe { dup_ovs.free() }
	}
	for i in 0 .. 35 {
		dup_ovs << EnvPair{
			env_name: env_names[i]
			value:    vals[i]
		}
	}
	dup_ovs << EnvPair{
		env_name: env_names[14]
		value:    '9'
	}
	dup_ov_specs := [
		SourceSpec(EnvSource{
			source_name:   'env'
			mappings:      dup_maps
			override_vals: dup_ovs
			use_os_env:    false
		}),
	]
	assert_same_load_error(dup_ov_specs, schema, LoadOptions{ max_entries: n }, err_ambiguous_key)
	unsafe { dup_ov_specs.free() }

	// 4. Duplicate key in Schema (>32 fields) -> err_invalid_schema (7009)
	mut dup_fields := []FieldSpec{cap: n + 1}
	for i in 0 .. n {
		dup_fields << fields[i]
	}
	dup_fields << int_field(keys[19], false)
	dup_schema := Schema{
		fields:         dup_fields
		max_violations: 8
	}
	assert_same_load_error(exact_specs, dup_schema, LoadOptions{ max_entries: n }, err_invalid_schema)
	unsafe { dup_fields.free() }

	// 5. Unknown key, missing required key, type mismatch, and bounds violation parity.
	mut bad_val_pairs := []EntryView{cap: 6}
	for i in 0 .. 5 {
		bad_val_pairs << EntryView{
			key:       keys[i]
			raw_value: if i == 3 { '9999' } else { vals[i] }
		}
	}
	bad_bound_specs := [
		SourceSpec(MemorySource{
			source_name: 'm'
			pairs:       bad_val_pairs
		}),
	]
	assert_same_load_error(bad_bound_specs, schema, LoadOptions{ max_entries: n }, err_validation_failed)
	unsafe {
		bad_bound_specs.free()
		bad_val_pairs.free()
	}

	// 6. FileSource (>32 keys across flat + [sec] section): both duplicate orders vs independent oracle.
	f_path := make_law_sep_temp_path('file_dup36')
	defer {
		os.rm(f_path) or { errors.destroy_error(err) }
		unsafe { f_path.free() }
	}
	mut f_buf := []u8{cap: 2048}
	defer {
		unsafe { f_buf.free() }
	}
	f_sec_hdr := '[sec]\n'
	for i in 0 .. 34 {
		fk := keys[i]
		fv := vals[i]
		for b in 0 .. fk.len {
			f_buf << fk[b]
		}
		f_buf << u8(`=`)
		for b in 0 .. fv.len {
			f_buf << fv[b]
		}
		f_buf << u8(`\n`)
	}
	f_flat_sec := 'sec.dup_key=10\n'
	for b in 0 .. f_flat_sec.len {
		f_buf << f_flat_sec[b]
	}
	for b in 0 .. f_sec_hdr.len {
		f_buf << f_sec_hdr[b]
	}
	f_ok_line := 'other_key=11\n'
	for b in 0 .. f_ok_line.len {
		f_buf << f_ok_line[b]
	}
	os.write_file(f_path, unsafe { tos(f_buf.data, f_buf.len) })!
	fs_check := FileSource{
		path:        f_path
		max_bytes:   4096
		max_entries: 64
	}
	mut ok_file_raw := fs_check.read_all()!
	mut exp_file_raw := oracle_read_file(fs_check)!
	assert ok_file_raw.len() == 36
	assert ok_file_raw.len() == exp_file_raw.len()
	for idx in 0 .. exp_file_raw.len() {
		av := ok_file_raw.at(idx) or {
			assert false
			return
		}
		ev := exp_file_raw.at(idx) or {
			assert false
			return
		}
		assert av.key == ev.key && av.raw_value == ev.raw_value
	}
	ok_file_raw.destroy()
	exp_file_raw.destroy()

	// Flat `sec.dup_key` followed by `[sec]\ndup_key` -> 7006.
	f_dup_line := 'dup_key=12\n'
	for b in 0 .. f_dup_line.len {
		f_buf << f_dup_line[b]
	}
	os.write_file(f_path, unsafe { tos(f_buf.data, f_buf.len) })!
	dup_file_specs := [SourceSpec(fs_check)]
	assert_same_load_error(dup_file_specs, Schema{ allow_unknown: true, max_violations: 8 },
		LoadOptions{ max_entries: 64 }, err_ambiguous_key)

	// Reverse order: `[sec]\ndup_rev=1`, section switch `[other]\nx=2`, back to `[sec]\ndup_rev=3` -> 7006.
	os.write_file(f_path, '[sec]\ndup_rev = 1\n[other]\nx = 2\n[sec]\ndup_rev = 3\n')!
	assert_same_load_error(dup_file_specs, Schema{ allow_unknown: true, max_violations: 8 },
		LoadOptions{ max_entries: 64 }, err_ambiguous_key)
	unsafe { dup_file_specs.free() }

	// 7. validate_entries differential parity: str, int, bool (valid + invalid), repeated keys, allow_unknown, empty schema.
	mix_fields := [
		string_field('s_req', true, true),
		int_range_field('i_req', 1, 100, true),
		bool_field('b_req', true),
		bool_field('b_opt', false),
		string_field('s_missing', true, true),
	]
	defer {
		unsafe { mix_fields.free() }
	}
	mut val_entries := []EntryView{cap: 10}
	defer {
		unsafe { val_entries.free() }
	}
	val_entries << EntryView{
		key:       's_req'
		raw_value: ''
	}
	val_entries << EntryView{
		key:       's_req'
		raw_value: 'ok'
	}
	val_entries << EntryView{
		key:       'i_req'
		raw_value: 'not-an-int'
	}
	val_entries << EntryView{
		key:       'i_req'
		raw_value: '500'
	}
	val_entries << EntryView{
		key:       'b_req'
		raw_value: 'maybe'
	}
	val_entries << EntryView{
		key:       'b_opt'
		raw_value: 'true'
	}
	val_entries << EntryView{
		key:       'unknown_extra'
		raw_value: 'x'
	}
	cap_cases := [2, 16]
	allow_cases := [false, true]
	defer {
		unsafe {
			cap_cases.free()
			allow_cases.free()
		}
	}
	for allow_u in allow_cases {
		for cap_v in cap_cases {
			v_schema := Schema{
				fields:         mix_fields
				allow_unknown:  allow_u
				max_violations: cap_v
			}
			assert_validate_entries_matches_oracle(val_entries, v_schema)!
		}
	}
	// Empty schema with allow_unknown false and true.
	for allow_u in allow_cases {
		empty_schema := Schema{
			fields:         []FieldSpec{}
			allow_unknown:  allow_u
			max_violations: 8
		}
		assert_validate_entries_matches_oracle(val_entries, empty_schema)!
	}

	// 8. Watcher differential coverage (exercises load_snapshot_from_owned across >32 keys + reload).
	w_path := make_law_sep_temp_path('watcher_diff')
	defer {
		os.rm(w_path) or { errors.destroy_error(err) }
		unsafe { w_path.free() }
	}
	os.write_file(w_path, 'k_0 = 42\nk_1 = 43\n')!
	w_specs := [
		SourceSpec(MemorySource{
			source_name: 'mem'
			pairs:       pairs_a
		}),
		SourceSpec(FileSource{
			path:        w_path
			max_bytes:   4096
			max_entries: n
		}),
	]
	defer {
		unsafe { w_specs.free() }
	}
	mut w := open_watcher(w_specs, schema, LoadOptions{ max_entries: n })!
	defer {
		w.destroy()
	}
	mut w_snap1 := w.snapshot()!
	mut w_exp1 := oracle_load_snapshot(w_specs, schema, LoadOptions{ max_entries: n })!
	assert_snapshots_equal_oracle(w_snap1, w_exp1)!
	w_snap1.destroy()
	w_exp1.destroy()

	os.write_file(w_path, 'k_0 = 88\nk_1 = 89\n')!
	mut bg := context.background()
	defer {
		bg.destroy()
	}
	mut w_snap2 := w.reload(&bg)!
	mut w_exp2 := oracle_load_snapshot(w_specs, schema, LoadOptions{ max_entries: n })!
	assert w_snap2.version() == 2
	assert w_snap2.equals_values(w_exp2)
	assert (w_snap2.origin_of('k_0') or { '' }) == (w_exp2.origin_of('k_0') or { '' })
	w_snap2.destroy()
	w_exp2.destroy()
}

fn assert_validate_entries_matches_oracle(entries []EntryView, schema Schema) ! {
	mut act_rep := validate_entries(entries, schema)!
	defer {
		act_rep.destroy()
	}
	mut exp_rep := oracle_validate_entries(entries, schema)!
	defer {
		exp_rep.destroy()
	}
	assert act_rep.len() == exp_rep.len()
	assert act_rep.is_truncated() == exp_rep.is_truncated()
	for idx in 0 .. exp_rep.len() {
		av := act_rep.at(idx) or {
			assert false
			return
		}
		ev := exp_rep.at(idx) or {
			assert false
			return
		}
		assert av.path == ev.path
		assert av.code == ev.code
		assert av.message == ev.message
	}
}

struct OracleDiffItem {
	key       string
	kind      DiffKind
	old_type  ValueType
	new_type  ValueType
	old_value string
	new_value string
	sensitive bool
}

fn oracle_format_resolved_val(rv ResolvedValue) string {
	match rv.value_type {
		.str_val {
			return own_str(rv.str_val)
		}
		.int_val {
			mut nb := [32]u8{}
			n := format_i64_buf(rv.int_val, mut nb)
			unsafe {
				mut p := malloc_noscan(n + 1)
				vmemcpy(p, &nb[0], n)
				p[n] = 0
				return tos(p, n)
			}
		}
		.u64_val {
			mut nb := [32]u8{}
			n := format_u64_buf(rv.u64_val, mut nb)
			unsafe {
				mut p := malloc_noscan(n + 1)
				vmemcpy(p, &nb[0], n)
				p[n] = 0
				return tos(p, n)
			}
		}
		.bool_val {
			return own_str(if rv.bool_val { 'true' } else { 'false' })
		}
		.unset {
			return ''
		}
	}
}

fn free_oracle_diff_items(mut items []OracleDiffItem) {
	for i := 0; i < items.len; i++ {
		if items[i].key.len > 0 {
			unsafe { items[i].key.free() }
		}
		if items[i].old_value.len > 0 {
			unsafe { items[i].old_value.free() }
		}
		if items[i].new_value.len > 0 {
			unsafe { items[i].new_value.free() }
		}
	}
	if items.cap > 0 {
		unsafe { items.free() }
	}
}

// Independent O(|A| * |B|) nested-loop + insertion-sort reference oracle for diff_snapshots.
fn oracle_diff_snapshots_nested(a Snapshot, b Snapshot, repl string) []OracleDiffItem {
	mut out := []OracleDiffItem{cap: a.values.len + b.values.len}
	for i := 0; i < a.values.len; i++ {
		ra := a.values[i]
		mut found := -1
		for j := 0; j < b.values.len; j++ {
			if b.values[j].key == ra.key {
				found = j
				break
			}
		}
		if found < 0 {
			out << OracleDiffItem{
				key:       own_str(ra.key)
				kind:      .removed
				old_type:  ra.value_type
				new_type:  .unset
				old_value: if ra.sensitive { own_str(repl) } else { oracle_format_resolved_val(ra) }
				new_value: ''
				sensitive: ra.sensitive
			}
		} else {
			rb := b.values[found]
			same := ra.value_type == rb.value_type && match ra.value_type {
				.str_val { ra.str_val == rb.str_val }
				.int_val { ra.int_val == rb.int_val }
				.u64_val { ra.u64_val == rb.u64_val }
				.bool_val { ra.bool_val == rb.bool_val }
				.unset { true }
			}
			if !same {
				sens := ra.sensitive || rb.sensitive
				out << OracleDiffItem{
					key:       own_str(ra.key)
					kind:      .changed
					old_type:  ra.value_type
					new_type:  rb.value_type
					old_value: if sens { own_str(repl) } else { oracle_format_resolved_val(ra) }
					new_value: if sens { own_str(repl) } else { oracle_format_resolved_val(rb) }
					sensitive: sens
				}
			}
		}
	}
	for j := 0; j < b.values.len; j++ {
		rb := b.values[j]
		mut found := false
		for i := 0; i < a.values.len; i++ {
			if a.values[i].key == rb.key {
				found = true
				break
			}
		}
		if !found {
			out << OracleDiffItem{
				key:       own_str(rb.key)
				kind:      .added
				old_type:  .unset
				new_type:  rb.value_type
				old_value: ''
				new_value: if rb.sensitive { own_str(repl) } else { oracle_format_resolved_val(rb) }
				sensitive: rb.sensitive
			}
		}
	}
	// Insertion sort by key ascending.
	for i := 1; i < out.len; i++ {
		item := out[i]
		mut k := i - 1
		for k >= 0 && out[k].key > item.key {
			out[k + 1] = out[k]
			k--
		}
		out[k + 1] = item
	}
	return out
}

fn oracle_format_diff_items(items []OracleDiffItem) string {
	if items.len == 0 {
		return ''
	}
	mut total := 0
	for i := 0; i < items.len; i++ {
		if i > 0 {
			total++
		}
		it := items[i]
		total += 2 + it.key.len + 1
		match it.kind {
			.added { total += it.new_value.len }
			.removed { total += it.old_value.len }
			.changed { total += it.old_value.len + 4 + it.new_value.len }
			.unset {}
		}
	}
	unsafe {
		mut out := malloc_noscan(total + 1)
		mut pos := 0
		for i := 0; i < items.len; i++ {
			if i > 0 {
				out[pos] = `\n`
				pos++
			}
			it := items[i]
			out[pos] = match it.kind {
				.added { `+` }
				.removed { `-` }
				.changed { `~` }
				.unset { `?` }
			}
			pos++
			out[pos] = ` `
			pos++
			if it.key.len > 0 {
				vmemcpy(out + pos, it.key.str, it.key.len)
				pos += it.key.len
			}
			out[pos] = `=`
			pos++
			match it.kind {
				.added {
					if it.new_value.len > 0 {
						vmemcpy(out + pos, it.new_value.str, it.new_value.len)
						pos += it.new_value.len
					}
				}
				.removed {
					if it.old_value.len > 0 {
						vmemcpy(out + pos, it.old_value.str, it.old_value.len)
						pos += it.old_value.len
					}
				}
				.changed {
					if it.old_value.len > 0 {
						vmemcpy(out + pos, it.old_value.str, it.old_value.len)
						pos += it.old_value.len
					}
					vmemcpy(out + pos, c' -> ', 4)
					pos += 4
					if it.new_value.len > 0 {
						vmemcpy(out + pos, it.new_value.str, it.new_value.len)
						pos += it.new_value.len
					}
				}
				.unset {}
			}
		}
		out[total] = 0
		return tos(out, total)
	}
}

fn test_law_diff_snapshots_differential_oracle() {
	mut rng := LawRng{
		state: u64(0x9e3779b97f4a7c15) ^ u64(0xACE0_0003)
	}
	pool_n := 96
	mut keys := []string{cap: pool_n}
	mut str_a := []string{cap: pool_n}
	mut str_b := []string{cap: pool_n}
	mut int_a := []string{cap: pool_n}
	mut int_b := []string{cap: pool_n}
	defer {
		free_law_strings(mut keys)
		free_law_strings(mut str_a)
		free_law_strings(mut str_b)
		free_law_strings(mut int_a)
		free_law_strings(mut int_b)
	}
	// Mix fixed-width, prefix/variable-length, and high-bit UTF-8 keys to exercise cmp_str tiebreaks.
	for i := 0; i < pool_n; i++ {
		if i % 6 == 0 {
			keys << alloc_law_prefixed_num('k', i)
		} else if i % 6 == 1 {
			keys << alloc_law_prefixed_num('k.', i)
		} else if i % 6 == 2 {
			keys << alloc_law_prefixed_num('k_', i)
		} else if i % 6 == 3 {
			keys << alloc_law_prefixed_num('é_', i)
		} else {
			keys << alloc_law_prefixed_num('dk_', 1000 + i)
		}
		str_a << alloc_law_prefixed_num('SECRET_A_', i)
		str_b << alloc_law_prefixed_num('SECRET_B_', i)
		int_a << alloc_law_prefixed_num('', i - 40)
		int_b << alloc_law_prefixed_num('', i * 3 - 50)
	}

	// Include empty-vs-empty, identical, disjoint, empty-vs-nonempty (both directions), sparse, dense.
	for round := 0; round < 26; round++ {
		mut fields_a := []FieldSpec{cap: pool_n}
		mut fields_b := []FieldSpec{cap: pool_n}
		mut pairs_a := []EntryView{cap: pool_n}
		mut pairs_b := []EntryView{cap: pool_n}
		for i := 0; i < pool_n; i++ {
			kind_a := i % 3
			// Occasionally shift types between A and B on later rounds.
			kind_b := if round >= 18 && rng.next_int(8) == 0 { (i + 1) % 3 } else { kind_a }
			sens_a := rng.next_int(4) == 0
			sens_b := if rng.next_int(6) == 0 { !sens_a } else { sens_a }

			fields_a << FieldSpec{
				key:        keys[i]
				value_type: if kind_a == 0 {
					ValueType.int_val
				} else if kind_a == 1 {
					ValueType.bool_val
				} else {
					ValueType.str_val
				}
				sensitive:  sens_a
			}
			fields_b << FieldSpec{
				key:        keys[i]
				value_type: if kind_b == 0 {
					ValueType.int_val
				} else if kind_b == 1 {
					ValueType.bool_val
				} else {
					ValueType.str_val
				}
				sensitive:  sens_b
			}

			mut in_a := false
			mut in_b := false
			mut same_val := false
			if round == 0 {
				// Both valid empty snapshots (ver == 1, len == 0).
			} else if round == 1 {
				// Identical non-empty snapshots.
				in_a = true
				in_b = true
				same_val = true
			} else if round == 2 {
				// Disjoint snapshots.
				in_a = (i & 1) == 0
				in_b = (i & 1) == 1
			} else if round == 3 {
				// Empty A vs non-empty B (all added).
				in_b = true
			} else if round == 4 {
				// Non-empty A vs empty B (all removed).
				in_a = true
			} else {
				in_a = rng.next_int(3) != 0
				in_b = rng.next_int(3) != 0
				same_val = kind_a == kind_b && rng.next_int(2) == 0
			}

			va := if kind_a == 0 {
				int_a[i]
			} else if kind_a == 1 {
				if (i & 1) == 0 { 'true' } else { 'false' }
			} else {
				str_a[i]
			}
			vb := if same_val {
				va
			} else if kind_b == 0 {
				int_b[i]
			} else if kind_b == 1 {
				if (i & 1) == 0 { 'false' } else { 'true' }
			} else {
				str_b[i]
			}

			if in_a {
				pairs_a << EntryView{
					key:       keys[i]
					raw_value: va
					origin:    'a'
				}
			}
			if in_b {
				pairs_b << EntryView{
					key:       keys[i]
					raw_value: vb
					origin:    'b'
				}
			}
		}

		sa_specs := [
			SourceSpec(MemorySource{
				source_name: 'a'
				pairs:       pairs_a
			}),
		]
		sb_specs := [
			SourceSpec(MemorySource{
				source_name: 'b'
				pairs:       pairs_b
			}),
		]
		mut snap_a := load_snapshot(sa_specs, Schema{
			fields:         fields_a
			max_violations: 8
		}, LoadOptions{ max_entries: pool_n })!
		mut snap_b := load_snapshot(sb_specs, Schema{
			fields:         fields_b
			max_violations: 8
		}, LoadOptions{ max_entries: pool_n })!

		mut repl := own_str('[REDACTED]')
		mut diff := diff_snapshots(&snap_a, &snap_b, DiffOptions{
			redaction_replacement: repl
			max_changes:           pool_n * 2 + 1
		})!
		mut expected := oracle_diff_snapshots_nested(snap_a, snap_b, repl)
		unsafe { repl.free() }

		assert diff.is_empty() == snap_a.equals_values(snap_b)
		assert diff.len() == expected.len
		mut exp_add := 0
		mut exp_rem := 0
		mut exp_chg := 0
		for idx := 0; idx < expected.len; idx++ {
			exp := expected[idx]
			match exp.kind {
				.added { exp_add++ }
				.removed { exp_rem++ }
				.changed { exp_chg++ }
				.unset {}
			}
			act := diff.at(idx) or {
				assert false
				return
			}
			assert act.key == exp.key
			assert act.kind == exp.kind
			assert act.old_type == exp.old_type
			assert act.new_type == exp.new_type
			assert act.old_value == exp.old_value
			assert act.new_value == exp.new_value
			assert act.sensitive == exp.sensitive
			if act.sensitive {
				assert !act.old_value.contains('SECRET_')
				assert !act.new_value.contains('SECRET_')
			}
			found := diff.find(exp.key) or {
				assert false
				return
			}
			assert found.kind == exp.kind && found.old_value == exp.old_value
				&& found.new_value == exp.new_value
		}
		assert diff.added_count() == exp_add
		assert diff.removed_count() == exp_rem
		assert diff.changed_count() == exp_chg

		fmt_out := diff.format_redacted()!
		exp_fmt := oracle_format_diff_items(expected)
		assert fmt_out == exp_fmt
		if fmt_out.len > 0 {
			unsafe { fmt_out.free() }
		}
		if exp_fmt.len > 0 {
			unsafe { exp_fmt.free() }
		}

		free_oracle_diff_items(mut expected)
		diff.destroy()
		snap_a.destroy()
		snap_b.destroy()
		unsafe {
			sa_specs.free()
			sb_specs.free()
			pairs_a.free()
			pairs_b.free()
			fields_a.free()
			fields_b.free()
		}
	}
}
