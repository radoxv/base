module resources

import base.errors

const law_seed = u64(0x5EED_4E50_2026_0001)

struct LawRng {
mut:
	state u64
}

fn (mut r LawRng) next_u64() u64 {
	r.state += u64(0x9e3779b97f4a7c15)
	mut z := r.state
	z = (z ^ (z >> 30)) * u64(0xbf58476d1ce4e5b9)
	z = (z ^ (z >> 27)) * u64(0x94d049bb133111eb)
	return z ^ (z >> 31)
}

fn (mut r LawRng) next_int(bound int) int {
	return int(r.next_u64() % u64(bound))
}

fn alloc_law_quota(q Quota) &Quota {
	mut p := &Quota{}
	unsafe {
		*p = q
	}
	return p
}

fn alloc_law_budget(b Budget) &Budget {
	mut p := &Budget{}
	unsafe {
		*p = b
	}
	return p
}

fn test_law_quota_conservation_and_no_oversubscription() {
	mut rng := LawRng{
		state: law_seed
	}
	for _ in 0 .. 20 {
		hard := u64(10 + rng.next_int(500))
		q_val := new_quota(finite_limit(hard)) or {
			unsafe { err.free() }
			assert false
			return
		}
		mut q := alloc_law_quota(q_val)
		mut ref_used := u64(0)
		for _ in 0 .. 100 {
			op := rng.next_int(3)
			amt := u64(rng.next_int(int(hard) + 50))
			if op != 2 {
				if amt == 0 {
					if _ := q.try_acquire(0) {
						assert false
					} else {
						assert errors.code_of(err) == err_invalid_amount
						unsafe { err.free() }
					}
				} else {
					ok := q.try_acquire(amt) or {
						unsafe { err.free() }
						assert false
						return
					}
					expected := amt <= hard - ref_used
					assert ok == expected
					if expected {
						ref_used += amt
					}
				}
			} else {
				if amt == 0 || amt > ref_used {
					if _ := q.release(amt) {
						assert false
					} else {
						assert errors.code_of(err) == err_invalid_amount
						unsafe { err.free() }
					}
				} else {
					q.release(amt) or {
						unsafe { err.free() }
						assert false
						return
					}
					ref_used -= amt
				}
			}
			u := q.used()
			rem := q.remaining() or {
				assert false
				return
			}
			assert u == ref_used
			assert u <= hard
			assert u + rem == hard
		}
		unsafe { free(q) }
	}
}

fn test_law_budget_hierarchical_rollback_and_conservation() {
	mut rng := LawRng{
		state: law_seed ^ u64(0xA5A5_5A5A)
	}
	for _ in 0 .. 10 {
		root_hard := u64(50 + rng.next_int(200))
		mid_hard := u64(30 + rng.next_int(200))
		leaf_hard := u64(20 + rng.next_int(200))
		leaf_slots := 1 + rng.next_int(6)

		mut root := new_budget(BudgetOptions{
			limits:            Limits{
				soft: finite_limit(root_hard / 2)
				hard: finite_limit(root_hard)
			}
			max_active_leases: 16
		}) or {
			unsafe { err.free() }
			assert false
			return
		}
		mut mid := new_child_budget(mut root, BudgetOptions{
			limits:            Limits{
				soft: finite_limit(mid_hard / 2)
				hard: finite_limit(mid_hard)
			}
			max_active_leases: 16
		}) or {
			unsafe { err.free() }
			root.destroy()
			assert false
			return
		}
		leaf_val := new_child_budget(mut mid, BudgetOptions{
			limits:            Limits{
				soft: finite_limit(leaf_hard / 2)
				hard: finite_limit(leaf_hard)
			}
			max_active_leases: leaf_slots
		}) or {
			unsafe { err.free() }
			mid.destroy()
			root.destroy()
			assert false
			return
		}
		mut leaf := alloc_law_budget(leaf_val)

		mut leases := []Lease{cap: leaf_slots}
		mut ref_used := u64(0)

		for _ in 0 .. 120 {
			if leases.len > 0 && rng.next_int(3) == 0 {
				idx := rng.next_int(leases.len)
				amt := leases[idx].amount()
				leases[idx].close()
				leases[idx].close()
				leases[idx] = leases[leases.len - 1]
				leases.delete(leases.len - 1)
				ref_used -= amt
			} else {
				amt := u64(1 + rng.next_int(60))
				can_fit := leases.len < leaf_slots && amt <= root_hard - ref_used
					&& amt <= mid_hard - ref_used && amt <= leaf_hard - ref_used
				if rng.next_int(2) == 0 {
					if l := leaf.acquire(amt) {
						assert can_fit
						leases << l
						ref_used += amt
					} else {
						assert !can_fit
						assert errors.code_of(err) == err_limit_exceeded
						unsafe { err.free() }
					}
				} else {
					l, ok := leaf.try_acquire(amt) or {
						unsafe { err.free() }
						assert false
						return
					}
					assert ok == can_fit
					if ok {
						leases << l
						ref_used += amt
					}
				}
			}

			assert root.used() == ref_used
			assert mid.used() == ref_used
			assert leaf.used() == ref_used
			assert leaf.active_leases() == u64(leases.len)
			assert root.used() + (root.remaining() or { u64(0) }) == root_hard
			assert mid.used() + (mid.remaining() or { u64(0) }) == mid_hard
			assert leaf.used() + (leaf.remaining() or { u64(0) }) == leaf_hard
		}

		for i := 0; i < leases.len; i++ {
			leases[i].close()
		}
		unsafe { leases.free() }
		leaf.destroy()
		unsafe { free(leaf) }
		mid.destroy()
		root.destroy()
	}
}

fn law_concurrent_worker(b_in &Budget, seed u64, iters int) {
	mut b := unsafe { b_in }
	mut rng := LawRng{
		state: seed
	}
	for _ in 0 .. iters {
		amt := u64(1 + rng.next_int(8))
		mut l, ok := b.try_acquire(amt) or {
			unsafe { err.free() }
			continue
		}
		assert b.used() <= 24
		if ok {
			assert l.amount() == amt
			l.close()
		}
	}
}

fn test_law_budget_concurrent_conservation() {
	mut root := new_budget(BudgetOptions{
		limits:            Limits{
			soft: finite_limit(16)
			hard: finite_limit(24)
		}
		max_active_leases: 8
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
			soft: finite_limit(16)
			hard: finite_limit(24)
		}
		max_active_leases: 8
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut child := alloc_law_budget(child_val)
	defer {
		child.destroy()
		unsafe { free(child) }
	}

	mut threads := []thread{cap: 4}
	for i in 0 .. 4 {
		threads << spawn law_concurrent_worker(child, law_seed + u64(i + 1), 150)
	}
	for t in threads {
		t.wait()
	}
	unsafe { threads.free() }
	assert root.used() == 0
	assert child.used() == 0
	assert child.active_leases() == 0
}

fn test_law_budget_deep_hierarchy_differential_oracle() {
	// Independent hierarchical accounting oracle across depths 1, 4, 8, 16, 32 and sibling branches.
	depths := [1, 4, 8, 16, max_hierarchy_depth]!
	mut rng := LawRng{
		state: law_seed ^ u64(0xC0DE_BEEF)
	}
	for depth_len in depths {
		mut hards := []u64{cap: depth_len}
		mut ref_used := []u64{len: depth_len}
		mut chain := []Budget{cap: depth_len}
		leaf_slots := 12
		for d := 0; d < depth_len; d++ {
			h := u64(60 + rng.next_int(140))
			hards << h
			b_opts := BudgetOptions{
				limits:            Limits{
					soft: finite_limit(h / 2)
					hard: finite_limit(h)
				}
				max_active_leases: leaf_slots
			}
			b := if d == 0 {
				new_budget(b_opts) or {
					unsafe { err.free() }
					assert false
					return
				}
			} else {
				new_child_budget(mut chain[d - 1], b_opts) or {
					unsafe { err.free() }
					assert false
					return
				}
			}
			chain << b
		}
		// Attach a sibling off root (when depth_len >= 2) to test shared ancestor contention.
		has_sib := depth_len >= 2
		mut sib := unsafe { &Budget(nil) }
		sib_hard := u64(80)
		mut sib_used := u64(0)
		mut sib_leases := []Lease{cap: 8}
		mut sib_amts := []u64{cap: 8}
		if has_sib {
			sib_val := new_child_budget(mut chain[0], BudgetOptions{
				limits:            Limits{
					soft: finite_limit(40)
					hard: finite_limit(sib_hard)
				}
				max_active_leases: 8
			}) or {
				unsafe { err.free() }
				assert false
				return
			}
			sib = alloc_law_budget(sib_val)
		}

		mut leaf_leases := []Lease{cap: leaf_slots}
		mut leaf_amts := []u64{cap: leaf_slots}
		leaf_idx := depth_len - 1
		for _ in 0 .. 180 {
			act := rng.next_int(4)
			if act == 0 && leaf_leases.len > 0 {
				idx := rng.next_int(leaf_leases.len)
				amt := leaf_amts[idx]
				assert leaf_leases[idx].amount() == amt
				leaf_leases[idx].close()
				leaf_leases[idx] = leaf_leases[leaf_leases.len - 1]
				leaf_leases.delete(leaf_leases.len - 1)
				leaf_amts[idx] = leaf_amts[leaf_amts.len - 1]
				leaf_amts.delete(leaf_amts.len - 1)
				for d := 0; d < depth_len; d++ {
					ref_used[d] -= amt
				}
			} else if act == 1 && has_sib && sib_leases.len > 0 {
				idx := rng.next_int(sib_leases.len)
				amt := sib_amts[idx]
				assert sib_leases[idx].amount() == amt
				sib_leases[idx].close()
				sib_leases[idx] = sib_leases[sib_leases.len - 1]
				sib_leases.delete(sib_leases.len - 1)
				sib_amts[idx] = sib_amts[sib_amts.len - 1]
				sib_amts.delete(sib_amts.len - 1)
				sib_used -= amt
				ref_used[0] -= amt
			} else if act == 2 && has_sib {
				amt := u64(1 + rng.next_int(30))
				can_fit := sib_leases.len < 8 && amt <= sib_hard - sib_used
					&& amt <= hards[0] - ref_used[0]
				l, ok := sib.try_acquire(amt) or {
					unsafe { err.free() }
					assert false
					return
				}
				assert ok == can_fit
				if ok {
					assert l.amount() == amt
					sib_leases << l
					sib_amts << amt
					sib_used += amt
					ref_used[0] += amt
				}
			} else {
				amt := u64(1 + rng.next_int(40))
				mut can_fit := leaf_leases.len < leaf_slots
				for d := 0; d < depth_len && can_fit; d++ {
					if amt > hards[d] - ref_used[d] {
						can_fit = false
					}
				}
				if l := chain[leaf_idx].acquire(amt) {
					assert can_fit
					assert l.amount() == amt
					leaf_leases << l
					leaf_amts << amt
					for d := 0; d < depth_len; d++ {
						ref_used[d] += amt
					}
				} else {
					assert !can_fit
					assert errors.code_of(err) == err_limit_exceeded
					unsafe { err.free() }
				}
			}

			for d := 0; d < depth_len; d++ {
				assert chain[d].used() == ref_used[d]
				rem := chain[d].remaining() or {
					assert false
					return
				}
				assert chain[d].used() + rem == hards[d]
			}
			assert chain[leaf_idx].active_leases() == u64(leaf_leases.len)
			if has_sib {
				assert sib.used() == sib_used
				assert sib.active_leases() == u64(sib_leases.len)
			}
		}

		for i := 0; i < leaf_leases.len; i++ {
			leaf_leases[i].close()
		}
		for i := 0; i < sib_leases.len; i++ {
			sib_leases[i].close()
		}
		for d := 0; d < depth_len; d++ {
			assert chain[d].used() == 0
			assert chain[d].active_leases() == 0
		}
		if has_sib {
			assert sib.used() == 0
			sib.destroy()
			unsafe { free(sib) }
		}
		for d := 0; d < depth_len; d++ {
			chain[d].destroy()
		}
		unsafe {
			leaf_leases.free()
			leaf_amts.free()
			sib_leases.free()
			sib_amts.free()
			chain.free()
			hards.free()
			ref_used.free()
		}
	}
}
