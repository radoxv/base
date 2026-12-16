// Module context provides cooperative cancellation, monotonic deadlines,
// parent-to-child deadline clamping, non-negative remaining(), and deterministic
// callback registration with zero background threads and zero leaks under -gc none.
// Explicitly not a service locator.
//
// Native-first exception (Design Standard 0.2 Rule 1): V 0.5.3 vlib/context uses wall
// clock (time.now()), spawns unstoppable background threads, lacks remaining()/registration
// teardown, and leaks under -gc none. Importing both vlib context and base.context
// requires an explicit import alias (e.g. `import base.context as bctx`).
module context

import sync
import time
import base.errors

// Local stable error codes for module context (5000..5099).
pub const err_canceled = 5001
pub const err_deadline_exceeded = 5002
pub const err_invalid_timeout = 5003
pub const err_closed = 5004
pub const err_limit_exceeded = 5005
pub const err_uninitialized = 5006
pub const err_invalid_options = 5007
pub const err_invalid_input = 5008

// MonotonicNowFn reads a monotonic nanosecond clock from an opaque borrowed clock pointer.
// Using a plain function pointer + borrowed voidptr avoids V interface boxing (memdup) leaks under -gc none.
pub type MonotonicNowFn = fn (voidptr) u64

// MonotonicClockRef is a zero-allocation borrowed handle to a monotonic clock source.
// Private fields enforce non-nil construction. Lifetime contract: the backing clock referenced
// by user_data MUST outlive every Context and Cancel derived from it.
pub struct MonotonicClockRef {
	now_fn    MonotonicNowFn = unsafe { nil }
	user_data voidptr
	dom_id    u64
}

// new_monotonic_source constructs a validated MonotonicClockRef (domain_id identifies the clock domain;
// 0 is strictly reserved for OS system_monotonic_source()). Rejects nil now_fn or domain_id == 0 with err_invalid_input.
pub fn new_monotonic_source(now_fn MonotonicNowFn, user_data voidptr, domain_id u64) !MonotonicClockRef {
	if now_fn == unsafe { nil } || domain_id == 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'nil monotonic clock callback or reserved domain_id 0')
	}
	return MonotonicClockRef{
		now_fn:    now_fn
		user_data: user_data
		dom_id:    domain_id
	}
}

// system_monotonic_source returns a zero-allocation MonotonicClockRef backed by time.sys_mono_now().
pub fn system_monotonic_source() MonotonicClockRef {
	return MonotonicClockRef{
		now_fn:    system_mono_now_cb
		user_data: unsafe { nil }
		dom_id:    0
	}
}

fn system_mono_now_cb(_ voidptr) u64 {
	return time.sys_mono_now()
}

// now_ns invokes the underlying monotonic clock (falls back to OS monotonic time if zero-valued).
pub fn (m MonotonicClockRef) now_ns() u64 {
	if m.now_fn == unsafe { nil } {
		return time.sys_mono_now()
	}
	return m.now_fn(m.user_data)
}

// domain_id returns the clock domain identifier (0 = system monotonic, >0 = custom/manual clock).
pub fn (m MonotonicClockRef) domain_id() u64 {
	return m.dom_id
}

// is_valid reports whether m holds a non-nil clock callback.
pub fn (m MonotonicClockRef) is_valid() bool {
	return m.now_fn != unsafe { nil }
}

// CancelCallback is invoked cooperatively when a Context transitions to done.
// Receives cause_code (err_canceled or err_deadline_exceeded) and caller-supplied user_data.
// Using explicit user_data avoids heap-allocated V closures under -gc none.
pub type CancelCallback = fn (int, voidptr)

// ContextOptions configures explicit positive bounds on a cancelable context node.
// Zero values fail closed with err_invalid_options (no hidden defaults).
pub struct ContextOptions {
pub:
	max_callbacks int
	max_children  int
}

// validate verifies both max_callbacks and max_children are strictly positive and within allocation bounds.
pub fn (o ContextOptions) validate() ! {
	if o.max_callbacks <= 0 || o.max_children <= 0 {
		return errors.new_literal(err_invalid_options, .invalid_input, 'context capacities must be positive')
	}
	// Guard V managed-array byte-size calculation (cap * sizeof(T) + 31 <= max_int).
	max_callbacks := (u64(max_int) - u64(31)) / u64(sizeof(CallbackSlot))
	max_children := (u64(max_int) - u64(31)) / u64(sizeof(&ContextState))
	if u64(o.max_callbacks) > max_callbacks || u64(o.max_children) > max_children {
		return errors.new_literal(err_invalid_options, .invalid_input, 'context capacities exceed allocation limit')
	}
}

enum CallbackState {
	empty
	registered
	queued
	executing
}

struct CallbackSlot {
mut:
	generation u64
	state      CallbackState
	cb         CancelCallback = unsafe { nil }
	user_data  voidptr
	exec_tid   u64
}

struct ContextState {
mut:
	mtx          &sync.Mutex = unsafe { nil }
	use_custom   bool
	custom_clock MonotonicClockRef
	has_deadline bool
	deadline_ns  u64
	done         bool
	cause_code   int
	ref_count    u64
	parent       &ContextState = unsafe { nil }
	children     []&ContextState
	callbacks    []CallbackSlot
	next_gen     u64
}

// Context propagates cooperative cancellation and monotonic deadlines across API boundaries.
// Zero value Context{} has initialized == false and fails check() closed with err_uninitialized.
// background() allocates 0 bytes on the heap and requires no destroy().
// Derived contexts (with_cancel / with_deadline / with_timeout) require destroy() under -gc none.
// Single owner per handle (do not destroy shallow copies).
pub struct Context {
	initialized bool
	use_custom  bool
	custom_clk  MonotonicClockRef
mut:
	state &ContextState = unsafe { nil }
}

// Cancel triggers idempotent cooperative cancellation on its associated Context subtree.
// Single owner per handle; call cancel() or close() (call close() under -gc none).
pub struct Cancel {
mut:
	state &ContextState = unsafe { nil }
}

// CancellationRegistration represents a single callback registered on a Context.
// Single owner per handle; call close() idempotently to unregister.
// Calling close() from inside its own executing callback unregisters safely without deadlocking.
pub struct CancellationRegistration {
mut:
	state      &ContextState = unsafe { nil }
	slot       int
	generation u64
}

// background returns a non-cancelable root Context backed inline by OS time.sys_mono_now().
// Zero heap allocations; zero leaks under -gc none; requires no destroy().
pub fn background() Context {
	return Context{
		initialized: true
		use_custom:  false
		state:       unsafe { nil }
	}
}

// background_with_clock returns a non-cancelable root Context bound to a borrowed MonotonicClockRef.
// Rejects an uninitialized/nil MonotonicClockRef with err_invalid_input.
// Lifetime contract: the backing clock MUST outlive all contexts derived from this root.
// Zero heap allocations; requires no destroy().
pub fn background_with_clock(src MonotonicClockRef) !Context {
	if !src.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid monotonic clock source')
	}
	return Context{
		initialized: true
		use_custom:  true
		custom_clk:  src
		state:       unsafe { nil }
	}
}

struct PendingCallback {
	state     &ContextState = unsafe { nil }
	slot      int
	gen       u64
	cb        CancelCallback = unsafe { nil }
	user_data voidptr
}

fn grow_state_queue(mut q []&ContextState) {
	new_cap := if q.cap < 16 { 16 } else { q.cap * 2 }
	mut next_q := []&ContextState{cap: new_cap}
	for i := 0; i < q.len; i++ {
		next_q << q[i]
	}
	unsafe {
		q.free()
		q = next_q
	}
}

fn grow_pending_callbacks(mut cbs []PendingCallback) {
	new_cap := if cbs.cap < 16 { 16 } else { cbs.cap * 2 }
	mut next_cbs := []PendingCallback{cap: new_cap}
	for i := 0; i < cbs.len; i++ {
		next_cbs << cbs[i]
	}
	unsafe {
		cbs.free()
		cbs = next_cbs
	}
}

fn free_context_state(st &ContextState) {
	if st == unsafe { nil } {
		return
	}
	mut s := unsafe { &ContextState(st) }
	if s.mtx != unsafe { nil } {
		s.mtx.destroy()
		unsafe { free(s.mtx) }
		s.mtx = unsafe { nil }
	}
	if s.children.cap > 0 {
		unsafe { s.children.free() }
	}
	if s.callbacks.cap > 0 {
		unsafe { s.callbacks.free() }
	}
	unsafe { free(s) }
}

fn release_context_state(st &ContextState) {
	mut cur := unsafe { &ContextState(st) }
	for cur != unsafe { nil } {
		cur.mtx.lock()
		if cur.ref_count > 0 {
			cur.ref_count--
		}
		should_free := cur.ref_count == 0
		mut par := cur.parent
		cur.mtx.unlock()
		if !should_free {
			break
		}
		if par != unsafe { nil } {
			par.mtx.lock()
			for i := 0; i < par.children.len; i++ {
				if voidptr(par.children[i]) == voidptr(cur) {
					last := par.children.len - 1
					if i != last {
						par.children[i] = par.children[last]
					}
					par.children.delete_last()
					break
				}
			}
			par.mtx.unlock()
		}
		free_context_state(cur)
		cur = par
	}
}

fn transition_done(st &ContextState, cause int) {
	if st == unsafe { nil } {
		return
	}
	mut root := unsafe { &ContextState(st) }
	root.mtx.lock()
	if root.done {
		root.mtx.unlock()
		return
	}
	root.ref_count++
	root.mtx.unlock()

	mut queue := []&ContextState{cap: 16}
	mut all_cbs := []PendingCallback{cap: 16}
	mut head := 0
	queue << root

	// Phase 1: mark the entire subtree done and collect callbacks before invoking any callback.
	// This guarantees parent callbacks waiting on descendant cancellation cannot deadlock.
	for head < queue.len {
		mut s := queue[head]
		head++

		s.mtx.lock()
		if s.done {
			s.mtx.unlock()
			continue
		}
		s.done = true
		s.cause_code = cause

		for i := 0; i < s.callbacks.len; i++ {
			if s.callbacks[i].state == .registered {
				s.callbacks[i].state = .queued
				if all_cbs.len >= all_cbs.cap {
					grow_pending_callbacks(mut all_cbs)
				}
				all_cbs << PendingCallback{
					state:     s
					slot:      i
					gen:       s.callbacks[i].generation
					cb:        s.callbacks[i].cb
					user_data: s.callbacks[i].user_data
				}
			}
		}

		for i := 0; i < s.children.len; i++ {
			mut ch := s.children[i]
			ch.mtx.lock()
			if ch.ref_count > 0 && !ch.done {
				ch.ref_count++
				if queue.len >= queue.cap {
					grow_state_queue(mut queue)
				}
				queue << ch
			}
			ch.mtx.unlock()
		}
		s.mtx.unlock()
	}

	// Phase 2: invoke all queued callbacks outside locks while queue retains every visited state.
	for item in all_cbs {
		mut s := item.state
		s.mtx.lock()
		should_run := item.slot >= 0 && item.slot < s.callbacks.len
			&& s.callbacks[item.slot].generation == item.gen
			&& s.callbacks[item.slot].state == .queued
		if should_run {
			s.callbacks[item.slot].state = .executing
			s.callbacks[item.slot].exec_tid = sync.thread_id()
		}
		s.mtx.unlock()
		if should_run && item.cb != unsafe { nil } {
			item.cb(cause, item.user_data)
		}
		if should_run {
			s.mtx.lock()
			if item.slot >= 0 && item.slot < s.callbacks.len
				&& s.callbacks[item.slot].generation == item.gen
				&& s.callbacks[item.slot].state == .executing {
				s.callbacks[item.slot].state = .empty
				s.callbacks[item.slot].cb = unsafe { nil }
				s.callbacks[item.slot].user_data = unsafe { nil }
				s.callbacks[item.slot].exec_tid = 0
			}
			s.mtx.unlock()
		}
	}
	if all_cbs.cap > 0 {
		unsafe { all_cbs.free() }
	}
	// Phase 3: release all extra references acquired during traversal.
	for i := 0; i < queue.len; i++ {
		release_context_state(queue[i])
	}
	if queue.cap > 0 {
		unsafe { queue.free() }
	}
}

fn evaluate_state(st &ContextState) int {
	if st == unsafe { nil } {
		return 0
	}
	mut s := unsafe { &ContextState(st) }
	s.mtx.lock()
	if s.done {
		code := s.cause_code
		s.mtx.unlock()
		return code
	}
	has_dl := s.has_deadline
	dl := s.deadline_ns
	use_custom := s.use_custom
	custom_clock := s.custom_clock
	s.ref_count++
	s.mtx.unlock()

	now_ns := if use_custom { custom_clock.now_ns() } else { time.sys_mono_now() }
	if has_dl && now_ns >= dl {
		transition_done(s, err_deadline_exceeded)
	}
	s.mtx.lock()
	code := s.cause_code
	s.mtx.unlock()
	release_context_state(s)
	return code
}

fn create_child_state(mut parent Context, has_dl bool, dl_ns u64, opts ContextOptions) !(Context, Cancel) {
	if !parent.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized parent context')
	}
	opts.validate()!
	use_custom := parent.use_custom
	custom_clk := parent.custom_clk
	now_ns := parent.clock_source().now_ns()
	p_cause := parent.cause_code()

	mut eff_has_dl := has_dl
	mut eff_dl := dl_ns
	if p_dl := parent.deadline_ns() {
		eff_has_dl = true
		if !has_dl || p_dl < dl_ns {
			eff_dl = p_dl
		}
	}

	mut start_done := false
	mut start_cause := 0
	if p_cause != 0 {
		start_done = true
		start_cause = p_cause
	} else if eff_has_dl && now_ns >= eff_dl {
		start_done = true
		start_cause = err_deadline_exceeded
	}

	mut callbacks := []CallbackSlot{cap: opts.max_callbacks}
	for _ in 0 .. opts.max_callbacks {
		callbacks << CallbackSlot{
			user_data: unsafe { nil }
		}
	}
	mut mtx := sync.new_mutex()
	mut child := &ContextState{
		mtx:          mtx
		use_custom:   use_custom
		custom_clock: custom_clk
		has_deadline: eff_has_dl
		deadline_ns:  eff_dl
		done:         start_done
		cause_code:   start_cause
		ref_count:    2
		parent:       unsafe { nil }
		children:     []&ContextState{cap: opts.max_children}
		callbacks:    callbacks
		next_gen:     1
	}

	if !start_done && parent.state != unsafe { nil } {
		mut pstate := parent.state
		pstate.mtx.lock()
		if pstate.done {
			child.done = true
			child.cause_code = pstate.cause_code
			pstate.mtx.unlock()
		} else if pstate.has_deadline && now_ns >= pstate.deadline_ns {
			pstate.mtx.unlock()
			transition_done(pstate, err_deadline_exceeded)
			pstate.mtx.lock()
			child.done = true
			child.cause_code = pstate.cause_code
			pstate.mtx.unlock()
		} else if pstate.children.len >= pstate.children.cap {
			pstate.mtx.unlock()
			free_context_state(child)
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'parent max_children capacity exceeded')
		} else {
			pstate.children << child
			pstate.ref_count++
			child.parent = pstate
			pstate.mtx.unlock()
		}
	}

	return Context{
		initialized: true
		use_custom:  use_custom
		custom_clk:  custom_clk
		state:       child
	}, Cancel{
		state: child
	}
}

// with_cancel derives a cancelable child Context with explicit ContextOptions,
// propagating parent cancellation and deadline. Fails with err_uninitialized on zero-value parent.
// Caller must call cancel.close() and child.destroy() under -gc none.
pub fn with_cancel(mut parent Context, opts ContextOptions) !(Context, Cancel) {
	return create_child_state(mut parent, false, 0, opts)
}

// with_deadline derives a child Context with monotonic deadline_ns and explicit ContextOptions.
// Invariant: child never extends parent's deadline (effective = min(parent, deadline_ns)).
// Cooperative evaluation: no hidden background timer thread is spawned.
pub fn with_deadline(mut parent Context, deadline_ns u64, opts ContextOptions) !(Context, Cancel) {
	return create_child_state(mut parent, true, deadline_ns, opts)
}

// with_timeout derives a child Context expiring after timeout on parent's monotonic clock.
// Rejects timeout < 0 or u64 deadline overflow with err_invalid_timeout.
// Invariant: child never extends parent's deadline.
pub fn with_timeout(mut parent Context, timeout time.Duration, opts ContextOptions) !(Context, Cancel) {
	if !parent.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized parent context')
	}
	opts.validate()!
	if timeout < 0 {
		return errors.new_literal(err_invalid_timeout, .invalid_input, 'negative timeout')
	}
	now_ns := parent.clock_source().now_ns()
	timeout_u64 := u64(timeout)
	if timeout_u64 > max_u64 - now_ns {
		return errors.new_literal(err_invalid_timeout, .invalid_input, 'monotonic deadline overflow')
	}
	return create_child_state(mut parent, true, now_ns + timeout_u64, opts)
}

// with_cancel_bounded derives a cancellable child Context with explicit positive bounds.
pub fn with_cancel_bounded(mut parent Context, max_callbacks int, max_children int) !(Context, Cancel) {
	return with_cancel(mut parent, ContextOptions{
		max_callbacks: max_callbacks
		max_children:  max_children
	})
}

// with_deadline_bounded derives a child Context with monotonic deadline_ns and explicit positive bounds.
pub fn with_deadline_bounded(mut parent Context, deadline_ns u64, max_callbacks int, max_children int) !(Context, Cancel) {
	return with_deadline(mut parent, deadline_ns, ContextOptions{
		max_callbacks: max_callbacks
		max_children:  max_children
	})
}

// with_timeout_bounded derives a child Context expiring after timeout with explicit positive bounds.
pub fn with_timeout_bounded(mut parent Context, timeout time.Duration, max_callbacks int, max_children int) !(Context, Cancel) {
	return with_timeout(mut parent, timeout, ContextOptions{
		max_callbacks: max_callbacks
		max_children:  max_children
	})
}

// is_initialized reports whether ctx was constructed via background* or with_*.
pub fn (ctx &Context) is_initialized() bool {
	return ctx.initialized
}

// clock_source returns the MonotonicClockRef used by ctx.
pub fn (ctx &Context) clock_source() MonotonicClockRef {
	if ctx.use_custom {
		return ctx.custom_clk
	}
	return system_monotonic_source()
}

// deadline_ns returns the effective monotonic deadline in nanoseconds, or none if unbounded/uninitialized.
pub fn (ctx &Context) deadline_ns() ?u64 {
	if !ctx.initialized || ctx.state == unsafe { nil } {
		return none
	}
	ctx.state.mtx.lock()
	has := ctx.state.has_deadline
	dl := ctx.state.deadline_ns
	ctx.state.mtx.unlock()
	if !has {
		return none
	}
	return dl
}

// remaining returns the monotonic duration remaining until deadline, clamped to [0, max_i64].
// Returns none if ctx has no deadline (including canceled contexts without a deadline).
// Returns 0 if ctx has a deadline that has elapsed or if ctx with a deadline was canceled.
pub fn (ctx &Context) remaining() ?time.Duration {
	if !ctx.initialized || ctx.state == unsafe { nil } {
		return none
	}
	mut s := unsafe { &ContextState(ctx.state) }
	s.mtx.lock()
	s.ref_count++
	s.mtx.unlock()

	code := evaluate_state(s)

	s.mtx.lock()
	has_dl := s.has_deadline
	dl := s.deadline_ns
	use_custom := s.use_custom
	custom_clock := s.custom_clock
	s.mtx.unlock()

	if !has_dl {
		release_context_state(s)
		return none
	}
	if code != 0 {
		release_context_state(s)
		return time.Duration(0)
	}
	now_ns := if use_custom { custom_clock.now_ns() } else { time.sys_mono_now() }
	release_context_state(s)
	if now_ns >= dl {
		return time.Duration(0)
	}
	diff := dl - now_ns
	if diff > u64(max_i64) {
		return time.Duration(max_i64)
	}
	return time.Duration(diff)
}

// is_done evaluates cancellation and monotonic deadline cooperatively and reports whether ctx ended.
// Returns true on uninitialized zero-value Context{} (fail closed).
pub fn (ctx &Context) is_done() bool {
	return ctx.cause_code() != 0
}

// cause_code evaluates cancellation and monotonic deadline cooperatively.
// Returns 0 if active, err_canceled (5001), err_deadline_exceeded (5002), or err_uninitialized (5006).
// Zero heap allocations.
pub fn (ctx &Context) cause_code() int {
	if !ctx.initialized {
		return err_uninitialized
	}
	if ctx.state == unsafe { nil } {
		return 0
	}
	return evaluate_state(ctx.state)
}

// check succeeds if ctx is initialized and active, or returns a StructuredError with
// err_canceled (5001), err_deadline_exceeded (5002), or err_uninitialized (5006).
pub fn (ctx &Context) check() ! {
	code := ctx.cause_code()
	if code == err_uninitialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized context')
	}
	if code == err_canceled {
		return errors.new_literal(err_canceled, .canceled, 'context canceled')
	}
	if code == err_deadline_exceeded {
		return errors.new_literal(err_deadline_exceeded, .timeout, 'context deadline exceeded')
	}
}

// on_cancel registers cb(cause_code, user_data) to run when ctx becomes done.
// Rejects uninitialized ctx (err_uninitialized) and nil cb (err_invalid_input).
// If ctx is already done, invokes cb immediately outside locks and returns an inactive registration.
// On a non-cancelable background() context, returns an inert registration.
// Fails with err_limit_exceeded if max_callbacks is exhausted.
pub fn (mut ctx Context) on_cancel(cb CancelCallback, user_data voidptr) !CancellationRegistration {
	if !ctx.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized context')
	}
	if cb == unsafe { nil } {
		return errors.new_literal(err_invalid_input, .invalid_input, 'nil cancel callback')
	}
	if ctx.state == unsafe { nil } {
		return CancellationRegistration{}
	}
	code := ctx.cause_code()
	if code != 0 {
		cb(code, user_data)
		return CancellationRegistration{}
	}

	ctx.state.mtx.lock()
	if ctx.state.done {
		c_code := ctx.state.cause_code
		ctx.state.mtx.unlock()
		cb(c_code, user_data)
		return CancellationRegistration{}
	}
	mut found_slot := -1
	for i := 0; i < ctx.state.callbacks.len; i++ {
		if ctx.state.callbacks[i].state == .empty {
			found_slot = i
			break
		}
	}
	if found_slot < 0 {
		ctx.state.mtx.unlock()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'max_callbacks capacity exceeded')
	}
	if ctx.state.next_gen == max_u64 {
		ctx.state.mtx.unlock()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'callback generation exhausted')
	}
	gen := ctx.state.next_gen
	ctx.state.next_gen++
	ctx.state.callbacks[found_slot].generation = gen
	ctx.state.callbacks[found_slot].state = .registered
	ctx.state.callbacks[found_slot].cb = cb
	ctx.state.callbacks[found_slot].user_data = user_data
	ctx.state.ref_count++
	st_ptr := ctx.state
	ctx.state.mtx.unlock()
	return CancellationRegistration{
		state:      st_ptr
		slot:       found_slot
		generation: gen
	}
}

// destroy drops this Context handle's reference idempotently.
// Preserves parent-child propagation while any Cancel handle or child Context remains alive;
// unlinks from parent and frees ContextState + mutex once ref_count reaches 0.
// Safe no-op on background() contexts.
pub fn (mut ctx Context) destroy() {
	if ctx.state != unsafe { nil } {
		st := ctx.state
		ctx.state = unsafe { nil }
		release_context_state(st)
	}
	ctx = Context{}
}

// cancel cooperatively cancels the associated Context subtree and fires registered callbacks once
// outside locks. Strictly idempotent.
pub fn (mut c Cancel) cancel() {
	if c.state != unsafe { nil } {
		transition_done(c.state, err_canceled)
	}
}

// close invokes cancel() and releases the Cancel handle's reference idempotently under -gc none.
pub fn (mut c Cancel) close() {
	if c.state != unsafe { nil } {
		st := c.state
		c.state = unsafe { nil }
		transition_done(st, err_canceled)
		release_context_state(st)
	}
}

// is_active reports whether this registration currently holds an active registered callback slot.
pub fn (r CancellationRegistration) is_active() bool {
	if r.state == unsafe { nil } {
		return false
	}
	r.state.mtx.lock()
	active := r.slot >= 0 && r.slot < r.state.callbacks.len
		&& r.state.callbacks[r.slot].generation == r.generation
		&& r.state.callbacks[r.slot].state == .registered
	r.state.mtx.unlock()
	return active
}

// close idempotently unregisters the callback and drops its handle reference.
// Unregisters queued callbacks before they run; if called reentrantly from inside its own
// executing callback, marks unregistered and returns immediately without deadlocking.
// If another thread is currently executing the callback, waits until execution completes
// (quiescence) before returning so caller-owned user_data can be safely freed.
pub fn (mut r CancellationRegistration) close() {
	if r.state == unsafe { nil } {
		return
	}
	mut st := r.state
	slot := r.slot
	gen := r.generation
	r = CancellationRegistration{}
	tid := sync.thread_id()

	for {
		st.mtx.lock()
		if slot < 0 || slot >= st.callbacks.len || st.callbacks[slot].generation != gen
			|| st.callbacks[slot].state == .empty {
			st.mtx.unlock()
			break
		}
		cur_state := st.callbacks[slot].state
		if cur_state == .registered || cur_state == .queued {
			st.callbacks[slot].state = .empty
			st.callbacks[slot].cb = unsafe { nil }
			st.callbacks[slot].user_data = unsafe { nil }
			st.callbacks[slot].exec_tid = 0
			st.mtx.unlock()
			break
		}
		if cur_state == .executing {
			if st.callbacks[slot].exec_tid == tid {
				st.callbacks[slot].state = .empty
				st.callbacks[slot].cb = unsafe { nil }
				st.callbacks[slot].user_data = unsafe { nil }
				st.callbacks[slot].exec_tid = 0
				st.mtx.unlock()
				break
			}
			st.mtx.unlock()
			time.sleep(200 * time.microsecond)
			continue
		}
		st.mtx.unlock()
		break
	}
	release_context_state(st)
}
