/* SPDX-License-Identifier: GPL-2.0 */
/*
 * scx_straggler - straggler-aware scheduling for spin-barrier thread pools
 * (CSE 506, Fall 2026, Kishore Jawahar).
 *
 * Starting point: scx_simple.bpf.c from the Linux v7.3 tree
 * (Copyright (c) 2022 Meta Platforms, Tejun Heo, David Vernet; GPL-2.0).
 * Kept from scx_simple: one shared dispatch queue ordered by weighted
 * virtual time (vtime), idle-CPU fast path in select_cpu.
 *
 * Week 1: a uprobe on ggml_barrier() counts arrivals per thread pool with a
 * generation number; a pool member that has not arrived while others have is
 * a straggler.
 *
 * Week 2 (policy bits, chosen by the loader):
 *   slice_ns   slice length for every task (scx_simple: fixed 20 ms)
 *   charge     vtime is charged with measured runtime, not "slice used", so a
 *              spinner whose slice the policy ends is not billed a full slice
 *   D          ops.dispatch moves a queued straggler to the local queue first,
 *              unless its vtime is more than lag_ns ahead of the global vtime
 *              (the fairness bound that replaces the proposal's budget)
 *   T          ops.tick ends an arrived spinner's slice while a straggler of
 *              its pool is queued, so that CPU picks the straggler next
 *   K          (experimental; slowed runs down on Nov 23, kept off) an fexit
 *              program on the uprobe trap handler kicks the arriving thread's
 *              own CPU when a straggler of its pool is queued
 *   "queued straggler" excludes members queued after arriving (spinners the
 *   policy preempted); counting them made threads kick each other at idle.
 */
#include <scx/common.bpf.h>

char _license[] SEC("license") = "GPL";

#define SHARED_DSQ	0
#define MAX_SCAN	32

#define POL_DISPATCH	1	/* D */
#define POL_TICK	2	/* T */
#define POL_KICK	4	/* K */

const volatile u32 n_graph_off = 104;	/* offsetof(struct ggml_threadpool, n_graph) */
const volatile u64 slice_ns = 3000000ULL;	/* 3 ms, close to EEVDF's 2.8 ms on 8 CPUs */
const volatile u64 lag_ns = 20000000ULL;	/* boost only if vtime <= vtime_now + 20 ms */
const volatile u32 policy = POL_DISPATCH | POL_TICK;

static u64 vtime_now;
UEI_DEFINE(uei);

struct pool {
	u32 gen;		/* bumped by the last arrival of each barrier */
	u32 arrived;		/* arrivals in the current generation */
	u32 n;			/* threads in the graph (tp->n_graph & 0xffff) */
	s32 nr_queued;		/* members waiting in a queue (runnable, not running) */
	s32 nr_qa[2];		/* of those, queued after arriving; slot = (gen + 1) & 1 */
};

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 64);
	__type(key, u64);		/* threadpool pointer */
	__type(value, struct pool);
} pools SEC(".maps");

struct member {
	u64 pool;		/* 0 = not a pool member */
	u32 arrived_gen;	/* pool gen + 1 at this thread's last arrival */
	u32 queued;		/* 1 while counted in pool->nr_queued */
	u32 qa_tag;		/* gen + 1 if it was queued after arriving in that gen, else 0 */
	u64 started_at;		/* ktime when the task last started running */
};

struct {
	__uint(type, BPF_MAP_TYPE_TASK_STORAGE);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__type(key, int);
	__type(value, struct member);
} members SEC(".maps");

u64 nr_arrivals, nr_barriers, nr_straggler_runs;	/* week 1 counters */
u64 nr_boosts, nr_lag_denied, nr_tick_yields, nr_kicks;	/* week 2 counters */

/* ------------------------------------------------------------ detection */

SEC("uprobe")
int BPF_UPROBE(on_barrier, void *tp)
{
	struct task_struct *cur = bpf_get_current_task_btf();
	struct pool *pl, zero = {};
	struct member *m;
	u64 key = (u64)tp;
	u32 ng = 0, n, before;

	if (bpf_probe_read_user(&ng, sizeof(ng), tp + n_graph_off))
		return 0;
	n = ng & 0xffff;
	if (n <= 1)			/* single-threaded graph: nothing to wait for */
		return 0;

	pl = bpf_map_lookup_elem(&pools, &key);
	if (!pl) {
		bpf_map_update_elem(&pools, &key, &zero, BPF_NOEXIST);
		pl = bpf_map_lookup_elem(&pools, &key);
		if (!pl)
			return 0;
	}
	m = bpf_task_storage_get(&members, cur, NULL, BPF_LOCAL_STORAGE_GET_F_CREATE);
	if (!m)
		return 0;

	m->pool = key;
	m->arrived_gen = pl->gen + 1;
	pl->n = n;
	before = __sync_fetch_and_add(&pl->arrived, 1);
	__sync_fetch_and_add(&nr_arrivals, 1);
	if (before + 1 >= n) {		/* last arrival: the barrier opens */
		pl->arrived = 0;
		__sync_fetch_and_add(&pl->gen, 1);
		/* nobody has arrived in the new generation yet; reuse its slot */
		pl->nr_qa[(pl->gen + 1) & 1] = 0;
		__sync_fetch_and_add(&nr_barriers, 1);
	}
	return 0;
}

static struct member *member_of(struct task_struct *p)
{
	return bpf_task_storage_get(&members, p, NULL, 0);
}

/* Pool of @m if that pool is waiting at a barrier right now, else NULL. */
static struct pool *waiting_pool(struct member *m)
{
	struct pool *pl;

	if (!m || !m->pool)
		return NULL;
	pl = bpf_map_lookup_elem(&pools, &m->pool);
	if (!pl || !pl->arrived)
		return NULL;
	return pl;
}

/* True if @p belongs to a pool whose current barrier has arrivals, but not @p's. */
static bool is_straggler(struct task_struct *p)
{
	struct member *m = member_of(p);
	struct pool *pl = waiting_pool(m);

	return pl && m->arrived_gen != pl->gen + 1;
}

/*
 * Queued members of @pl that have not arrived at the current barrier. A member
 * that was queued after arriving (e.g. a spinner the policy preempted) is not
 * one, until the barrier opens and it has to run again.
 */
static s32 queued_stragglers(struct pool *pl)
{
	return pl->nr_queued - pl->nr_qa[(pl->gen + 1) & 1];
}

/* True if @m has arrived at its pool's current barrier and a straggler of the pool is queued. */
static bool spinner_should_yield(struct member *m)
{
	struct pool *pl = waiting_pool(m);

	return pl && m->arrived_gen == pl->gen + 1 && queued_stragglers(pl) > 0;
}

/* ------------------------------------------------------------ queue accounting */

static void mark_queued(struct task_struct *p)
{
	struct member *m = member_of(p);
	struct pool *pl;

	u32 tag;

	if (!m || !m->pool || m->queued)
		return;
	pl = bpf_map_lookup_elem(&pools, &m->pool);
	if (!pl)
		return;
	m->queued = 1;
	__sync_fetch_and_add(&pl->nr_queued, 1);
	tag = pl->gen + 1;
	if (m->arrived_gen == tag) {	/* queued after arriving: not a straggler now */
		m->qa_tag = tag;
		__sync_fetch_and_add(&pl->nr_qa[tag & 1], 1);
	} else {
		m->qa_tag = 0;
	}
}

static void mark_unqueued(struct member *m)
{
	struct pool *pl;

	if (!m || !m->queued)
		return;
	m->queued = 0;
	pl = bpf_map_lookup_elem(&pools, &m->pool);
	if (pl) {
		__sync_fetch_and_add(&pl->nr_queued, -1);
		/* only if its generation is still current; older slots get reset */
		if (m->qa_tag && m->qa_tag == pl->gen + 1)
			__sync_fetch_and_add(&pl->nr_qa[m->qa_tag & 1], -1);
	}
	m->qa_tag = 0;
}

/* ------------------------------------------------------------ sched_ext ops */

s32 BPF_STRUCT_OPS(straggler_select_cpu, struct task_struct *p, s32 prev_cpu, u64 wake_flags)
{
	bool is_idle = false;
	s32 cpu = scx_bpf_select_cpu_dfl(p, prev_cpu, wake_flags, &is_idle);

	if (is_idle)
		scx_bpf_dsq_insert(p, SCX_DSQ_LOCAL, slice_ns, 0);
	return cpu;
}

void BPF_STRUCT_OPS(straggler_enqueue, struct task_struct *p, u64 enq_flags)
{
	u64 vtime = p->scx.dsq_vtime;

	/* as scx_simple: an idle task keeps at most one slice of credit */
	if (time_before(vtime, vtime_now - slice_ns))
		vtime = vtime_now - slice_ns;
	mark_queued(p);
	scx_bpf_dsq_insert_vtime(p, SHARED_DSQ, slice_ns, vtime, enq_flags);
}

void BPF_STRUCT_OPS(straggler_dispatch, s32 cpu, struct task_struct *prev)
{
	struct task_struct *p;
	int scanned = 0;

	if (policy & POL_DISPATCH) {
		bpf_for_each(scx_dsq, p, SHARED_DSQ, 0) {
			if (++scanned > MAX_SCAN)
				break;
			if (!is_straggler(p))
				continue;
			/* fairness bound: never boost a task that is already ahead */
			if (time_before(vtime_now + lag_ns, p->scx.dsq_vtime)) {
				__sync_fetch_and_add(&nr_lag_denied, 1);
				continue;
			}
			if (scx_bpf_dsq_move(BPF_FOR_EACH_ITER, p, SCX_DSQ_LOCAL, 0)) {
				__sync_fetch_and_add(&nr_boosts, 1);
				return;
			}
		}
	}
	scx_bpf_dsq_move_to_local(SHARED_DSQ, 0);
}

void BPF_STRUCT_OPS(straggler_tick, struct task_struct *p)
{
	if (!(policy & POL_TICK))
		return;
	if (spinner_should_yield(member_of(p))) {
		scx_bpf_task_set_slice(p, 0);
		__sync_fetch_and_add(&nr_tick_yields, 1);
	}
}

void BPF_STRUCT_OPS(straggler_running, struct task_struct *p)
{
	struct member *m = member_of(p);

	if (time_before(vtime_now, p->scx.dsq_vtime))
		vtime_now = p->scx.dsq_vtime;
	if (m) {
		mark_unqueued(m);
		m->started_at = bpf_ktime_get_ns();
	}
	if (is_straggler(p)) {
		u64 k = __sync_fetch_and_add(&nr_straggler_runs, 1);

		if (!(k & 63))		/* print 1 in 64 to keep trace_pipe readable */
			bpf_printk("scx_straggler: straggler tid=%d running on cpu %d (event %llu)",
				   p->pid, bpf_get_smp_processor_id(), k);
	}
}

void BPF_STRUCT_OPS(straggler_stopping, struct task_struct *p, bool runnable)
{
	struct member *m = member_of(p);
	u64 ran;

	/* charge measured runtime; scx_simple charged slice_ns - p->scx.slice */
	if (m && m->started_at) {
		ran = bpf_ktime_get_ns() - m->started_at;
		m->started_at = 0;
	} else {
		ran = slice_ns > p->scx.slice ? slice_ns - p->scx.slice : 0;
	}
	scx_bpf_task_set_dsq_vtime(p, p->scx.dsq_vtime + scale_by_task_weight_inverse(p, ran));
}

s32 BPF_STRUCT_OPS(straggler_init_task, struct task_struct *p, struct scx_init_task_args *args)
{
	/* create the per-task record up front so running/stopping can time every task */
	bpf_task_storage_get(&members, p, NULL, BPF_LOCAL_STORAGE_GET_F_CREATE);
	return 0;
}

void BPF_STRUCT_OPS(straggler_enable, struct task_struct *p)
{
	scx_bpf_task_set_dsq_vtime(p, vtime_now);
}

s32 BPF_STRUCT_OPS_SLEEPABLE(straggler_init)
{
	return scx_bpf_create_dsq(SHARED_DSQ, -1);
}

void BPF_STRUCT_OPS(straggler_exit, struct scx_exit_info *ei)
{
	UEI_RECORD(uei, ei);
}

/* ------------------------------------------------------------ K: kick at arrival */

/*
 * Runs in the arriving thread's context right after the uprobe program, on the
 * thread's own CPU. uprobe programs cannot call sched_ext kfuncs; tracing
 * programs can call scx_bpf_kick_cpu().
 */
SEC("fexit/handle_swbp")
int BPF_PROG(on_swbp_exit, struct pt_regs *regs)
{
	struct task_struct *cur;

	if (!(policy & POL_KICK))
		return 0;
	cur = bpf_get_current_task_btf();
	if (spinner_should_yield(member_of(cur))) {
		scx_bpf_kick_cpu(bpf_get_smp_processor_id(), SCX_KICK_PREEMPT);
		__sync_fetch_and_add(&nr_kicks, 1);
	}
	return 0;
}

SCX_OPS_DEFINE(straggler_ops,
	       .select_cpu	= (void *)straggler_select_cpu,
	       .enqueue		= (void *)straggler_enqueue,
	       .dispatch	= (void *)straggler_dispatch,
	       .tick		= (void *)straggler_tick,
	       .running		= (void *)straggler_running,
	       .stopping	= (void *)straggler_stopping,
	       .init_task	= (void *)straggler_init_task,
	       .enable		= (void *)straggler_enable,
	       .init		= (void *)straggler_init,
	       .exit		= (void *)straggler_exit,
	       .timeout_ms	= 5000,
	       .name		= "straggler");
