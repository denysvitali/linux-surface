// SPDX-License-Identifier: GPL-2.0-only
/*
 * Read-only recorder for arch-timer interrupt storms on Surface Pro X.
 *
 * Little cores have stalled under ~560k/s arch_timer (virtual timer, INTID 19)
 * interrupts (2026-10-31, 2026-11-24; see
 * boot-diagnostics/RESULT-20261126-rcu-stall-freeze.md). Only the stalled CPU
 * can read its own timer registers, so this kretprobe samples them around
 * every arch_timer_handler_virt() call: CNTV_CTL/CVAL/CNTVCT on entry and
 * exit, the handler's return value, and the clockevent's next_event against
 * ktime_get(). When a CPU takes more than @threshold timer interrupts within
 * one millisecond it copies the last RING samples and prints them from a
 * work item on another CPU (rate-limited per CPU).
 *
 * It never writes a timer or GIC register and changes no kernel state other
 * than the kretprobe itself; rmmod removes it.
 */
#include <linux/clockchips.h>
#include <linux/kprobes.h>
#include <linux/ktime.h>
#include <linux/module.h>
#include <linux/percpu.h>
#include <linux/printk.h>
#include <linux/atomic.h>
#include <linux/cpumask.h>
#include <linux/smp.h>
#include <linux/string.h>
#include <linux/workqueue.h>
#include <asm/barrier.h>
#include <asm/sysreg.h>

#define RING 16

static unsigned int threshold = 200;
module_param(threshold, uint, 0644);
MODULE_PARM_DESC(threshold, "timer interrupts per 1 ms window that count as a storm");
static unsigned int max_reports = 4;
module_param(max_reports, uint, 0644);
MODULE_PARM_DESC(max_reports, "reports per CPU per load");

struct sample {
	u64 cnt_in, cval_in, cnt_out, cval_out;
	s64 next_event, now;
	u32 ctl_in, ctl_out;
	int ret;
};

struct cpu_state {
	u64 window_start, last_report, total, unhandled;
	u32 window_count, reports;
	unsigned int head;
	struct sample ring[RING];
};

struct entry_data {
	struct clock_event_device *evt;
	u64 cnt, cval;
	u32 ctl;
};

static DEFINE_PER_CPU(struct cpu_state, state);
static u64 ticks_per_ms;

static inline u64 counter(void)
{
	isb();
	return read_sysreg(cntvct_el0);
}

static int entry(struct kretprobe_instance *ri, struct pt_regs *regs)
{
	struct entry_data *d = (struct entry_data *)ri->data;

	/* irqreturn_t handler(int irq, void *dev_id): dev_id is the clockevent. */
	d->evt = (struct clock_event_device *)regs->regs[1];
	d->ctl = read_sysreg(cntv_ctl_el0);
	d->cval = read_sysreg(cntv_cval_el0);
	d->cnt = counter();
	return 0;
}

/* One pending report at a time, printed from process context elsewhere. */
static struct {
	unsigned int cpu;
	u32 window_count;
	u64 total, unhandled;
	struct sample ring[RING];
} snapshot;
static atomic_t snapshot_busy = ATOMIC_INIT(0);

static void print_snapshot(struct work_struct *work)
{
	unsigned int i, cpu = snapshot.cpu;

	pr_warn("spx_timer_storm: cpu%u %u irqs in 1 ms (total %llu, unhandled %llu); last %u samples, oldest first:\n",
		cpu, snapshot.window_count, snapshot.total, snapshot.unhandled, RING);
	for (i = 0; i < RING; i++) {
		struct sample *p = &snapshot.ring[i];

		pr_warn("spx_timer_storm: cpu%u in ctl=%x cval-cnt=%lld | ret=%d out ctl=%x cval-cnt=%lld | next_event-now=%lld ns cnt=%llu\n",
			cpu, p->ctl_in, (s64)(p->cval_in - p->cnt_in),
			p->ret, p->ctl_out, (s64)(p->cval_out - p->cnt_out),
			p->next_event - p->now, p->cnt_out);
	}
	atomic_set(&snapshot_busy, 0);
}
static DECLARE_WORK(snapshot_work, print_snapshot);

static bool report(struct cpu_state *s, unsigned int cpu)
{
	unsigned int i, target;

	if (atomic_cmpxchg(&snapshot_busy, 0, 1))
		return false;
	snapshot.cpu = cpu;
	snapshot.window_count = s->window_count;
	snapshot.total = s->total;
	snapshot.unhandled = s->unhandled;
	for (i = 0; i < RING; i++)
		snapshot.ring[i] = s->ring[(s->head + i) % RING];
	target = cpumask_any_but(cpu_online_mask, cpu);
	if (target >= nr_cpu_ids)
		target = cpu;
	queue_work_on(target, system_percpu_wq, &snapshot_work);
	return true;
}

static int leave(struct kretprobe_instance *ri, struct pt_regs *regs)
{
	struct entry_data *d = (struct entry_data *)ri->data;
	struct cpu_state *s = this_cpu_ptr(&state);
	struct sample *p = &s->ring[s->head];
	unsigned int cpu = smp_processor_id();

	p->ctl_in = d->ctl;
	p->cval_in = d->cval;
	p->cnt_in = d->cnt;
	p->ret = (int)regs_return_value(regs);
	p->ctl_out = read_sysreg(cntv_ctl_el0);
	p->cval_out = read_sysreg(cntv_cval_el0);
	p->cnt_out = counter();
	p->next_event = d->evt ? ktime_to_ns(d->evt->next_event) : 0;
	p->now = ktime_get_ns();
	s->head = (s->head + 1) % RING;
	s->total++;
	if (p->ret == IRQ_NONE)
		s->unhandled++;

	if (p->cnt_out - s->window_start > ticks_per_ms) {
		s->window_start = p->cnt_out;
		s->window_count = 0;
	}
	if (++s->window_count == threshold && s->reports < max_reports &&
	    (!s->last_report || p->cnt_out - s->last_report > 10000 * ticks_per_ms)) {
		if (report(s, cpu)) {
			s->reports++;
			s->last_report = p->cnt_out;
		}
	}
	return 0;
}

static struct kretprobe probe = {
	.kp.symbol_name = "arch_timer_handler_virt",
	.entry_handler = entry,
	.handler = leave,
	.data_size = sizeof(struct entry_data),
	.maxactive = 2 * NR_CPUS,
};

static int __init spx_timer_storm_init(void)
{
	int ret;

	ticks_per_ms = read_sysreg(cntfrq_el0) / 1000;
	if (!ticks_per_ms)
		return -ENODEV;
	ret = register_kretprobe(&probe);
	if (ret)
		return ret;
	pr_info("spx_timer_storm: probing %s, threshold %u/ms\n",
		probe.kp.symbol_name, threshold);
	return 0;
}

static void __exit spx_timer_storm_exit(void)
{
	unregister_kretprobe(&probe);
	flush_work(&snapshot_work);
	pr_info("spx_timer_storm: removed, %d missed probes\n", probe.nmissed);
}

module_init(spx_timer_storm_init);
module_exit(spx_timer_storm_exit);
MODULE_DESCRIPTION("Surface Pro X arch-timer storm recorder (read-only kretprobe)");
MODULE_LICENSE("GPL");
