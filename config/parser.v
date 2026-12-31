module config

import os
import base.errors

// FileSource reads a flat/sectioned key-value file with explicit byte and entry ceilings.
// Grammar: [section] headers, key = "string" | integer | true/false, # comments.
// Rejects missing files (err_missing_source), syntax errors (err_parse_failed),
// duplicate keys (err_ambiguous_key), and oversized inputs (err_limit_exceeded).
pub struct FileSource {
pub:
	path        string
	max_bytes   int
	max_entries int
}

// name returns the configured file path.
pub fn (s FileSource) name() string {
	return s.path
}

// kind returns SourceKind.file.
pub fn (s FileSource) kind() SourceKind {
	return .file
}

fn grow_file_read_buf(mut buf []u8, total int, read_limit int) {
	next_len := if buf.len > read_limit / 2 { read_limit } else { buf.len * 2 }
	mut next_buf := []u8{len: next_len}
	if total > 0 {
		unsafe {
			vmemcpy(next_buf.data, buf.data, total)
		}
	}
	unsafe {
		if buf.cap > 0 {
			buf.free()
		}
		buf = next_buf
	}
}

// read_all opens and strictly parses s.path within max_bytes and max_entries.
pub fn (s FileSource) read_all() !RawEntries {
	if s.path.len == 0 || has_nul_byte(s.path) {
		return errors.new_literal(err_missing_source, .not_found, 'empty config file path')
	}
	// Guard V managed-array byte-size calculation ((max_bytes + 1) + 31 <= max_int).
	max_file_bytes := u64(max_int) - config_array_header_overhead - u64(1)
	if s.max_bytes <= 0 || u64(s.max_bytes) > max_file_bytes || s.max_entries <= 0 {
		return errors.new_literal(err_invalid_schema, .invalid_input, 'file source limits must be valid positive bounds')
	}
	mut f := os.open(s.path) or {
		msg := err.msg()
		unsafe {
			err.free()
			msg.free()
		}
		return errors.new_literal(err_missing_source, .not_found, 'config file not found')
	}
	$if windows {
		if os.is_dir(s.path) {
			f.close()
			return errors.new_literal(err_missing_source, .not_found, 'config path is not a regular file')
		}
	} $else {
		mut st := unsafe { &C.stat(vcalloc(int(sizeof(C.stat)))) }
		if st == unsafe { nil } {
			f.close()
			return errors.new_literal(err_io_failed, .unavailable, 'failed to allocate config file status')
		}
		res := unsafe { C.fstat(f.fd, st) }
		mode := u32(st.st_mode)
		unsafe { free(st) }
		if res != 0 || (mode & u32(C.S_IFMT)) != u32(C.S_IFREG) {
			f.close()
			return errors.new_literal(err_missing_source, .not_found, 'config path is not a regular file')
		}
	}
	read_limit := s.max_bytes + 1
	init_buf_len := if read_limit < 4096 { read_limit } else { 4096 }
	mut buf := []u8{len: init_buf_len}
	mut total := 0
	for total <= s.max_bytes {
		if total == buf.len {
			grow_file_read_buf(mut buf, total, read_limit)
		}
		mut chunk := unsafe { buf[total..] }
		n := f.read(mut chunk) or {
			is_eof := err is os.Eof
			unsafe { err.free() }
			if is_eof {
				break
			}
			f.close()
			unsafe { buf.free() }
			return errors.new_literal(err_io_failed, .unavailable, 'failed to read config file')
		}
		if n == 0 {
			break
		}
		total += n
	}
	f.close()
	if total > s.max_bytes {
		unsafe { buf.free() }
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'config file exceeds max_bytes')
	}
	for i := 0; i < total; i++ {
		if buf[i] == 0 {
			unsafe { buf.free() }
			return errors.new_literal(err_parse_failed, .invalid_input, 'embedded NUL byte in config file')
		}
	}
	content := unsafe { tos(buf.data, total) }
	// Each valid entry requires at least 3 bytes plus newline separators (`k=v\n`),
	// so (total + 1) / 4 is an exact upper bound on parsed entries (0 for empty files).
	max_possible := (total + 1) / 4
	max_alloc := max_entry_slice_cap()
	eff_entries := if s.max_entries < max_alloc { s.max_entries } else { max_alloc }
	bounded_cap := if eff_entries < max_possible { eff_entries } else { max_possible }
	init_cap := if bounded_cap < 64 { bounded_cap } else { 64 }
	// Cap initial hash-index hint so comment-heavy files with large limits never fail
	// upfront; parse_file_lines grows key_idx on actual entry insertion via ensure_entries.
	init_key_hint := if bounded_cap < 65536 { bounded_cap } else { 65536 }
	mut items := []Entry{cap: init_cap}
	res := parse_file_content(content, s.path, .file, s.max_entries, init_key_hint, mut items)
	unsafe { buf.free() }
	res or {
		destroy_entries(mut items)
		return err
	}
	return RawEntries{
		items: items
	}
}

// TextSource parses an in-memory flat/sectioned INI key-value document using the exact same
// grammar and bounds checks as FileSource, without touching the filesystem.
pub struct TextSource {
pub:
	source_name string
	content     string
	max_bytes   int
	max_entries int
}

// name returns the declared in-memory text source name.
pub fn (s TextSource) name() string {
	return s.source_name
}

// kind returns SourceKind.memory.
pub fn (s TextSource) kind() SourceKind {
	return .memory
}

// read_all strictly parses s.content within max_bytes and max_entries.
pub fn (s TextSource) read_all() !RawEntries {
	if s.source_name == '' || has_control_bytes(s.source_name) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid text source name')
	}
	max_text_bytes := u64(max_int) - config_array_header_overhead - u64(1)
	if s.max_bytes <= 0 || u64(s.max_bytes) > max_text_bytes || s.max_entries <= 0 {
		return errors.new_literal(err_invalid_schema, .invalid_input, 'text source limits must be valid positive bounds')
	}
	if s.content.len > s.max_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'config text exceeds max_bytes')
	}
	if has_nul_byte(s.content) {
		return errors.new_literal(err_parse_failed, .invalid_input, 'embedded NUL byte in config text')
	}
	max_possible := (s.content.len + 1) / 4
	max_alloc := max_entry_slice_cap()
	eff_entries := if s.max_entries < max_alloc { s.max_entries } else { max_alloc }
	bounded_cap := if eff_entries < max_possible { eff_entries } else { max_possible }
	init_cap := if bounded_cap < 64 { bounded_cap } else { 64 }
	init_key_hint := if bounded_cap < 65536 { bounded_cap } else { 65536 }
	mut items := []Entry{cap: init_cap}
	parse_file_content(s.content, s.source_name, .memory, s.max_entries, init_key_hint, mut
		items) or {
		destroy_entries(mut items)
		return err
	}
	return RawEntries{
		items: items
	}
}

fn parse_file_content(content string, origin string, kind SourceKind, max_entries int, init_cap int, mut items []Entry) ! {
	mut key_idx := new_key_index(init_cap)!
	defer {
		key_idx.destroy()
	}
	mut section := ''
	parse_file_lines(content, origin, kind, max_entries, mut items, mut key_idx, &section) or {
		if section != '' {
			unsafe { section.free() }
		}
		return err
	}
	if section != '' {
		unsafe { section.free() }
	}
}

fn parse_file_lines(content string, origin string, kind SourceKind, max_entries int, mut items []Entry, mut key_idx KeyIndex, section_ptr &string) ! {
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
			trail := skip_hws(content, close_idx + 1, line_end)
			if trail < line_end && content[trail] != `#` {
				return errors.new_literal(err_parse_failed, .invalid_input, 'trailing tokens after section header')
			}
			sec_start := skip_hws(content, p + 1, close_idx)
			sec_end := trim_right_hws(content, sec_start, close_idx)
			if !is_valid_ident_span(content, sec_start, sec_end) {
				return errors.new_literal(err_parse_failed, .invalid_input, 'invalid section name')
			}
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
		if !is_valid_ident_span(content, k_start, k_end) {
			return errors.new_literal(err_parse_failed, .invalid_input, 'invalid config key')
		}
		p = skip_hws(content, p, line_end)
		if p >= line_end || content[p] != `=` {
			return errors.new_literal(err_parse_failed, .invalid_input, 'expected = after config key')
		}
		p = skip_hws(content, p + 1, line_end)
		if p >= line_end || content[p] == `#` {
			return errors.new_literal(err_parse_failed, .invalid_input, 'missing config value')
		}
		if items.len >= max_entries {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'config entry count exceeds max_entries')
		}
		h := fnv1a_section_key(*sec_ref, content, k_start, k_end)
		if key_idx.find_entry_section_span_hashed(items, *sec_ref, content, k_start, k_end,
			h) >= 0 {
			return errors.new_literal(err_ambiguous_key, .conflict, 'duplicate key in config file')
		}
		mut val_owned := ''
		if content[p] == `"` {
			val_owned = parse_quoted_value(content, p, line_end)!
		} else {
			mut v_end := p
			for v_end < line_end && content[v_end] != `#` {
				v_end++
			}
			v_end = trim_right_hws(content, p, v_end)
			if v_end <= p {
				return errors.new_literal(err_parse_failed, .invalid_input, 'missing config value')
			}
			for q := p; q < v_end; q++ {
				if content[q] == ` ` || content[q] == `\t` || content[q] == `"` {
					return errors.new_literal(err_parse_failed, .invalid_input, 'invalid unquoted value')
				}
			}
			val_owned = alloc_sub_string(content, p, v_end)
		}
		key_idx.ensure_entries(items, items.len + 1) or {
			if val_owned.len > 0 {
				unsafe { val_owned.free() }
			}
			return err
		}
		key_owned := alloc_joined_key(*sec_ref, content, k_start, k_end)
		new_idx := items.len
		append_entry_bounded(mut items, Entry{
			k:   key_owned
			val: val_owned
			org: own_str(origin)
			knd: kind
		}, max_entries)!
		key_idx.put_new_hash(h, new_idx)!
		pos = next_pos
	}
}

fn parse_quoted_value(content string, start int, line_end int) !string {
	mut p := start + 1
	mut decoded_len := 0
	mut close_idx := -1
	for p < line_end {
		b := content[p]
		if b == `"` {
			close_idx = p
			break
		}
		if b == `\\` {
			p++
			if p >= line_end {
				return errors.new_literal(err_parse_failed, .invalid_input, 'unterminated escape in string')
			}
			esc := content[p]
			if esc != `"` && esc != `\\` && esc != `n` && esc != `t` && esc != `r` {
				return errors.new_literal(err_parse_failed, .invalid_input, 'unknown escape sequence')
			}
			decoded_len++
			p++
			continue
		}
		decoded_len++
		p++
	}
	if close_idx < 0 {
		return errors.new_literal(err_parse_failed, .invalid_input, 'unterminated quoted string')
	}
	trail := skip_hws(content, close_idx + 1, line_end)
	if trail < line_end && content[trail] != `#` {
		return errors.new_literal(err_parse_failed, .invalid_input, 'trailing tokens after quoted string')
	}
	if decoded_len == 0 {
		return ''
	}
	unsafe {
		mut out := malloc_noscan(decoded_len + 1)
		mut wp := 0
		mut rp := start + 1
		for rp < close_idx {
			b := content[rp]
			if b == `\\` {
				rp++
				esc := content[rp]
				out[wp] = match esc {
					`"` { u8(`"`) }
					`\\` { u8(`\\`) }
					`n` { u8(`\n`) }
					`t` { u8(`\t`) }
					`r` { u8(`\r`) }
					else { esc }
				}
				wp++
				rp++
				continue
			}
			out[wp] = b
			wp++
			rp++
		}
		out[decoded_len] = 0
		return tos(out, decoded_len)
	}
}

fn skip_hws(s string, start int, end int) int {
	mut p := start
	for p < end && (s[p] == ` ` || s[p] == `\t`) {
		p++
	}
	return p
}

fn trim_right_hws(s string, start int, end int) int {
	mut e := end
	for e > start && (s[e - 1] == ` ` || s[e - 1] == `\t`) {
		e--
	}
	return e
}

fn is_ident_char(b u8) bool {
	return (b >= `a` && b <= `z`) || (b >= `A` && b <= `Z`) || (b >= `0` && b <= `9`)
		|| b == `_` || b == `-` || b == `.`
}

fn is_valid_ident_span(s string, start int, end int) bool {
	if end <= start {
		return false
	}
	if s[start] == `.` || s[end - 1] == `.` {
		return false
	}
	for i := start; i < end; i++ {
		if !is_ident_char(s[i]) {
			return false
		}
	}
	return true
}

fn slice_eq_section_key(buf string, sec string, k_start int, k_end int, target string) bool {
	if sec == '' {
		return slice_eq_str(buf, k_start, k_end, target)
	}
	k_len := k_end - k_start
	if sec.len + 1 + k_len != target.len {
		return false
	}
	for i := 0; i < sec.len; i++ {
		if sec[i] != target[i] {
			return false
		}
	}
	if target[sec.len] != `.` {
		return false
	}
	for i := 0; i < k_len; i++ {
		if buf[k_start + i] != target[sec.len + 1 + i] {
			return false
		}
	}
	return true
}

fn alloc_joined_key(sec string, src string, k_start int, k_end int) string {
	if sec == '' {
		return alloc_sub_string(src, k_start, k_end)
	}
	k_len := k_end - k_start
	n := sec.len + 1 + k_len
	unsafe {
		mut p := malloc_noscan(n + 1)
		vmemcpy(p, sec.str, sec.len)
		p[sec.len] = `.`
		vmemcpy(p + sec.len + 1, src.str + k_start, k_len)
		p[n] = 0
		return tos(p, n)
	}
}
