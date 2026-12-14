module config

import base.errors

const fnv1a_offset_basis = u64(14695981039346656037)
const fnv1a_prime = u64(1099511628211)
const key_index_min_cap = 16
// Keep slots.len * sizeof(int) + header overhead safely below max_int on both 32-bit and 64-bit.
const key_index_max_cap = 1 << 26
const sort_insertion_run = 16

// KeyIndex is a local, non-owning open-addressing hash index over an external slice
// (expected O(1) lookup on inputs bounded by max_entries).
// Each slot holds 0 (empty) or `item_idx + 1` referencing element `item_idx` in the
// backing slice. Never clones keys; release via destroy() under -gc none.
struct KeyIndex {
mut:
	slots []int
	count int
}

fn mix_hash(h u64) u64 {
	mut x := h
	x ^= x >> 30
	x *= u64(0xbf58476d1ce4e5b9)
	x ^= x >> 27
	x *= u64(0x94d049bb133111eb)
	x ^= x >> 31
	return x
}

fn fnv1a_bytes(seed u64, s string, start int, end int) u64 {
	mut h := seed
	for i := start; i < end; i++ {
		h ^= u64(s[i])
		h *= fnv1a_prime
	}
	return h
}

fn fnv1a_str(s string) u64 {
	return mix_hash(fnv1a_bytes(fnv1a_offset_basis, s, 0, s.len))
}

fn fnv1a_span(s string, start int, end int) u64 {
	return mix_hash(fnv1a_bytes(fnv1a_offset_basis, s, start, end))
}

fn fnv1a_section_key(sec string, buf string, k_start int, k_end int) u64 {
	if sec == '' {
		return mix_hash(fnv1a_bytes(fnv1a_offset_basis, buf, k_start, k_end))
	}
	h1 := fnv1a_bytes(fnv1a_offset_basis, sec, 0, sec.len)
	h2 := (h1 ^ u64(`.`)) * fnv1a_prime
	return mix_hash(fnv1a_bytes(h2, buf, k_start, k_end))
}

// key_index_cap returns a power-of-2 table capacity >= 2 * expected (load factor <= 0.5).
fn key_index_cap(expected int) !int {
	if expected <= 0 {
		return 0
	}
	if expected > key_index_max_cap / 2 {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'key index capacity exceeds limit')
	}
	needed := expected * 2
	mut cap := key_index_min_cap
	for cap < needed {
		cap += cap
	}
	return cap
}

fn new_key_index(expected int) !KeyIndex {
	cap := key_index_cap(expected)!
	if cap == 0 {
		return KeyIndex{}
	}
	return KeyIndex{
		slots: []int{len: cap}
		count: 0
	}
}

fn (mut idx KeyIndex) destroy() {
	if idx.slots.cap > 0 {
		unsafe { idx.slots.free() }
	}
	idx = KeyIndex{}
}

// put_new_hash inserts a caller-verified absent item_idx at hash, failing closed if the
// table lacks capacity below the 0.5 load-factor invariant.
fn (mut idx KeyIndex) put_new_hash(hash u64, item_idx int) ! {
	if idx.slots.len == 0 || idx.count >= (idx.slots.len >> 1) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'key index capacity exhausted')
	}
	mask := u64(idx.slots.len - 1)
	mut pos := int(hash & mask)
	for _ in 0 .. idx.slots.len {
		if idx.slots[pos] == 0 {
			idx.slots[pos] = item_idx + 1
			idx.count++
			return
		}
		pos = int((u64(pos) + 1) & mask)
	}
	return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'key index capacity exhausted')
}

// ensure_entries grows and rehashes idx over entries[0..entries.len] so that
// needed_count fits at load factor <= 0.5. Never appends past cap.
fn (mut idx KeyIndex) ensure_entries(entries []Entry, needed_count int) ! {
	if needed_count <= 0 {
		return
	}
	if idx.slots.len > 0 && needed_count <= (idx.slots.len >> 1) {
		return
	}
	new_cap := key_index_cap(needed_count)!
	mut next_slots := []int{len: new_cap}
	mask := u64(new_cap - 1)
	for i in 0 .. entries.len {
		h := fnv1a_str(entries[i].k)
		mut pos := int(h & mask)
		for _ in 0 .. new_cap {
			if next_slots[pos] == 0 {
				next_slots[pos] = i + 1
				break
			}
			pos = int((u64(pos) + 1) & mask)
		}
	}
	if idx.slots.cap > 0 {
		unsafe { idx.slots.free() }
	}
	idx.slots = next_slots
	idx.count = entries.len
}

fn (idx KeyIndex) find_field_hashed(fields []FieldSpec, key string, hash u64) int {
	if idx.slots.len == 0 {
		return -1
	}
	mask := u64(idx.slots.len - 1)
	mut pos := int(hash & mask)
	for _ in 0 .. idx.slots.len {
		slot := idx.slots[pos]
		if slot == 0 {
			return -1
		}
		item_idx := slot - 1
		if fields[item_idx].key == key {
			return item_idx
		}
		pos = int((u64(pos) + 1) & mask)
	}
	return -1
}

fn (idx KeyIndex) find_field(fields []FieldSpec, key string) int {
	if idx.slots.len == 0 {
		return -1
	}
	return idx.find_field_hashed(fields, key, fnv1a_str(key))
}

fn (idx KeyIndex) find_entry_hashed(entries []Entry, key string, hash u64) int {
	if idx.slots.len == 0 {
		return -1
	}
	mask := u64(idx.slots.len - 1)
	mut pos := int(hash & mask)
	for _ in 0 .. idx.slots.len {
		slot := idx.slots[pos]
		if slot == 0 {
			return -1
		}
		item_idx := slot - 1
		if entries[item_idx].k == key {
			return item_idx
		}
		pos = int((u64(pos) + 1) & mask)
	}
	return -1
}

fn (idx KeyIndex) find_entry(entries []Entry, key string) int {
	if idx.slots.len == 0 {
		return -1
	}
	return idx.find_entry_hashed(entries, key, fnv1a_str(key))
}

fn (idx KeyIndex) find_entry_span_hashed(entries []Entry, buf string, start int, end int, hash u64) int {
	if idx.slots.len == 0 {
		return -1
	}
	mask := u64(idx.slots.len - 1)
	mut pos := int(hash & mask)
	for _ in 0 .. idx.slots.len {
		slot := idx.slots[pos]
		if slot == 0 {
			return -1
		}
		item_idx := slot - 1
		if slice_eq_str(buf, start, end, entries[item_idx].k) {
			return item_idx
		}
		pos = int((u64(pos) + 1) & mask)
	}
	return -1
}

fn (idx KeyIndex) find_entry_section_span_hashed(entries []Entry, sec string, buf string, k_start int, k_end int, hash u64) int {
	if idx.slots.len == 0 {
		return -1
	}
	mask := u64(idx.slots.len - 1)
	mut pos := int(hash & mask)
	for _ in 0 .. idx.slots.len {
		slot := idx.slots[pos]
		if slot == 0 {
			return -1
		}
		item_idx := slot - 1
		if slice_eq_section_key(buf, sec, k_start, k_end, entries[item_idx].k) {
			return item_idx
		}
		pos = int((u64(pos) + 1) & mask)
	}
	return -1
}

fn (idx KeyIndex) find_env_mapping_name_hashed(mappings []EnvMapping, env_name string, hash u64) int {
	if idx.slots.len == 0 {
		return -1
	}
	mask := u64(idx.slots.len - 1)
	mut pos := int(hash & mask)
	for _ in 0 .. idx.slots.len {
		slot := idx.slots[pos]
		if slot == 0 {
			return -1
		}
		item_idx := slot - 1
		if mappings[item_idx].env_name == env_name {
			return item_idx
		}
		pos = int((u64(pos) + 1) & mask)
	}
	return -1
}

fn (idx KeyIndex) find_env_mapping_key_hashed(mappings []EnvMapping, config_key string, hash u64) int {
	if idx.slots.len == 0 {
		return -1
	}
	mask := u64(idx.slots.len - 1)
	mut pos := int(hash & mask)
	for _ in 0 .. idx.slots.len {
		slot := idx.slots[pos]
		if slot == 0 {
			return -1
		}
		item_idx := slot - 1
		if mappings[item_idx].config_key == config_key {
			return item_idx
		}
		pos = int((u64(pos) + 1) & mask)
	}
	return -1
}

fn (idx KeyIndex) find_env_pair_hashed(overrides []EnvPair, env_name string, hash u64) int {
	if idx.slots.len == 0 {
		return -1
	}
	mask := u64(idx.slots.len - 1)
	mut pos := int(hash & mask)
	for _ in 0 .. idx.slots.len {
		slot := idx.slots[pos]
		if slot == 0 {
			return -1
		}
		item_idx := slot - 1
		if overrides[item_idx].env_name == env_name {
			return item_idx
		}
		pos = int((u64(pos) + 1) & mask)
	}
	return -1
}

fn (idx KeyIndex) find_env_pair(overrides []EnvPair, env_name string) int {
	if idx.slots.len == 0 {
		return -1
	}
	return idx.find_env_pair_hashed(overrides, env_name, fnv1a_str(env_name))
}

// sort_resolved_values sorts resolved deterministically in ascending key order using
// an iterative bottom-up stable merge sort (O(N log N) worst-case, zero recursion).
fn sort_resolved_values(mut resolved []ResolvedValue) {
	n := resolved.len
	if n <= 1 {
		return
	}
	if n <= sort_insertion_run {
		insertion_sort_resolved_range(mut resolved, 0, n)
		return
	}
	mut start := 0
	for start < n {
		end := if n - start > sort_insertion_run { start + sort_insertion_run } else { n }
		insertion_sort_resolved_range(mut resolved, start, end)
		if end >= n {
			break
		}
		start = end
	}
	mut buf := []ResolvedValue{len: n}
	defer {
		// Release only the scratch backing array; string fields remain owned by resolved.
		if buf.cap > 0 {
			unsafe { buf.free() }
		}
	}
	mut src_is_buf := false
	mut width := sort_insertion_run
	for width < n {
		mut left := 0
		for left < n {
			mid := if n - left > width { left + width } else { n }
			right := if n - mid > width { mid + width } else { n }
			if src_is_buf {
				merge_resolved_run(buf, mut resolved, left, mid, right)
			} else {
				merge_resolved_run(resolved, mut buf, left, mid, right)
			}
			if right >= n {
				break
			}
			left = right
		}
		src_is_buf = !src_is_buf
		if n - width <= width {
			break
		}
		width += width
	}
	if src_is_buf {
		for i in 0 .. n {
			resolved[i] = buf[i]
		}
	}
}

fn insertion_sort_resolved_range(mut items []ResolvedValue, start int, end int) {
	for i := start + 1; i < end; i++ {
		item := items[i]
		mut j := i - 1
		for j >= start && items[j].key > item.key {
			items[j + 1] = items[j]
			j--
		}
		items[j + 1] = item
	}
}

fn merge_resolved_run(src []ResolvedValue, mut dst []ResolvedValue, left int, mid int, right int) {
	mut li := left
	mut ri := mid
	mut di := left
	for li < mid && ri < right {
		if src[li].key <= src[ri].key {
			dst[di] = src[li]
			li++
		} else {
			dst[di] = src[ri]
			ri++
		}
		di++
	}
	for li < mid {
		dst[di] = src[li]
		li++
		di++
	}
	for ri < right {
		dst[di] = src[ri]
		ri++
		di++
	}
}
