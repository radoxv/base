module resources

import sync.stdatomic
import base.errors

fn test_limit_and_limits_validation() {
	unset := Limit{}
	assert unset.kind() == .unset
	assert unset.value() == 0
	if _ := unset.validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_limit
		unsafe { err.free() }
	}

	bad_unlim := Limit{
		k:   .unlimited
		val: 5
	}
	if _ := bad_unlim.validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_limit
		unsafe { err.free() }
	}

	f0 := finite_limit(0)
	f100 := finite_limit(100)
	u := unlimited_limit()
	f0.validate() or {
		unsafe { err.free() }
		assert false
		return
	}
	f100.validate() or {
		unsafe { err.free() }
		assert false
		return
	}
	u.validate() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert f100.kind() == .finite
	assert f100.value() == 100
	assert u.kind() == .unlimited
	assert u.value() == 0

	bad_soft_gt := Limits{
		soft: finite_limit(200)
		hard: finite_limit(100)
	}
	if _ := bad_soft_gt.validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_limit
		unsafe { err.free() }
	}

	bad_soft_unlim := Limits{
		soft: unlimited_limit()
		hard: finite_limit(100)
	}
	if _ := bad_soft_unlim.validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_limit
		unsafe { err.free() }
	}

	good_soft_finite_hard_unlim := Limits{
		soft: finite_limit(50)
		hard: unlimited_limit()
	}
	good_soft_finite_hard_unlim.validate() or {
		unsafe { err.free() }
		assert false
		return
	}

	good_both_unlim := Limits{
		soft: unlimited_limit()
		hard: unlimited_limit()
	}
	good_both_unlim.validate() or {
		unsafe { err.free() }
		assert false
		return
	}
}

fn test_cost_constructors() {
	c0 := Cost{}
	cu := unavailable_cost()
	assert c0.kind() == .unavailable
	assert cu.kind() == .unavailable
	assert !cu.is_available()
	if _ := cu.amount() {
		assert false
	}

	cm0 := measured_cost(0)
	assert cm0.kind() == .measured
	assert cm0.is_available()
	assert cm0.amount() or {
		assert false
		return
	} == 0

	ce := estimated_cost(42)
	assert ce.kind() == .estimated
	assert ce.is_available()
	assert ce.amount() or {
		assert false
		return
	} == 42
}

fn alloc_quota(q Quota) &Quota {
	mut p := &Quota{}
	unsafe {
		*p = q
	}
	return p
}

fn alloc_budget(b Budget) &Budget {
	mut p := &Budget{}
	unsafe {
		*p = b
	}
	return p
}

fn test_quota_basic_boundaries_and_errors() {
	mut q0 := &Quota{}
	defer {
		unsafe { free(q0) }
	}
	assert q0.limit().kind() == .unset
	assert q0.used() == 0
	if _ := q0.remaining() {
		assert false
	}
	if _ := q0.try_acquire(1) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		unsafe { err.free() }
	}
	if _ := q0.release(1) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		unsafe { err.free() }
	}

	if _ := new_quota(Limit{}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_limit
		unsafe { err.free() }
	}

	q_val := new_quota(finite_limit(100)) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut q := alloc_quota(q_val)
	defer {
		unsafe { free(q) }
	}
	if _ := q.try_acquire(0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_amount
		unsafe { err.free() }
	}
	if _ := q.release(0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_amount
		unsafe { err.free() }
	}

	ok1 := q.try_acquire(60) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert ok1
	assert q.used() == 60
	assert q.remaining() or {
		assert false
		return
	} == 40

	ok2 := q.try_acquire(60) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert !ok2
	assert q.used() == 60
	assert q.remaining() or {
		assert false
		return
	} == 40

	if _ := q.release(70) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_amount
		unsafe { err.free() }
	}
	assert q.used() == 60

	q.release(60) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert q.used() == 0
	assert q.remaining() or {
		assert false
		return
	} == 100

	qu_val := new_quota(unlimited_limit()) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut qu := alloc_quota(qu_val)
	defer {
		unsafe { free(qu) }
	}
	if _ := qu.remaining() {
		assert false
	}
	assert qu.try_acquire(max_u64 - 10) or {
		unsafe { err.free() }
		assert false
		return
	}
	if _ := qu.try_acquire(11) {
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		unsafe { err.free() }
	}
	assert qu.used() == max_u64 - 10
	assert qu.try_acquire(10) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert qu.used() == max_u64
}

fn quota_worker(q_in &Quota, iters int) {
	mut q := unsafe { q_in }
	for _ in 0 .. iters {
		acquired := q.try_acquire(3) or {
			unsafe { err.free() }
			continue
		}
		assert q.used() <= 6
		if acquired {
			q.release(3) or { unsafe { err.free() } }
		}
	}
}

fn test_quota_concurrent_contention() {
	q_val := new_quota(finite_limit(6)) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut q := alloc_quota(q_val)
	defer {
		unsafe { free(q) }
	}
	mut threads := []thread{cap: 4}
	for _ in 0 .. 4 {
		threads << spawn quota_worker(q, 200)
	}
	for t in threads {
		t.wait()
	}
	unsafe { threads.free() }
	assert q.used() == 0
	assert q.remaining() or {
		assert false
		return
	} == 6
}

fn test_budget_options_and_uninitialized() {
	bad_opts := BudgetOptions{
		limits:            Limits{
			soft: finite_limit(10)
			hard: finite_limit(20)
		}
		max_active_leases: 0
	}
	if _ := bad_opts.validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_limit
		unsafe { err.free() }
	}
	huge_opts := BudgetOptions{
		limits:            Limits{
			soft: finite_limit(10)
			hard: finite_limit(20)
		}
		max_active_leases: max_int
	}
	if _ := huge_opts.validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_limit
		unsafe { err.free() }
	}

	mut b0 := Budget{}
	assert b0.used() == 0
	if _ := b0.remaining() {
		assert false
	}
	assert !b0.is_over_soft_limit()
	assert b0.active_leases() == 0
	assert b0.is_closed()
	if _ := b0.acquire(1) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		unsafe { err.free() }
	}
	if _, _ := b0.try_acquire(1) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		unsafe { err.free() }
	}
	b0.close()
	b0.destroy()
}

fn test_budget_3level_hierarchy_rollback_and_soft_limit() {
	mut root := new_budget(BudgetOptions{
		limits:            Limits{
			soft: finite_limit(60)
			hard: finite_limit(100)
		}
		max_active_leases: 4
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		root.destroy()
	}

	mut mid := new_child_budget(mut root, BudgetOptions{
		limits:            Limits{
			soft: finite_limit(50)
			hard: finite_limit(90)
		}
		max_active_leases: 4
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		mid.destroy()
	}

	mut leaf := new_child_budget(mut mid, BudgetOptions{
		limits:            Limits{
			soft: finite_limit(30)
			hard: finite_limit(80)
		}
		max_active_leases: 2
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		leaf.destroy()
	}

	mut l1 := leaf.acquire(50) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert root.used() == 50
	assert mid.used() == 50
	assert leaf.used() == 50
	assert leaf.is_over_soft_limit()
	assert !mid.is_over_soft_limit()
	assert !root.is_over_soft_limit()
	assert leaf.active_leases() == 1

	// Fails on leaf hard limit (80): all 3 levels unchanged.
	if _ := leaf.acquire(40) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		unsafe { err.free() }
	}
	assert root.used() == 50
	assert mid.used() == 50
	assert leaf.used() == 50
	assert leaf.active_leases() == 1

	// Consume 30 from another child under root so root has 20 left.
	mut sibling := new_child_budget(mut root, BudgetOptions{
		limits:            Limits{
			soft: finite_limit(30)
			hard: finite_limit(50)
		}
		max_active_leases: 2
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		sibling.destroy()
	}
	mut ls := sibling.acquire(30) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert root.used() == 80

	// Fails on root hard limit (100): all levels unchanged.
	if _ := leaf.acquire(25) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		unsafe { err.free() }
	}
	_, ok_try := leaf.try_acquire(25) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert !ok_try
	assert root.used() == 80
	assert mid.used() == 50
	assert leaf.used() == 50

	// Fill leaf's 2nd slot, then verify slot exhaustion rolls back cleanly.
	mut l2 := leaf.acquire(10) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert leaf.active_leases() == 2
	if _ := leaf.acquire(1) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		unsafe { err.free() }
	}
	_, ok_slot := leaf.try_acquire(1) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert !ok_slot
	assert root.used() == 90
	assert mid.used() == 60
	assert leaf.used() == 60

	l2.close()
	l1.close()
	ls.close()
	assert root.used() == 0
	assert mid.used() == 0
	assert leaf.used() == 0
	assert leaf.active_leases() == 0
}

fn test_budget_max_hierarchy_depth_boundary() {
	opts := BudgetOptions{
		limits:            Limits{
			soft: finite_limit(100)
			hard: finite_limit(100)
		}
		max_active_leases: 2
	}
	mut chain := []Budget{cap: max_hierarchy_depth}
	root := new_budget(opts) or {
		unsafe { err.free() }
		assert false
		return
	}
	chain << root
	for i := 1; i < max_hierarchy_depth; i++ {
		child := new_child_budget(mut chain[i - 1], opts) or {
			unsafe { err.free() }
			assert false
			return
		}
		chain << child
	}
	// Depth 31 reached; depth 32 must fail with err_overflow.
	if _ := new_child_budget(mut chain[max_hierarchy_depth - 1], opts) {
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		unsafe { err.free() }
	}

	mut l := chain[max_hierarchy_depth - 1].acquire(25) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert chain[0].used() == 25
	assert chain[max_hierarchy_depth - 1].used() == 25
	l.close()
	assert chain[0].used() == 0

	// Destroy in root-to-leaf order to verify ref-counting keeps parents alive until children destroy.
	for i := 0; i < chain.len; i++ {
		chain[i].destroy()
	}
	unsafe { chain.free() }
}

fn test_lease_release_returns_quota_once() {
	mut budget := new_budget(BudgetOptions{
		limits:            Limits{
			soft: finite_limit(8)
			hard: finite_limit(10)
		}
		max_active_leases: 1
	})!
	defer {
		budget.destroy()
	}
	mut lease := budget.acquire(4)!
	assert budget.used() == 4
	lease.release()
	assert !lease.is_active()
	assert budget.used() == 0
	lease.close()
	lease.release()
	assert budget.used() == 0
	assert budget.active_leases() == 0
}

fn test_lease_lifecycle_idempotence_aliasing_and_destroy_order() {
	opts := BudgetOptions{
		limits:            Limits{
			soft: finite_limit(80)
			hard: finite_limit(100)
		}
		max_active_leases: 2
	}
	mut b := new_budget(opts) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut l := b.acquire(40) or {
		unsafe { err.free() }
		b.destroy()
		assert false
		return
	}
	assert l.amount() == 40
	assert l.is_active()

	// Alias copy closed while BudgetState is still alive returns quota at most once.
	mut alias_l := l
	l.close()
	l.close()
	alias_l.close()
	assert !l.is_active()
	assert l.amount() == 0
	assert b.used() == 0
	assert b.active_leases() == 0

	// Acquire, close budget, verify new acquire rejected, then close lease.
	mut l2 := b.acquire(30) or {
		unsafe { err.free() }
		b.destroy()
		assert false
		return
	}
	b.close()
	assert b.is_closed()
	if _ := b.acquire(10) {
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		unsafe { err.free() }
	}
	if _, _ := b.try_acquire(10) {
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		unsafe { err.free() }
	}
	l2.close()
	assert b.used() == 0
	assert b.active_leases() == 0

	// Acquire on child, destroy both parent and child BEFORE closing lease -> 0 UAF & 0 leaks.
	mut root := new_budget(opts) or {
		unsafe { err.free() }
		b.destroy()
		assert false
		return
	}
	mut child := new_child_budget(mut root, opts) or {
		unsafe { err.free() }
		root.destroy()
		b.destroy()
		assert false
		return
	}
	mut l3 := child.acquire(25) or {
		unsafe { err.free() }
		child.destroy()
		root.destroy()
		b.destroy()
		assert false
		return
	}
	root.destroy()
	child.destroy()
	l3.close()
	l3.close()
	b.destroy()
}

fn budget_worker(b_in &Budget, iters int) {
	mut b := unsafe { b_in }
	for _ in 0 .. iters {
		mut l, ok := b.try_acquire(5) or {
			unsafe { err.free() }
			continue
		}
		assert b.used() <= 15
		if ok {
			l.close()
		}
	}
}

fn test_budget_concurrent_acquire_and_close() {
	mut root := new_budget(BudgetOptions{
		limits:            Limits{
			soft: finite_limit(10)
			hard: finite_limit(15)
		}
		max_active_leases: 4
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		root.destroy()
	}
	child_val := new_child_budget(mut root, BudgetOptions{
		limits:            Limits{
			soft: finite_limit(10)
			hard: finite_limit(15)
		}
		max_active_leases: 4
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut child := alloc_budget(child_val)
	defer {
		child.destroy()
		unsafe { free(child) }
	}

	mut threads := []thread{cap: 4}
	for _ in 0 .. 4 {
		threads << spawn budget_worker(child, 150)
	}
	for t in threads {
		t.wait()
	}
	unsafe { threads.free() }
	assert root.used() == 0
	assert child.used() == 0
	assert child.active_leases() == 0
}

fn test_budget_slot_freelist_churn_and_generation_reuse() {
	cap_slots := 64
	b_val := new_budget(BudgetOptions{
		limits:            Limits{
			soft: finite_limit(10_000)
			hard: finite_limit(10_000)
		}
		max_active_leases: cap_slots
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut b := alloc_budget(b_val)
	defer {
		b.destroy()
		unsafe { free(b) }
	}
	mut held := []Lease{cap: cap_slots}
	defer {
		for i := 0; i < held.len; i++ {
			held[i].close()
		}
		unsafe { held.free() }
	}
	for i := 0; i < cap_slots; i++ {
		l := b.acquire(u64(i + 1)) or {
			unsafe { err.free() }
			assert false
			return
		}
		held << l
	}
	assert b.active_leases() == u64(cap_slots)
	// Full capacity must fail atomically without mutating used or active_leases.
	used_before := b.used()
	if _ := b.acquire(1) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		unsafe { err.free() }
	}
	assert b.used() == used_before
	assert b.active_leases() == u64(cap_slots)

	// Capture an alias of slot 10, close the real lease, reuse the slot, and verify
	// the stale alias cannot release the newly issued lease on that same slot index.
	mut stale_alias := held[10]
	held[10].close()
	mut reused := b.acquire(77) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert reused.is_active()
	stale_alias.close()
	assert reused.is_active()
	assert b.active_leases() == u64(cap_slots)
	held[10] = reused

	// Release even slots, churn 200 acquire/close cycles, then refill all 64 slots.
	for i := 0; i < cap_slots; i += 2 {
		held[i].close()
	}
	assert b.active_leases() == u64(cap_slots / 2)
	for r := 0; r < 200; r++ {
		mut tmp := b.acquire(u64(1 + (r % 9))) or {
			unsafe { err.free() }
			assert false
			return
		}
		assert tmp.is_active()
		tmp.close()
		assert !tmp.is_active()
	}
	for i := 0; i < cap_slots; i += 2 {
		l := b.acquire(u64(i + 100)) or {
			unsafe { err.free() }
			assert false
			return
		}
		held[i] = l
	}
	assert b.active_leases() == u64(cap_slots)
	for i := 0; i < held.len; i++ {
		held[i].close()
	}
	assert b.used() == 0
	assert b.active_leases() == 0
}

fn deep_budget_worker(b_in &Budget, hard u64, iters int, ok_count_in &u64) {
	mut b := unsafe { b_in }
	mut acquired := u64(0)
	for _ in 0 .. iters {
		mut l, ok := b.try_acquire(7) or {
			unsafe { err.free() }
			assert false
			return
		}
		assert b.used() <= hard
		if ok {
			acquired++
			l.close()
		}
	}
	stdatomic.fetch_add_u64(ok_count_in, acquired)
}

fn outliving_lease_closer(l_in &Lease) {
	mut l := unsafe { *l_in }
	l.close()
	l.close()
}

fn concurrent_budget_destroyer(b_in &Budget) {
	mut b := unsafe { b_in }
	b.destroy()
}

fn test_budget_generation_exhaustion_rolls_back_atomically() {
	opts := BudgetOptions{
		limits:            Limits{
			soft: finite_limit(100)
			hard: finite_limit(100)
		}
		max_active_leases: 4
	}
	mut root := new_budget(opts) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut child := new_child_budget(mut root, opts) or {
		unsafe { err.free() }
		root.destroy()
		assert false
		return
	}
	mut l1 := child.acquire(10) or {
		unsafe { err.free() }
		child.destroy()
		root.destroy()
		assert false
		return
	}
	// Force next_gen to ceiling and verify both acquire and try_acquire fail closed atomically.
	child.state.mtx.lock()
	child.state.next_gen = max_u64
	free_before := child.state.free_head
	virgin_before := child.state.next_virgin
	child.state.mtx.unlock()

	if _ := child.acquire(5) {
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		unsafe { err.free() }
	}
	if _, _ := child.try_acquire(5) {
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		unsafe { err.free() }
	}
	assert root.used() == 10
	assert child.used() == 10
	assert child.active_leases() == 1
	child.state.mtx.lock()
	assert child.state.free_head == free_before
	assert child.state.next_virgin == virgin_before
	child.state.mtx.unlock()

	l1.close()
	assert root.used() == 0
	assert child.used() == 0
	child.destroy()
	root.destroy()
}

fn test_budget_concurrent_deep_hierarchy_and_outliving_leases() {
	hard_lim := u64(200)
	opts := BudgetOptions{
		limits:            Limits{
			soft: finite_limit(hard_lim)
			hard: finite_limit(hard_lim)
		}
		max_active_leases: 32
	}
	mut chain := []Budget{cap: max_hierarchy_depth}
	root := new_budget(opts) or {
		unsafe { err.free() }
		assert false
		return
	}
	chain << root
	for i := 1; i < max_hierarchy_depth; i++ {
		c := new_child_budget(mut chain[i - 1], opts) or {
			unsafe { err.free() }
			assert false
			return
		}
		chain << c
	}
	leaf_val := chain[max_hierarchy_depth - 1]
	chain[max_hierarchy_depth - 1] = Budget{}
	mut leaf := alloc_budget(leaf_val)

	// 4 concurrent workers exercising depth-32 precompiled ancestor locking.
	mut ok_count := unsafe { &u64(vcalloc(int(sizeof(u64)))) }
	assert ok_count != unsafe { nil }
	mut workers := []thread{cap: 4}
	for _ in 0 .. 4 {
		workers << spawn deep_budget_worker(leaf, hard_lim, 80, ok_count)
	}
	for t in workers {
		t.wait()
	}
	unsafe { workers.free() }
	assert stdatomic.load_u64(ok_count) == u64(4 * 80)
	unsafe { free(ok_count) }
	assert chain[0].used() == 0
	assert leaf.used() == 0
	assert leaf.active_leases() == 0

	// Acquire 4 leases on the depth-32 leaf, destroy intermediate/root budgets, and race
	// leaf.destroy() simultaneously against 4 threads closing distinct leases (atomic ref_count).
	mut leases := []Lease{cap: 4}
	for i := 0; i < 4; i++ {
		l := leaf.acquire(u64(10 + i)) or {
			unsafe { err.free() }
			assert false
			return
		}
		leases << l
	}
	for i := 0; i < chain.len; i++ {
		chain[i].destroy()
	}
	unsafe { chain.free() }

	mut closers := []thread{cap: 5}
	closers << spawn concurrent_budget_destroyer(leaf)
	for i := 0; i < 4; i++ {
		closers << spawn outliving_lease_closer(unsafe { &leases[i] })
	}
	for t in closers {
		t.wait()
	}
	unsafe {
		closers.free()
		leases.free()
		free(leaf)
	}
}

fn check_finite_budget_near_max_u64(mut b Budget) {
	mut l := b.acquire(10) or {
		unsafe { err.free() }
		assert false
		return
	}
	if _ := b.acquire(max_u64) {
		l.close()
		assert false
		return
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		unsafe { err.free() }
	}
	_, ok := b.try_acquire(max_u64) or {
		unsafe { err.free() }
		l.close()
		assert false
		return
	}
	assert !ok
	assert b.used() == 10
	l.close()
}

fn check_unlimited_budget_u64_overflow(mut ub Budget) {
	mut ul := ub.acquire(max_u64 - 5) or {
		unsafe { err.free() }
		assert false
		return
	}
	if _ := ub.acquire(6) {
		ul.close()
		assert false
		return
	} else {
		assert errors.code_of(err) == err_overflow
		unsafe { err.free() }
	}
	assert ub.used() == max_u64 - 5
	ul.close()
}

fn test_finite_quota_and_budget_near_max_u64_consistency() {
	// Finite Quota: requesting amount > remaining returns false consistently even when used + amount > max_u64.
	q_val := new_quota(finite_limit(100)) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut q := alloc_quota(q_val)
	ok0 := q.try_acquire(max_u64) or {
		unsafe { err.free() }
		unsafe { free(q) }
		assert false
		return
	}
	assert !ok0
	ok1 := q.try_acquire(10) or {
		unsafe { err.free() }
		unsafe { free(q) }
		assert false
		return
	}
	assert ok1
	ok2 := q.try_acquire(max_u64) or {
		unsafe { err.free() }
		unsafe { free(q) }
		assert false
		return
	}
	assert !ok2
	assert q.used() == 10
	unsafe { free(q) }

	// Finite Budget: requesting max_u64 with used > 0 fails with err_limit_exceeded / false, not err_overflow.
	b_val := new_budget(BudgetOptions{
		limits:            Limits{
			soft: finite_limit(50)
			hard: finite_limit(100)
		}
		max_active_leases: 4
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut b := alloc_budget(b_val)
	check_finite_budget_near_max_u64(mut b)
	b.destroy()
	unsafe { free(b) }

	// Unlimited Budget still rejects u64 counter wrap with err_overflow atomically.
	ub_val := new_budget(BudgetOptions{
		limits:            Limits{
			soft: unlimited_limit()
			hard: unlimited_limit()
		}
		max_active_leases: 4
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut ub := alloc_budget(ub_val)
	check_unlimited_budget_u64_overflow(mut ub)
	ub.destroy()
	unsafe { free(ub) }
}

struct ChildRaceStats {
mut:
	acquired        u64
	closed_errs     u64
	unexpected_errs u64
}

fn child_spawn_and_acquire_worker(parent_in &Budget, stats_in &ChildRaceStats, iters int) {
	mut parent := unsafe { parent_in }
	mut stats := unsafe { stats_in }
	opts := BudgetOptions{
		limits:            Limits{
			soft: finite_limit(20)
			hard: finite_limit(50)
		}
		max_active_leases: 4
	}
	for _ in 0 .. iters {
		mut ch := new_child_budget(mut parent, opts) or {
			code := errors.code_of(err)
			unsafe { err.free() }
			if code == err_closed {
				stdatomic.fetch_add_u64(&stats.closed_errs, 1)
			} else {
				stdatomic.fetch_add_u64(&stats.unexpected_errs, 1)
			}
			return
		}
		mut l, ok := ch.try_acquire(10) or {
			code := errors.code_of(err)
			unsafe { err.free() }
			ch.destroy()
			if code == err_closed {
				stdatomic.fetch_add_u64(&stats.closed_errs, 1)
			} else {
				stdatomic.fetch_add_u64(&stats.unexpected_errs, 1)
			}
			return
		}
		ch.destroy()
		if ok {
			stdatomic.fetch_add_u64(&stats.acquired, 1)
			assert l.is_active()
			l.close()
			assert !l.is_active()
		}
	}
}

fn test_budget_concurrent_child_creation_close_and_lease_teardown() {
	mut root := new_budget(BudgetOptions{
		limits:            Limits{
			soft: finite_limit(80)
			hard: finite_limit(100)
		}
		max_active_leases: 16
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut root_ptr := alloc_budget(root)
	mut stats := unsafe { &ChildRaceStats(vcalloc(int(sizeof(ChildRaceStats)))) }
	assert stats != unsafe { nil }
	mut threads := []thread{cap: 4}
	for _ in 0 .. 4 {
		threads << spawn child_spawn_and_acquire_worker(root_ptr, stats, 100_000)
	}
	// Wait until workers have actively acquired leases before closing parent mid-flight.
	for stdatomic.load_u64(&stats.acquired) < u64(4) {
	}
	root_ptr.close()
	for t in threads {
		t.wait()
	}
	unsafe { threads.free() }
	assert stdatomic.load_u64(&stats.unexpected_errs) == 0
	assert stdatomic.load_u64(&stats.acquired) >= u64(4)
	assert stdatomic.load_u64(&stats.closed_errs) >= u64(1)
	unsafe { free(stats) }
	assert root_ptr.used() == 0
	assert root_ptr.active_leases() == 0
	root_ptr.destroy()
	unsafe { free(root_ptr) }
}
