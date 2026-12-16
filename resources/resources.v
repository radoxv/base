// Module resources provides explicit resource limits, atomic quotas, hierarchical
// resource budgets with atomic rollback, and opaque idempotent leases.
// Application-level accounting only; OS hard isolation and physical energy meters are external.
module resources

import sync
import sync.stdatomic
import base.errors

// Fixed implementation ceiling for parent-child budget hierarchy depth.
// A root budget has depth 0; child creation fails when parent.depth + 1 >= max_hierarchy_depth.
pub const max_hierarchy_depth = 32

// Local stable error codes for module resources (4000..4099).
pub const err_invalid_limit = 4001
pub const err_invalid_amount = 4002
pub const err_limit_exceeded = 4003
pub const err_closed = 4004
pub const err_overflow = 4005
pub const err_uninitialized = 4006

// BoundKind distinguishes unset (fail-closed zero value), finite, and explicitly unlimited bounds.
pub enum BoundKind {
	unset
	finite
	unlimited
}

// Limit represents a single explicit resource ceiling or explicit unboundedness.
// Private fields guarantee well-formed construction; zero value Limit{} has kind == .unset and fails validate().
pub struct Limit {
	k   BoundKind
	val u64
}

// finite_limit creates an explicit finite Limit with upper bound max.
pub fn finite_limit(max u64) Limit {
	return Limit{
		k:   .finite
		val: max
	}
}

// unlimited_limit creates an explicitly unlimited Limit.
pub fn unlimited_limit() Limit {
	return Limit{
		k:   .unlimited
		val: 0
	}
}

// kind returns the BoundKind of l.
pub fn (l Limit) kind() BoundKind {
	return l.k
}

// value returns the numeric upper bound (0 when unlimited or unset).
pub fn (l Limit) value() u64 {
	return l.val
}

// validate checks that l is explicitly set and well-formed.
pub fn (l Limit) validate() ! {
	if l.k == .unset {
		return errors.new_literal(err_invalid_limit, .invalid_input, 'unset limit')
	}
	if l.k == .unlimited && l.val != 0 {
		return errors.new_literal(err_invalid_limit, .invalid_input, 'unlimited limit must have zero value')
	}
}

// Limits pairs soft and hard Limit boundaries with invariant soft <= hard.
pub struct Limits {
pub:
	soft Limit
	hard Limit
}

// validate verifies both limits are valid and soft does not exceed hard.
pub fn (l Limits) validate() ! {
	l.soft.validate()!
	l.hard.validate()!
	if l.hard.k == .finite && l.soft.k == .unlimited {
		return errors.new_literal(err_invalid_limit, .invalid_input, 'soft limit cannot be unlimited when hard limit is finite')
	}
	if l.hard.k == .finite && l.soft.k == .finite && l.soft.val > l.hard.val {
		return errors.new_literal(err_invalid_limit, .invalid_input, 'soft limit exceeds hard limit')
	}
}

// CostKind explicitly distinguishes unavailable (zero value), estimated, and measured resource costs.
// Absence (.unavailable) must never be conflated with 0.
pub enum CostKind {
	unavailable
	estimated
	measured
}

// Cost tags a numeric resource quantity with its provenance. Private fields enforce constructor invariants.
pub struct Cost {
	k   CostKind
	val u64
}

// measured_cost constructs a Cost tagged as directly measured.
pub fn measured_cost(amount u64) Cost {
	return Cost{
		k:   .measured
		val: amount
	}
}

// estimated_cost constructs a Cost tagged as an estimate.
pub fn estimated_cost(amount u64) Cost {
	return Cost{
		k:   .estimated
		val: amount
	}
}

// unavailable_cost constructs an explicit unavailable Cost (distinct from measured 0).
pub fn unavailable_cost() Cost {
	return Cost{
		k:   .unavailable
		val: 0
	}
}

// kind returns the provenance CostKind.
pub fn (c Cost) kind() CostKind {
	return c.k
}

// amount returns the quantity when measured/estimated, or none when unavailable.
pub fn (c Cost) amount() ?u64 {
	if c.k == .unavailable {
		return none
	}
	return c.val
}

// is_available reports whether c carries a measured or estimated amount.
pub fn (c Cost) is_available() bool {
	return c.k != .unavailable
}

// Quota is an atomic resource counter preventing oversubscription via sync.stdatomic CAS.
// Non-copyable by contract (pass by &Quota / mut Quota; copying forks the counter).
// Zero value Quota{} has limit.kind() == .unset and fails operations with err_uninitialized.
// Value struct (0 heap allocations); thread-safe when shared by pointer/reference.
pub struct Quota {
	lim Limit
mut:
	cur u64
}

// new_quota constructs a Quota from an explicit valid Limit.
pub fn new_quota(limit Limit) !Quota {
	limit.validate()!
	return Quota{
		lim: limit
		cur: 0
	}
}

// try_acquire atomically reserves amount without waiting for quota availability.
// Returns true if reserved, false if insufficient remaining quota, or error on amount == 0,
// uninitialized Quota, or u64 overflow. State unchanged on false/error.
pub fn (mut q Quota) try_acquire(amount u64) !bool {
	if q.lim.k == .unset {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized quota')
	}
	if amount == 0 {
		return errors.new_literal(err_invalid_amount, .invalid_input, 'amount must be positive')
	}
	for {
		cur := stdatomic.load_u64(&q.cur)
		if q.lim.k == .finite && (cur >= q.lim.val || amount > q.lim.val - cur) {
			return false
		}
		if amount > max_u64 - cur {
			return errors.new_literal(err_overflow, .invalid_input, 'quota overflow')
		}
		if stdatomic.compare_and_swap_u64(&q.cur, cur, cur + amount) {
			return true
		}
	}
	return false
}

// release atomically returns amount to the quota.
// Rejects amount == 0, uninitialized Quota, or amount > used (state unchanged).
pub fn (mut q Quota) release(amount u64) ! {
	if q.lim.k == .unset {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized quota')
	}
	if amount == 0 {
		return errors.new_literal(err_invalid_amount, .invalid_input, 'amount must be positive')
	}
	for {
		cur := stdatomic.load_u64(&q.cur)
		if amount > cur {
			return errors.new_literal(err_invalid_amount, .invalid_input, 'release amount exceeds used quota')
		}
		if stdatomic.compare_and_swap_u64(&q.cur, cur, cur - amount) {
			return
		}
	}
}

// used returns the current atomically observed reserved amount.
pub fn (q &Quota) used() u64 {
	return stdatomic.load_u64(&q.cur)
}

// remaining returns the remaining capacity for finite limits, or none for unlimited/unset.
pub fn (q &Quota) remaining() ?u64 {
	if q.lim.k != .finite {
		return none
	}
	u := stdatomic.load_u64(&q.cur)
	if u >= q.lim.val {
		return u64(0)
	}
	return q.lim.val - u
}

// limit returns the configured Limit.
pub fn (q &Quota) limit() Limit {
	return q.lim
}

// BudgetOptions explicitly configures a Budget's soft/hard Limits and active lease capacity.
// Both limits (valid) and max_active_leases (> 0) must be provided (fail-closed).
pub struct BudgetOptions {
pub:
	limits            Limits
	max_active_leases int
}

// validate verifies BudgetOptions are explicit and valid.
pub fn (o BudgetOptions) validate() ! {
	o.limits.validate()!
	if o.max_active_leases <= 0 {
		return errors.new_literal(err_invalid_limit, .invalid_input, 'max_active_leases must be positive')
	}
	// Guard V managed-array byte-size calculation (cap * sizeof(LeaseSlot) + 31 <= max_int).
	max_slots := (u64(max_int) - u64(31)) / u64(sizeof(LeaseSlot))
	if u64(o.max_active_leases) > max_slots {
		return errors.new_literal(err_invalid_limit, .invalid_input, 'max_active_leases exceeds allocation limit')
	}
}

struct LeaseSlot {
mut:
	generation u64
	amount     u64
	next_free  int
	active     bool
}

struct BudgetState {
mut:
	mtx           &sync.Mutex = unsafe { nil }
	limits        Limits
	used          u64
	active_leases u64
	closed        bool
	ref_count     u64
	depth         int
	chain_len     int
	parent        &BudgetState = unsafe { nil }
	ancestors     [max_hierarchy_depth]&BudgetState
	next_gen      u64
	free_head     int
	next_virgin   int
	slots         []LeaseSlot
}

// Budget manages hierarchical resource reservations with atomic multi-level rollback.
// Single owner per handle (do not copy Budget values); thread-safe across shared operations.
// Call close() to stop new acquisitions and destroy() to release owner handle under -gc none.
// Underlying BudgetState stays alive until the owner handle, every issued Lease, and every child
// Budget have released their references.
pub struct Budget {
mut:
	state &BudgetState = unsafe { nil }
}

// Lease is an opaque single-owner handle representing one active reservation.
// Semantic copying is forbidden by contract (not enforced statically by V):
// - Repeated close() on the same Lease variable is strictly idempotent.
// - Closing an unclosed single-owner Lease after budget.close() or budget.destroy() is safe
//   because the Lease holds a reference to BudgetState until close() runs.
// - Accidental alias copies closed while BudgetState is still alive return quota at most once
//   (generation-checked); closing a stale alias AFTER BudgetState has already been freed by
//   both budget.destroy() and the original lease.close() is undefined.
// Zero per-lease heap allocations.
pub struct Lease {
mut:
	state      &BudgetState = unsafe { nil }
	slot       int
	generation u64
	reserved   u64
}

fn release_budget_state(st_in &BudgetState) {
	mut cur := unsafe { st_in }
	for cur != unsafe { nil } {
		parent := cur.parent
		if stdatomic.fetch_sub_u64(&cur.ref_count, 1) != 1 {
			break
		}
		cur.mtx.destroy()
		unsafe { free(cur.mtx) }
		if cur.slots.cap > 0 {
			unsafe { cur.slots.free() }
		}
		unsafe { free(cur) }
		cur = parent
	}
}

@[inline]
fn lock_ancestors(st &BudgetState) {
	count := st.chain_len
	anc := unsafe { &st.ancestors[0] }
	for i := 0; i < count; i++ {
		unsafe { anc[i].mtx.lock() }
	}
}

@[inline]
fn unlock_ancestors(st &BudgetState) {
	anc := unsafe { &st.ancestors[0] }
	for i := st.chain_len - 1; i >= 0; i-- {
		unsafe { anc[i].mtx.unlock() }
	}
}

// new_budget creates a root Budget with explicit BudgetOptions.
pub fn new_budget(opts BudgetOptions) !Budget {
	opts.validate()!
	mut st := &BudgetState{
		mtx:           sync.new_mutex()
		limits:        opts.limits
		used:          0
		active_leases: 0
		closed:        false
		ref_count:     1
		depth:         0
		chain_len:     1
		parent:        unsafe { nil }
		ancestors:     unsafe { [max_hierarchy_depth]&BudgetState{} }
		next_gen:      1
		free_head:     -1
		next_virgin:   0
		slots:         []LeaseSlot{len: opts.max_active_leases, cap: opts.max_active_leases}
	}
	st.ancestors[0] = st
	return Budget{
		state: st
	}
}

// new_child_budget creates a child Budget hierarchically bounded by parent.
// Fails if parent is uninitialized, closed, or parent.depth + 1 >= max_hierarchy_depth.
pub fn new_child_budget(mut parent Budget, opts BudgetOptions) !Budget {
	opts.validate()!
	if parent.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized parent budget')
	}
	parent.state.mtx.lock()
	if parent.state.closed {
		parent.state.mtx.unlock()
		return errors.new_literal(err_closed, .closed, 'parent budget is closed')
	}
	if parent.state.depth + 1 >= max_hierarchy_depth {
		parent.state.mtx.unlock()
		return errors.new_literal(err_overflow, .limit_exceeded, 'budget hierarchy depth exceeded')
	}
	child_depth := parent.state.depth + 1
	stdatomic.fetch_add_u64(&parent.state.ref_count, 1)
	parent.state.mtx.unlock()
	mut st := &BudgetState{
		mtx:           sync.new_mutex()
		limits:        opts.limits
		used:          0
		active_leases: 0
		closed:        false
		ref_count:     1
		depth:         child_depth
		chain_len:     child_depth + 1
		parent:        parent.state
		ancestors:     unsafe { [max_hierarchy_depth]&BudgetState{} }
		next_gen:      1
		free_head:     -1
		next_virgin:   0
		slots:         []LeaseSlot{len: opts.max_active_leases, cap: opts.max_active_leases}
	}
	for i := 0; i < child_depth; i++ {
		st.ancestors[i] = parent.state.ancestors[i]
	}
	st.ancestors[child_depth] = st
	return Budget{
		state: st
	}
}

fn (mut b Budget) acquire_impl(amount u64, fail_on_limit bool) !(Lease, bool) {
	if b.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized budget')
	}
	if amount == 0 {
		return errors.new_literal(err_invalid_amount, .invalid_input, 'amount must be positive')
	}
	mut leaf := b.state
	count := leaf.chain_len
	anc := unsafe { &leaf.ancestors[0] }
	lock_ancestors(leaf)
	for i := 0; i < count; i++ {
		node := unsafe { anc[i] }
		if node.closed {
			unlock_ancestors(leaf)
			return errors.new_literal(err_closed, .closed, 'budget is closed')
		}
		if node.limits.hard.k == .finite
			&& (node.used >= node.limits.hard.val || amount > node.limits.hard.val - node.used) {
			unlock_ancestors(leaf)
			if fail_on_limit {
				return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'budget hard limit exceeded')
			}
			return Lease{}, false
		}
		if amount > max_u64 - node.used {
			unlock_ancestors(leaf)
			return errors.new_literal(err_overflow, .invalid_input, 'budget usage overflow')
		}
	}
	if leaf.next_gen == max_u64 {
		unlock_ancestors(leaf)
		return errors.new_literal(err_overflow, .limit_exceeded, 'lease generation exhausted')
	}
	mut slot_idx := -1
	if leaf.free_head >= 0 {
		slot_idx = leaf.free_head
		leaf.free_head = leaf.slots[slot_idx].next_free
	} else if leaf.next_virgin < leaf.slots.len {
		slot_idx = leaf.next_virgin
		leaf.next_virgin++
	} else {
		unlock_ancestors(leaf)
		if fail_on_limit {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'active lease capacity exceeded')
		}
		return Lease{}, false
	}
	for i := 0; i < count; i++ {
		unsafe {
			anc[i].used += amount
		}
	}
	gen := leaf.next_gen
	leaf.next_gen++
	leaf.slots[slot_idx] = LeaseSlot{
		generation: gen
		amount:     amount
		next_free:  -1
		active:     true
	}
	leaf.active_leases++
	stdatomic.fetch_add_u64(&leaf.ref_count, 1)
	unlock_ancestors(leaf)
	return Lease{
		state:      leaf
		slot:       slot_idx
		generation: gen
		reserved:   amount
	}, true
}

// acquire atomically reserves amount across this budget and all ancestors (locking root-to-leaf).
// On failure at any level, all levels remain unchanged (all-or-nothing rollback).
pub fn (mut b Budget) acquire(amount u64) !Lease {
	lease, _ := b.acquire_impl(amount, true)!
	return lease
}

// try_acquire attempts an immediate reservation without waiting for quota availability
// (acquires brief internal mutexes in root-to-leaf order).
// Returns (Lease{}, false) when hard limit or active lease slots are full;
// returns error on invalid amount, uninitialized, closed, or overflow.
pub fn (mut b Budget) try_acquire(amount u64) !(Lease, bool) {
	return b.acquire_impl(amount, false)
}

// used returns the currently reserved amount on this budget (0 on uninitialized).
pub fn (b &Budget) used() u64 {
	if b.state == unsafe { nil } {
		return 0
	}
	b.state.mtx.lock()
	u := b.state.used
	b.state.mtx.unlock()
	return u
}

// remaining returns remaining hard capacity for finite budgets, or none for unlimited/uninitialized.
pub fn (b &Budget) remaining() ?u64 {
	if b.state == unsafe { nil } || b.state.limits.hard.k != .finite {
		return none
	}
	b.state.mtx.lock()
	u := b.state.used
	lim := b.state.limits.hard.val
	b.state.mtx.unlock()
	if u >= lim {
		return u64(0)
	}
	return lim - u
}

// is_over_soft_limit reports whether used() strictly exceeds the configured finite soft limit.
pub fn (b &Budget) is_over_soft_limit() bool {
	if b.state == unsafe { nil } || b.state.limits.soft.k != .finite {
		return false
	}
	b.state.mtx.lock()
	over := b.state.used > b.state.limits.soft.val
	b.state.mtx.unlock()
	return over
}

// active_leases returns the number of unclosed leases directly issued by this budget.
pub fn (b &Budget) active_leases() u64 {
	if b.state == unsafe { nil } {
		return 0
	}
	b.state.mtx.lock()
	n := b.state.active_leases
	b.state.mtx.unlock()
	return n
}

// is_closed reports whether this budget has been closed (or is uninitialized).
pub fn (b &Budget) is_closed() bool {
	if b.state == unsafe { nil } {
		return true
	}
	b.state.mtx.lock()
	c := b.state.closed
	b.state.mtx.unlock()
	return c
}

// close marks the budget closed idempotently, rejecting future acquisitions while
// keeping outstanding leases releasable.
pub fn (mut b Budget) close() {
	if b.state == unsafe { nil } {
		return
	}
	b.state.mtx.lock()
	b.state.closed = true
	b.state.mtx.unlock()
}

// destroy closes the budget and releases the owner handle's reference idempotently.
// Underlying memory is freed once all outstanding leases and child budgets also release.
pub fn (mut b Budget) destroy() {
	if b.state == unsafe { nil } {
		return
	}
	mut st := b.state
	b.state = unsafe { nil }
	st.mtx.lock()
	st.closed = true
	st.mtx.unlock()
	release_budget_state(st)
}

// amount returns the reserved resource quantity carried by this lease.
pub fn (l Lease) amount() u64 {
	return l.reserved
}

// is_active reports whether this owned lease slot is still active (false after close()).
// Must not be called on a stale alias copy after the owning BudgetState has been freed.
pub fn (l Lease) is_active() bool {
	if l.state == unsafe { nil } {
		return false
	}
	l.state.mtx.lock()
	active := l.slot >= 0 && l.slot < l.state.slots.len
		&& l.state.slots[l.slot].active && l.state.slots[l.slot].generation == l.generation
	l.state.mtx.unlock()
	return active
}

// close releases the reserved resource back to the owning budget and all ancestors.
// Strictly idempotent on the same Lease receiver; zeroes the receiver before returning.
pub fn (mut l Lease) close() {
	if l.state == unsafe { nil } {
		return
	}
	mut st := l.state
	slot := l.slot
	gen := l.generation
	l = Lease{}

	count := st.chain_len
	anc := unsafe { &st.ancestors[0] }
	lock_ancestors(st)
	mut released := false
	if slot >= 0 && slot < st.slots.len {
		mut s := unsafe { &st.slots[slot] }
		if s.active && s.generation == gen {
			amt := s.amount
			s.active = false
			s.amount = 0
			s.next_free = st.free_head
			st.free_head = slot
			st.active_leases--
			for i := 0; i < count; i++ {
				unsafe {
					anc[i].used -= amt
				}
			}
			released = true
		}
	}
	unlock_ancestors(st)
	if released {
		release_budget_state(st)
	}
}

// release returns this lease's reservation; it is an alias for close().
pub fn (mut l Lease) release() {
	l.close()
}
