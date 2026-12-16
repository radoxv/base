module context

import sync
import time
import base.errors

struct FakeClock {
mut:
	now u64
}

fn fake_now(p voidptr) u64 {
	if p == unsafe { nil } {
		return 0
	}
	c := unsafe { &FakeClock(p) }
	return c.now
}

struct CallbackProbe {
mut:
	calls      int
	last_cause int
	reg        CancellationRegistration
	close_self bool
}

fn probe_cb(cause int, ud voidptr) {
	if ud == unsafe { nil } {
		return
	}
	mut p := unsafe { &CallbackProbe(ud) }
	p.calls++
	p.last_cause = cause
	if p.close_self {
		p.reg.close()
	}
}

fn default_opts() ContextOptions {
	return ContextOptions{
		max_callbacks: 4
		max_children:  4
	}
}

fn test_background_zero_alloc_and_destroy_noop() {
	for _ in 0 .. 100 {
		mut bg := background()
		assert bg.is_initialized()
		assert !bg.is_done()
		assert bg.cause_code() == 0
		assert bg.deadline_ns() == none
		assert bg.remaining() == none
		bg.check() or {
			unsafe { err.free() }
			assert false
		}
		mut reg := bg.on_cancel(probe_cb, unsafe { nil }) or {
			unsafe { err.free() }
			assert false
			return
		}
		assert !reg.is_active()
		reg.close()
		bg.destroy()
	}
}

fn test_background_with_clock_and_invalid_source() {
	if _ := new_monotonic_source(unsafe { nil }, unsafe { nil }, 1) {
		assert false, 'expected err_invalid_input for nil now_fn'
	} else {
		assert errors.code_of(err) == err_invalid_input
		unsafe { err.free() }
	}

	if _ := new_monotonic_source(fake_now, unsafe { nil }, 0) {
		assert false, 'expected err_invalid_input for reserved domain_id 0'
	} else {
		assert errors.code_of(err) == err_invalid_input
		unsafe { err.free() }
	}

	if _ := background_with_clock(MonotonicClockRef{}) {
		assert false, 'expected err_invalid_input for zero MonotonicClockRef'
	} else {
		assert errors.code_of(err) == err_invalid_input
		unsafe { err.free() }
	}

	mut fc := FakeClock{
		now: 12345
	}
	src := new_monotonic_source(fake_now, voidptr(&fc), 7) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert src.domain_id() == 7
	assert src.is_valid()
	assert src.now_ns() == 12345

	mut root := background_with_clock(src) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert root.is_initialized()
	assert !root.is_done()
	assert root.clock_source().domain_id() == 7
	root.destroy()
}

fn test_zero_context_fails_closed() {
	mut z := Context{}
	assert !z.is_initialized()
	assert z.is_done()
	assert z.cause_code() == err_uninitialized
	assert z.deadline_ns() == none
	assert z.remaining() == none
	if _ := z.check() {
		assert false, 'expected err_uninitialized on check()'
	} else {
		assert errors.code_of(err) == err_uninitialized
		unsafe { err.free() }
	}

	if _, _ := with_cancel(mut z, default_opts()) {
		assert false, 'expected err_uninitialized on with_cancel()'
	} else {
		assert errors.code_of(err) == err_uninitialized
		unsafe { err.free() }
	}

	if _, _ := with_deadline(mut z, 1000, default_opts()) {
		assert false, 'expected err_uninitialized on with_deadline()'
	} else {
		assert errors.code_of(err) == err_uninitialized
		unsafe { err.free() }
	}

	if _, _ := with_timeout(mut z, time.Duration(100), default_opts()) {
		assert false, 'expected err_uninitialized on with_timeout()'
	} else {
		assert errors.code_of(err) == err_uninitialized
		unsafe { err.free() }
	}

	if _ := z.on_cancel(probe_cb, unsafe { nil }) {
		assert false, 'expected err_uninitialized on on_cancel()'
	} else {
		assert errors.code_of(err) == err_uninitialized
		unsafe { err.free() }
	}
	z.destroy()
}

fn test_invalid_options_and_timeouts() {
	mut bg := background()
	bad_opts := [
		ContextOptions{
			max_callbacks: 0
			max_children:  1
		},
		ContextOptions{
			max_callbacks: 1
			max_children:  0
		},
		ContextOptions{
			max_callbacks: -1
			max_children:  2
		},
	]!
	for opt in bad_opts {
		if _, _ := with_cancel(mut bg, opt) {
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_options
			unsafe { err.free() }
		}
		if _, _ := with_deadline(mut bg, 1000, opt) {
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_options
			unsafe { err.free() }
		}
		if _, _ := with_timeout(mut bg, time.Duration(10), opt) {
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_options
			unsafe { err.free() }
		}
	}

	if _, _ := with_timeout(mut bg, time.Duration(-1), default_opts()) {
		assert false, 'expected err_invalid_timeout for negative timeout'
	} else {
		assert errors.code_of(err) == err_invalid_timeout
		unsafe { err.free() }
	}

	mut fc := FakeClock{
		now: max_u64 - 5
	}
	src := new_monotonic_source(fake_now, voidptr(&fc), 1) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut root := background_with_clock(src) or {
		unsafe { err.free() }
		assert false
		return
	}
	if _, _ := with_timeout(mut root, time.Duration(10), default_opts()) {
		assert false, 'expected err_invalid_timeout on u64 overflow'
	} else {
		assert errors.code_of(err) == err_invalid_timeout
		unsafe { err.free() }
	}
	root.destroy()
}

fn test_deadline_clamping_and_remaining() {
	mut fc := FakeClock{
		now: 100
	}
	src := new_monotonic_source(fake_now, voidptr(&fc), 1) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut root := background_with_clock(src) or {
		unsafe { err.free() }
		assert false
		return
	}

	mut parent, mut p_cancel := with_deadline(mut root, 1000, default_opts()) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert parent.deadline_ns() or { 0 } == 1000
	assert parent.remaining() or { time.Duration(-1) } == time.Duration(900)

	// Child requesting later deadline (5000) must be clamped to parent (1000).
	mut child_wide, mut cw_cancel := with_deadline(mut parent, 5000, default_opts()) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert child_wide.deadline_ns() or { 0 } == 1000

	// Child requesting earlier deadline (500) tightens to 500.
	mut child_tight, mut ct_cancel := with_deadline(mut parent, 500, default_opts()) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert child_tight.deadline_ns() or { 0 } == 500

	// Child with exact equality (1000) keeps 1000.
	mut child_eq, mut ce_cancel := with_deadline(mut parent, 1000, default_opts()) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert child_eq.deadline_ns() or { 0 } == 1000

	// Advance past parent deadline (2500): remaining() must be 0, never negative.
	fc.now = 2500
	assert child_wide.is_done()
	assert child_wide.cause_code() == err_deadline_exceeded
	assert child_wide.remaining() or { time.Duration(-1) } == time.Duration(0)
	if _ := child_wide.check() {
		assert false
	} else {
		assert errors.code_of(err) == err_deadline_exceeded
		unsafe { err.free() }
	}

	ce_cancel.close()
	child_eq.destroy()
	ct_cancel.close()
	child_tight.destroy()
	cw_cancel.close()
	child_wide.destroy()
	p_cancel.close()
	parent.destroy()
	root.destroy()
}

fn test_remaining_without_deadline_and_max_i64_clamp() {
	mut fc := FakeClock{
		now: 10
	}
	src := new_monotonic_source(fake_now, voidptr(&fc), 1) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut root := background_with_clock(src) or {
		unsafe { err.free() }
		assert false
		return
	}

	mut c_no_dl, mut c_no_dl_cancel := with_cancel(mut root, default_opts()) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert c_no_dl.remaining() == none
	c_no_dl_cancel.cancel()
	// Canceled context without a deadline still returns none.
	assert c_no_dl.remaining() == none
	c_no_dl_cancel.close()
	c_no_dl.destroy()

	// Huge deadline > max_i64 + now clamps remaining() to max_i64.
	mut c_huge, mut c_huge_cancel := with_deadline(mut root, max_u64, default_opts()) or {
		unsafe { err.free() }
		assert false
		return
	}
	rem := c_huge.remaining() or {
		assert false
		return
	}
	assert rem == time.Duration(max_i64)
	c_huge_cancel.cancel()
	// Canceled context WITH a deadline returns 0.
	assert c_huge.remaining() or { time.Duration(-1) } == time.Duration(0)

	c_huge_cancel.close()
	c_huge.destroy()
	root.destroy()
}

fn test_propagation_across_destroyed_intermediate_context() {
	mut bg := background()
	mut p, mut p_cancel := with_cancel(mut bg, default_opts()) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut mid, mut mid_cancel := with_cancel(mut p, default_opts()) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut leaf, mut leaf_cancel := with_cancel(mut mid, default_opts()) or {
		unsafe { err.free() }
		assert false
		return
	}

	// Destroy intermediate Context handle while mid_cancel and leaf are still alive.
	mid.destroy()
	assert !leaf.is_done()

	mut probe := CallbackProbe{}
	mut reg := leaf.on_cancel(probe_cb, voidptr(&probe)) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert reg.is_active()

	// Cancel root parent 3 times: must propagate through destroyed mid to leaf, firing once.
	p_cancel.cancel()
	p_cancel.cancel()
	p_cancel.cancel()

	assert leaf.is_done()
	assert leaf.cause_code() == err_canceled
	assert probe.calls == 1
	assert probe.last_cause == err_canceled
	assert !reg.is_active()

	reg.close()
	leaf_cancel.close()
	leaf.destroy()
	mid_cancel.close()
	p_cancel.close()
	p.destroy()
}

fn test_registration_nil_and_unregister() {
	mut bg := background()
	mut ctx, mut cancel := with_cancel(mut bg, default_opts()) or {
		unsafe { err.free() }
		assert false
		return
	}

	// Nil callback rejected.
	mut got_nil_err := false
	mut reg_nil := ctx.on_cancel(unsafe { nil }, unsafe { nil }) or {
		got_nil_err = true
		assert errors.code_of(err) == err_invalid_input
		unsafe { err.free() }
		CancellationRegistration{}
	}
	assert got_nil_err
	reg_nil.close()

	// Unregister before cancel -> 0 calls.
	mut probe1 := &CallbackProbe{}
	mut reg1 := ctx.on_cancel(probe_cb, voidptr(probe1)) or {
		unsafe { err.free() }
		unsafe { free(probe1) }
		assert false
		return
	}
	assert reg1.is_active()
	reg1.close()
	reg1.close()
	assert !reg1.is_active()

	cancel.cancel()
	assert probe1.calls == 0
	unsafe { free(probe1) }

	cancel.close()
	ctx.destroy()
}

fn run_reentrant_close_check(mut ctx Context, mut cancel Cancel) {
	mut probe2 := &CallbackProbe{
		close_self: true
	}
	r2 := ctx.on_cancel(probe_cb, voidptr(probe2)) or {
		unsafe { err.free() }
		unsafe { free(probe2) }
		assert false
		return
	}
	probe2.reg = r2
	assert probe2.reg.is_active()

	cancel.cancel()
	assert probe2.calls == 1
	assert !probe2.reg.is_active()
	unsafe { free(probe2) }
}

fn test_registration_reentrant_close() {
	mut bg := background()
	mut ctx, mut cancel := with_cancel(mut bg, default_opts()) or {
		unsafe { err.free() }
		assert false
		return
	}
	run_reentrant_close_check(mut ctx, mut cancel)
	cancel.close()
	ctx.destroy()
}

fn test_registration_already_done() {
	mut bg := background()
	mut ctx, mut cancel := with_cancel(mut bg, default_opts()) or {
		unsafe { err.free() }
		assert false
		return
	}
	cancel.cancel()

	// Registering on already-done context fires immediately outside lock and returns inactive reg.
	mut probe3 := &CallbackProbe{}
	mut reg3 := ctx.on_cancel(probe_cb, voidptr(probe3)) or {
		unsafe { err.free() }
		unsafe { free(probe3) }
		assert false
		return
	}
	assert probe3.calls == 1
	assert probe3.last_cause == err_canceled
	assert !reg3.is_active()
	unsafe { free(probe3) }
	reg3.close()

	cancel.close()
	ctx.destroy()
}

fn test_capacity_limits_callbacks_and_children() {
	mut bg := background()
	opts := ContextOptions{
		max_callbacks: 1
		max_children:  1
	}
	mut p, mut p_cancel := with_cancel(mut bg, opts) or {
		unsafe { err.free() }
		assert false
		return
	}

	mut probe := CallbackProbe{}
	mut r1 := p.on_cancel(probe_cb, voidptr(&probe)) or {
		unsafe { err.free() }
		assert false
		return
	}
	if _ := p.on_cancel(probe_cb, voidptr(&probe)) {
		assert false, 'expected err_limit_exceeded for max_callbacks'
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		unsafe { err.free() }
	}

	mut c1, mut c1_cancel := with_cancel(mut p, opts) or {
		unsafe { err.free() }
		assert false
		return
	}
	if _, _ := with_cancel(mut p, opts) {
		assert false, 'expected err_limit_exceeded for max_children'
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		unsafe { err.free() }
	}

	// Closing r1 frees callback slot for reuse.
	r1.close()
	mut r2 := p.on_cancel(probe_cb, voidptr(&probe)) or {
		unsafe { err.free() }
		assert false
		return
	}
	r2.close()

	c1_cancel.close()
	c1.destroy()
	p_cancel.close()
	p.destroy()
}

struct ReentrantCancelProbe {
mut:
	calls  int
	cancel &Cancel = unsafe { nil }
}

fn reentrant_cancel_close_cb(_ int, ud voidptr) {
	if ud == unsafe { nil } {
		return
	}
	mut p := unsafe { &ReentrantCancelProbe(ud) }
	p.calls++
	if p.cancel != unsafe { nil } {
		p.cancel.close()
	}
}

fn test_cancel_reentrant_close_no_double_free() {
	mut bg := background()
	mut ctx, mut cancel := with_cancel(mut bg, default_opts()) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut probe := &ReentrantCancelProbe{
		cancel: &cancel
	}
	mut reg := ctx.on_cancel(reentrant_cancel_close_cb, voidptr(probe)) or {
		unsafe { err.free() }
		unsafe { free(probe) }
		assert false
		return
	}
	cancel.close()
	cancel.close()
	assert probe.calls == 1
	assert ctx.is_done()
	reg.close()
	ctx.destroy()
	unsafe { free(probe) }
}

struct CrossThreadProbe {
mut:
	mtx      &sync.Mutex = unsafe { nil }
	cancel   Cancel
	started  int
	finished int
}

fn cross_thread_slow_cb(_ int, ud voidptr) {
	if ud == unsafe { nil } {
		return
	}
	mut p := unsafe { &CrossThreadProbe(ud) }
	p.mtx.lock()
	p.started = 1
	p.mtx.unlock()
	time.sleep(30 * time.millisecond)
	p.mtx.lock()
	p.finished = 1
	p.mtx.unlock()
}

fn cross_thread_cancel_worker(ud voidptr) {
	mut p := unsafe { &CrossThreadProbe(ud) }
	p.cancel.cancel()
}

fn test_registration_close_quiescence_cross_thread() {
	mut bg := background()
	mut ctx, cancel := with_cancel(mut bg, default_opts()) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut probe := &CrossThreadProbe{
		mtx:    sync.new_mutex()
		cancel: cancel
	}
	mut reg := ctx.on_cancel(cross_thread_slow_cb, voidptr(probe)) or {
		unsafe { err.free() }
		probe.cancel.close()
		ctx.destroy()
		probe.mtx.destroy()
		unsafe { free(probe.mtx) }
		unsafe { free(probe) }
		assert false
		return
	}

	t := spawn cross_thread_cancel_worker(voidptr(probe))
	for {
		probe.mtx.lock()
		started := probe.started
		probe.mtx.unlock()
		if started == 1 {
			break
		}
		time.sleep(100 * time.microsecond)
	}

	reg.close()
	probe.mtx.lock()
	finished := probe.finished
	probe.mtx.unlock()
	assert finished == 1, 'reg.close() must wait for executing callback on another thread to finish'

	t.wait()
	probe.cancel.close()
	ctx.destroy()
	probe.mtx.destroy()
	unsafe { free(probe.mtx) }
	unsafe { free(probe) }
}

fn test_transition_done_deep_chain_iterative() {
	mut bg := background()
	opts := ContextOptions{
		max_callbacks: 1
		max_children:  1
	}
	depth := 2000
	mut ctxs := []Context{cap: depth}
	mut cancels := []Cancel{cap: depth}
	for d in 0 .. depth {
		c, can := if d == 0 {
			with_cancel(mut bg, opts) or {
				unsafe { err.free() }
				assert false
				return
			}
		} else {
			with_cancel(mut ctxs[d - 1], opts) or {
				unsafe { err.free() }
				assert false
				return
			}
		}
		ctxs << c
		cancels << can
	}
	cancels[0].cancel()
	assert ctxs[depth - 1].is_done()
	assert ctxs[depth - 1].cause_code() == err_canceled
	for i := depth - 1; i >= 0; i-- {
		cancels[i].close()
		ctxs[i].destroy()
	}
	if cancels.cap > 0 {
		unsafe { cancels.free() }
	}
	if ctxs.cap > 0 {
		unsafe { ctxs.free() }
	}
}

fn test_bounded_context_helpers() {
	mut fc := FakeClock{
		now: 100
	}
	src := new_monotonic_source(fake_now, voidptr(&fc), 9) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut root := background_with_clock(src) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		root.destroy()
	}

	if _, _ := with_cancel_bounded(mut root, 0, 2) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_options
		unsafe { err.free() }
	}

	mut parent, mut p_cancel := with_deadline_bounded(mut root, 1000, 4, 4) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		p_cancel.close()
		parent.destroy()
	}

	mut child, mut c_cancel := with_timeout_bounded(mut parent, time.Duration(5000), 4,
		4) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		c_cancel.close()
		child.destroy()
	}
	assert (child.deadline_ns() or { u64(0) }) == 1000

	mut sub, mut sub_cancel := with_cancel_bounded(mut child, 2, 2) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		sub_cancel.close()
		sub.destroy()
	}
	p_cancel.cancel()
	assert sub.is_done()
	assert sub.cause_code() == err_canceled
}

struct SiblingRaceArg {
mut:
	ctx   Context
	stop  int
	mtx   &sync.Mutex = unsafe { nil }
	ready int
}

fn sibling_eval_worker(ud voidptr) {
	mut arg := unsafe { &SiblingRaceArg(ud) }
	arg.mtx.lock()
	arg.ready = 1
	arg.mtx.unlock()
	for {
		_ = arg.ctx.cause_code()
		arg.mtx.lock()
		done := arg.stop != 0
		arg.mtx.unlock()
		if done {
			break
		}
	}
}

fn test_concurrent_sibling_release_no_data_race() {
	mut bg := background()
	opts := ContextOptions{
		max_callbacks: 4
		max_children:  4
	}
	mut parent, mut p_cancel := with_cancel(mut bg, opts) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut sib1, mut sib1_cancel := with_cancel(mut parent, opts) or {
		unsafe { err.free() }
		p_cancel.close()
		parent.destroy()
		assert false
		return
	}
	mut arg := &SiblingRaceArg{
		ctx: sib1
		mtx: sync.new_mutex()
	}
	t := spawn sibling_eval_worker(voidptr(arg))
	for {
		arg.mtx.lock()
		rdy := arg.ready
		arg.mtx.unlock()
		if rdy != 0 {
			break
		}
		time.sleep(100 * time.microsecond)
	}

	// Sibling 2 is placed after sib1 in parent.children; destroying sib2 iterates
	// parent.children starting at index 0 (sib1) while worker calls sib1.cause_code().
	for _ in 0 .. 200 {
		mut sib2, mut sib2_cancel := with_cancel(mut parent, opts) or {
			unsafe { err.free() }
			assert false
			break
		}
		sib2_cancel.close()
		sib2.destroy()
	}

	arg.mtx.lock()
	arg.stop = 1
	arg.mtx.unlock()
	t.wait()

	arg.mtx.destroy()
	unsafe { free(arg.mtx) }
	unsafe { free(arg) }
	sib1_cancel.close()
	sib1.destroy()
	p_cancel.close()
	parent.destroy()
}

struct TwoPhaseWatchdogArg {
mut:
	child         Context
	grandchild    Context
	worker_sem    &sync.Semaphore = unsafe { nil }
	saw_child     bool
	saw_grand     bool
	grand_cause   int
	worker_joined bool
}

fn two_phase_child_worker(ud voidptr) {
	mut arg := unsafe { &TwoPhaseWatchdogArg(ud) }
	for !arg.grandchild.is_done() {
		time.sleep(100 * time.microsecond)
	}
	arg.worker_sem.post()
}

fn two_phase_parent_cb(_ int, ud voidptr) {
	if ud == unsafe { nil } {
		return
	}
	mut arg := unsafe { &TwoPhaseWatchdogArg(ud) }
	arg.saw_child = arg.child.is_done()
	arg.saw_grand = arg.grandchild.is_done()
	arg.grand_cause = arg.grandchild.cause_code()
	arg.worker_joined = arg.worker_sem.timed_wait(2 * time.second)
}

fn test_parent_callback_observes_descendants_done_no_deadlock() {
	mut bg := background()
	opts := ContextOptions{
		max_callbacks: 4
		max_children:  4
	}
	mut parent, mut p_cancel := with_cancel(mut bg, opts) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut child, mut c_cancel := with_cancel(mut parent, opts) or {
		unsafe { err.free() }
		p_cancel.close()
		parent.destroy()
		assert false
		return
	}
	mut grand, mut g_cancel := with_cancel(mut child, opts) or {
		unsafe { err.free() }
		c_cancel.close()
		child.destroy()
		p_cancel.close()
		parent.destroy()
		assert false
		return
	}
	mut arg := &TwoPhaseWatchdogArg{
		child:      child
		grandchild: grand
		worker_sem: sync.new_semaphore()
	}
	t := spawn two_phase_child_worker(voidptr(arg))
	mut reg := parent.on_cancel(two_phase_parent_cb, voidptr(arg)) or {
		unsafe { err.free() }
		p_cancel.cancel()
		t.wait()
		arg.worker_sem.destroy()
		unsafe { free(arg.worker_sem) }
		unsafe { free(arg) }
		g_cancel.close()
		grand.destroy()
		c_cancel.close()
		child.destroy()
		p_cancel.close()
		parent.destroy()
		assert false
		return
	}

	p_cancel.cancel()
	t.wait()

	assert arg.saw_child, 'child must be marked done before parent callback executes'
	assert arg.saw_grand, 'grandchild must be marked done before parent callback executes'
	assert arg.grand_cause == err_canceled
	assert arg.worker_joined, 'parent callback waiting on descendant worker must not deadlock'

	reg.close()
	arg.worker_sem.destroy()
	unsafe { free(arg.worker_sem) }
	unsafe { free(arg) }
	g_cancel.close()
	grand.destroy()
	c_cancel.close()
	child.destroy()
	p_cancel.close()
	parent.destroy()
}

fn test_context_options_reject_allocation_overflow_and_gen_exhaustion() {
	// Independent probes without subtracting header overhead: exact division must fail due to +31 overhead.
	div_cbs := int(u64(max_int) / u64(sizeof(CallbackSlot)))
	div_ch := int(u64(max_int) / u64(sizeof(&ContextState)))
	mut bg := background()

	bad_opts := [
		ContextOptions{
			max_callbacks: max_int
			max_children:  1
		},
		ContextOptions{
			max_callbacks: 1
			max_children:  max_int
		},
		ContextOptions{
			max_callbacks: div_cbs
			max_children:  1
		},
		ContextOptions{
			max_callbacks: 1
			max_children:  div_ch
		},
	]!
	for opt in bad_opts {
		if mut c, mut can := with_cancel(mut bg, opt) {
			can.close()
			c.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_options
			unsafe { err.free() }
		}
	}

	// Callback generation ceiling fails closed atomically without wrapping to 0 or mutating slots/ref_count.
	mut ctx, mut cancel := with_cancel(mut bg, default_opts()) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		cancel.close()
		ctx.destroy()
	}
	ctx.state.mtx.lock()
	ctx.state.next_gen = max_u64
	ref_before := ctx.state.ref_count
	ctx.state.mtx.unlock()
	mut probe := CallbackProbe{}
	if mut reg := ctx.on_cancel(probe_cb, voidptr(&probe)) {
		reg.close()
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		unsafe { err.free() }
	}
	ctx.state.mtx.lock()
	assert ctx.state.next_gen == max_u64
	assert ctx.state.ref_count == ref_before
	for i := 0; i < ctx.state.callbacks.len; i++ {
		assert ctx.state.callbacks[i].state == .empty
	}
	ctx.state.mtx.unlock()
}

struct StressCbCounter {
mut:
	mtx             &sync.Mutex = unsafe { nil }
	calls           int
	ready           int
	registered      int
	limit_errs      int
	unexpected_errs int
}

fn stress_cb(_ int, ud voidptr) {
	if ud == unsafe { nil } {
		return
	}
	mut c := unsafe { &StressCbCounter(ud) }
	c.mtx.lock()
	c.calls++
	c.mtx.unlock()
}

struct RegRaceArg {
mut:
	ctx     Context
	counter &StressCbCounter = unsafe { nil }
	iters   int
}

fn reg_unregister_race_worker(ud voidptr) {
	mut arg := unsafe { &RegRaceArg(ud) }
	arg.counter.mtx.lock()
	arg.counter.ready++
	arg.counter.mtx.unlock()
	for _ in 0 .. arg.iters {
		mut reg := arg.ctx.on_cancel(stress_cb, voidptr(arg.counter)) or {
			code := errors.code_of(err)
			unsafe { err.free() }
			arg.counter.mtx.lock()
			if code == err_limit_exceeded {
				arg.counter.limit_errs++
			} else {
				arg.counter.unexpected_errs++
			}
			arg.counter.mtx.unlock()
			continue
		}
		arg.counter.mtx.lock()
		arg.counter.registered++
		arg.counter.mtx.unlock()
		reg.close()
	}
}

fn run_grow_pending_callbacks_check(mut root Context, mut r_cancel Cancel, counter &StressCbCounter) {
	mut regs := []CancellationRegistration{cap: 36}
	for _ in 0 .. 36 {
		r := root.on_cancel(stress_cb, voidptr(counter)) or {
			unsafe { err.free() }
			assert false
			return
		}
		regs << r
	}
	r_cancel.cancel()
	counter.mtx.lock()
	fired := counter.calls
	counter.mtx.unlock()
	assert fired == 36
	for i := 0; i < regs.len; i++ {
		regs[i].close()
	}
	unsafe { regs.free() }
}

fn test_transition_done_grows_pending_callbacks_and_concurrent_reg_race() {
	// Exercise grow_pending_callbacks (> 16 callbacks across tree) with 0 leaks.
	mut bg := background()
	mut root, mut r_cancel := with_cancel(mut bg, ContextOptions{
		max_callbacks: 40
		max_children:  8
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut counter := &StressCbCounter{
		mtx: sync.new_mutex()
	}
	run_grow_pending_callbacks_check(mut root, mut r_cancel, counter)
	r_cancel.close()
	root.destroy()

	// Reset callback counter before concurrent registration/cancel race rounds.
	counter.mtx.lock()
	counter.calls = 0
	counter.mtx.unlock()

	// Concurrent on_cancel + reg.close() racing against parent cancel() across 20 rounds (TSan stress).
	for _ in 0 .. 20 {
		counter.mtx.lock()
		counter.ready = 0
		reg_start := counter.registered
		counter.mtx.unlock()

		mut p, mut p_cancel := with_cancel(mut bg, ContextOptions{
			max_callbacks: 8
			max_children:  4
		}) or {
			unsafe { err.free() }
			assert false
			return
		}
		mut c, mut c_cancel := with_cancel(mut p, ContextOptions{
			max_callbacks: 8
			max_children:  4
		}) or {
			unsafe { err.free() }
			p_cancel.close()
			p.destroy()
			assert false
			return
		}
		mut arg1 := &RegRaceArg{
			ctx:     c
			counter: counter
			iters:   40
		}
		mut arg2 := &RegRaceArg{
			ctx:     c
			counter: counter
			iters:   40
		}
		t1 := spawn reg_unregister_race_worker(voidptr(arg1))
		t2 := spawn reg_unregister_race_worker(voidptr(arg2))
		// Wait until both workers are active and at least one registration ran before canceling.
		for {
			counter.mtx.lock()
			rdy := counter.ready >= 2 && counter.registered > reg_start
			counter.mtx.unlock()
			if rdy {
				break
			}
			time.sleep(50 * time.microsecond)
		}
		p_cancel.cancel()
		t1.wait()
		t2.wait()
		assert c.is_done()
		assert c.cause_code() == err_canceled
		unsafe {
			free(arg1)
			free(arg2)
		}
		c_cancel.close()
		c.destroy()
		p_cancel.close()
		p.destroy()
	}
	counter.mtx.lock()
	assert counter.unexpected_errs == 0
	assert counter.registered >= 20
	assert counter.calls <= counter.registered
	counter.mtx.unlock()
	counter.mtx.destroy()
	unsafe { free(counter.mtx) }
	unsafe { free(counter) }
}
