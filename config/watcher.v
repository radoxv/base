module config

import sync
import time
import base.context
import base.errors

struct OwnedSourceSpec {
	spec SourceSpec
}

struct WatcherState {
mut:
	mtx        &sync.Mutex = unsafe { nil }
	reload_mtx &sync.Mutex = unsafe { nil }
	sources    []OwnedSourceSpec
	schema     Schema
	opts       LoadOptions
	current    Snapshot
	closed     bool
}

// Watcher manages atomic configuration reloads while preserving the last valid Snapshot on error.
// Owns deep-copied SourceSpecs and Schema inside a single WatcherState pointer (no copy-fork,
// no dangling caller borrows). Call close() and destroy() under -gc none after in-flight calls finish.
pub struct Watcher {
mut:
	state &WatcherState = unsafe { nil }
}

// open_watcher performs an initial strict load from sources (I/O boundary) and constructs an active
// Watcher owning deep copies of sources and schema. Fails closed if initial load fails.
pub fn open_watcher(sources []SourceSpec, schema Schema, opts LoadOptions) !Watcher {
	mut snap := load_snapshot(sources, schema, opts)!
	mut ok := false
	mut owned_sources := clone_source_specs(sources)
	mut owned_schema := clone_schema(schema)
	mut mtx := sync.new_mutex()
	mut reload_mtx := sync.new_mutex()
	mut st := unsafe { &WatcherState(vcalloc(int(sizeof(WatcherState)))) }
	defer {
		if !ok {
			snap.destroy()
			free_owned_sources(mut owned_sources)
			free_owned_schema(mut owned_schema)
			if mtx != unsafe { nil } {
				mtx.destroy()
				unsafe { free(mtx) }
			}
			if reload_mtx != unsafe { nil } {
				reload_mtx.destroy()
				unsafe { free(reload_mtx) }
			}
			if st != unsafe { nil } {
				unsafe { free(st) }
			}
		}
	}
	if mtx == unsafe { nil } || reload_mtx == unsafe { nil } || st == unsafe { nil } {
		return errors.new_literal(err_io_failed, .unavailable, 'failed to allocate watcher state')
	}
	st.mtx = mtx
	st.reload_mtx = reload_mtx
	st.sources = owned_sources
	st.schema = owned_schema
	st.opts = opts
	st.current = snap
	st.closed = false
	ok = true
	return Watcher{
		state: st
	}
}

// snapshot returns an independent cloned copy of the latest valid Snapshot (no mutable alias).
// Fails with err_closed if watcher is closed or uninitialized.
pub fn (w &Watcher) snapshot() !Snapshot {
	if w.state == unsafe { nil } {
		return errors.new_literal(err_closed, .closed, 'watcher is closed')
	}
	w.state.mtx.lock()
	if w.state.closed {
		w.state.mtx.unlock()
		return errors.new_literal(err_closed, .closed, 'watcher is closed')
	}
	snap := w.state.current.clone()
	w.state.mtx.unlock()
	return snap
}

// reload re-reads and validates all sources under ctx without holding the state lock during source I/O.
// Serializes concurrent reloads via reload_mtx so commits never regress to an older source state.
// Error atomicity: on any failure (context canceled/expired, source error, validation error, or closed),
// preserves the previous valid Snapshot and version completely untouched.
// Commits version++ ONLY when newly loaded values differ from the current snapshot.
pub fn (mut w Watcher) reload(ctx &context.Context) !Snapshot {
	if w.state == unsafe { nil } {
		return errors.new_literal(err_closed, .closed, 'watcher is closed')
	}
	ctx.check()!
	w.state.reload_mtx.lock()
	defer {
		w.state.reload_mtx.unlock()
	}
	w.state.mtx.lock()
	if w.state.closed {
		w.state.mtx.unlock()
		return errors.new_literal(err_closed, .closed, 'watcher is closed')
	}
	w.state.mtx.unlock()
	mut candidate := load_snapshot_from_owned(w.state.sources, w.state.schema, w.state.opts)!
	ctx.check() or {
		candidate.destroy()
		return err
	}
	w.state.mtx.lock()
	if w.state.closed {
		w.state.mtx.unlock()
		candidate.destroy()
		return errors.new_literal(err_closed, .closed, 'watcher is closed')
	}
	if w.state.current.equals_values(candidate) {
		candidate.destroy()
		out := w.state.current.clone()
		w.state.mtx.unlock()
		return out
	}
	if w.state.current.ver == max_u64 {
		w.state.mtx.unlock()
		candidate.destroy()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'snapshot version overflow')
	}
	new_ver := w.state.current.ver + 1
	mut old := w.state.current
	w.state.current = Snapshot{
		ver:    new_ver
		values: candidate.values
	}
	out := w.state.current.clone()
	w.state.mtx.unlock()
	old.destroy()
	return out
}

// wait_change cooperatively polls reload every poll_interval until resolved values change
// from the current snapshot, ctx terminates (propagating 5001/5002/5006), watcher closes
// (err_closed), or reload fails (preserving the last valid snapshot and version untouched).
// Rejects poll_interval <= 0 with err_invalid_input.
pub fn (mut w Watcher) wait_change(ctx &context.Context, poll_interval time.Duration) !Snapshot {
	if poll_interval <= 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'poll_interval must be positive')
	}
	if w.state == unsafe { nil } {
		return errors.new_literal(err_closed, .closed, 'watcher is closed')
	}
	w.state.mtx.lock()
	if w.state.closed {
		w.state.mtx.unlock()
		return errors.new_literal(err_closed, .closed, 'watcher is closed')
	}
	initial_ver := w.state.current.ver
	w.state.mtx.unlock()
	for {
		ctx.check()!
		mut snap := w.reload(ctx)!
		if snap.version() != initial_ver {
			return snap
		}
		snap.destroy()
		mut remaining := poll_interval
		for remaining > 0 {
			ctx.check()!
			w.state.mtx.lock()
			is_closed := w.state.closed
			w.state.mtx.unlock()
			if is_closed {
				return errors.new_literal(err_closed, .closed, 'watcher is closed')
			}
			step := if remaining > 10 * time.millisecond {
				10 * time.millisecond
			} else {
				remaining
			}
			time.sleep(step)
			remaining -= step
		}
	}
	return errors.new_literal(err_closed, .closed, 'watcher is closed')
}

// close marks the watcher closed idempotently.
pub fn (mut w Watcher) close() {
	if w.state == unsafe { nil } {
		return
	}
	w.state.mtx.lock()
	w.state.closed = true
	w.state.mtx.unlock()
}

// destroy closes the watcher and releases its mutex, stored snapshot, and owned deep-copied
// sources/schema idempotently under -gc none (requires external quiescence of concurrent callers).
pub fn (mut w Watcher) destroy() {
	if w.state == unsafe { nil } {
		return
	}
	mut st := w.state
	w.state = unsafe { nil }
	st.mtx.lock()
	st.closed = true
	st.mtx.unlock()
	st.current.destroy()
	free_owned_sources(mut st.sources)
	free_owned_schema(mut st.schema)
	st.mtx.destroy()
	unsafe { free(st.mtx) }
	st.reload_mtx.destroy()
	unsafe { free(st.reload_mtx) }
	unsafe { free(st) }
}

fn load_snapshot_from_owned(sources []OwnedSourceSpec, schema Schema, opts LoadOptions) !Snapshot {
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
		mut raw := read_source_spec(sources[i].spec) or {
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

fn clone_source_specs(sources []SourceSpec) []OwnedSourceSpec {
	mut out := []OwnedSourceSpec{cap: sources.len}
	for i in 0 .. sources.len {
		out << OwnedSourceSpec{
			spec: clone_source_spec(sources[i])
		}
	}
	return out
}

fn clone_source_spec(spec SourceSpec) SourceSpec {
	return match spec {
		MemorySource {
			mut pairs := []EntryView{cap: spec.pairs.len}
			for i in 0 .. spec.pairs.len {
				p := spec.pairs[i]
				pairs << EntryView{
					key:       own_str(p.key)
					raw_value: own_str(p.raw_value)
					origin:    own_str(p.origin)
					kind:      p.kind
				}
			}
			SourceSpec(MemorySource{
				source_name: own_str(spec.source_name)
				pairs:       pairs
			})
		}
		TextSource {
			SourceSpec(TextSource{
				source_name: own_str(spec.source_name)
				content:     own_str(spec.content)
				max_bytes:   spec.max_bytes
				max_entries: spec.max_entries
			})
		}
		FileSource {
			SourceSpec(FileSource{
				path:        own_str(spec.path)
				max_bytes:   spec.max_bytes
				max_entries: spec.max_entries
			})
		}
		EnvSource {
			mut mappings := []EnvMapping{cap: spec.mappings.len}
			for i in 0 .. spec.mappings.len {
				m := spec.mappings[i]
				mappings << EnvMapping{
					env_name:   own_str(m.env_name)
					config_key: own_str(m.config_key)
				}
			}
			mut overrides := []EnvPair{cap: spec.override_vals.len}
			for i in 0 .. spec.override_vals.len {
				ov := spec.override_vals[i]
				overrides << EnvPair{
					env_name: own_str(ov.env_name)
					value:    own_str(ov.value)
				}
			}
			SourceSpec(EnvSource{
				source_name:   own_str(spec.source_name)
				mappings:      mappings
				override_vals: overrides
				use_os_env:    spec.use_os_env
			})
		}
		ArgsSource {
			mut args := []string{cap: spec.args.len}
			for i in 0 .. spec.args.len {
				args << own_str(spec.args[i])
			}
			SourceSpec(ArgsSource{
				source_name: own_str(spec.source_name)
				args:        args
			})
		}
	}
}

fn free_owned_sources(mut items []OwnedSourceSpec) {
	for i in 0 .. items.len {
		spec := items[i].spec
		match spec {
			MemorySource {
				if spec.source_name.len > 0 {
					unsafe { spec.source_name.free() }
				}
				for j in 0 .. spec.pairs.len {
					p := spec.pairs[j]
					if p.key.len > 0 {
						unsafe { p.key.free() }
					}
					if p.raw_value.len > 0 {
						unsafe { p.raw_value.free() }
					}
					if p.origin.len > 0 {
						unsafe { p.origin.free() }
					}
				}
				if spec.pairs.cap > 0 {
					unsafe { spec.pairs.free() }
				}
			}
			TextSource {
				if spec.source_name.len > 0 {
					unsafe { spec.source_name.free() }
				}
				if spec.content.len > 0 {
					unsafe { spec.content.free() }
				}
			}
			FileSource {
				if spec.path.len > 0 {
					unsafe { spec.path.free() }
				}
			}
			EnvSource {
				if spec.source_name.len > 0 {
					unsafe { spec.source_name.free() }
				}
				for j in 0 .. spec.mappings.len {
					m := spec.mappings[j]
					if m.env_name.len > 0 {
						unsafe { m.env_name.free() }
					}
					if m.config_key.len > 0 {
						unsafe { m.config_key.free() }
					}
				}
				if spec.mappings.cap > 0 {
					unsafe { spec.mappings.free() }
				}
				for j in 0 .. spec.override_vals.len {
					ov := spec.override_vals[j]
					if ov.env_name.len > 0 {
						unsafe { ov.env_name.free() }
					}
					if ov.value.len > 0 {
						unsafe { ov.value.free() }
					}
				}
				if spec.override_vals.cap > 0 {
					unsafe { spec.override_vals.free() }
				}
			}
			ArgsSource {
				if spec.source_name.len > 0 {
					unsafe { spec.source_name.free() }
				}
				unsafe {
					mut args := spec.args
					for j in 0 .. args.len {
						if args[j].len > 0 {
							args[j].free()
						}
					}
					args.clear()
					if args.cap > 0 {
						args.free()
					}
				}
			}
		}
	}
	if items.cap > 0 {
		unsafe { items.free() }
	}
	items = []OwnedSourceSpec{}
}

fn clone_schema(s Schema) Schema {
	mut fields := []FieldSpec{cap: s.fields.len}
	for i in 0 .. s.fields.len {
		f := s.fields[i]
		fields << FieldSpec{
			key:        own_str(f.key)
			value_type: f.value_type
			required:   f.required
			sensitive:  f.sensitive
			has_min:    f.has_min
			min_val:    f.min_val
			has_max:    f.has_max
			max_val:    f.max_val
			min_u64:    f.min_u64
			max_u64:    f.max_u64
			non_empty:  f.non_empty
		}
	}
	return Schema{
		fields:         fields
		allow_unknown:  s.allow_unknown
		max_violations: s.max_violations
	}
}

fn free_owned_schema(mut s Schema) {
	for i in 0 .. s.fields.len {
		if s.fields[i].key.len > 0 {
			unsafe { s.fields[i].key.free() }
		}
	}
	if s.fields.cap > 0 {
		unsafe { s.fields.free() }
	}
	s = Schema{}
}
