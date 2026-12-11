/* SPDX-License-Identifier: GPL-2.0 */
/*
 * scx_straggler loader (CSE 506, Fall 2026, Kishore Jawahar).
 * Starting point: scx_simple.c from the Linux v7.3 tree (Meta, GPL-2.0).
 *
 * usage: scx_straggler [-p | -x] [-m MODE] [-s SLICE_US] [-l LAG_US] LIBGGML_CPU_SO [N_GRAPH_OFFSET]
 *   -p        probe only: attach the ggml_barrier uprobe, leave the default
 *             scheduler in charge (measures the probe's own cost)
 *   -x        scheduler without the uprobe (plain vtime with the chosen slice)
 *   -m MODE   policy letters: D (dispatch boost), T (tick yield), K (kick at
 *             arrival, experimental), or "none"; default DT
 *   -s US     slice in microseconds; default 3000
 *   -l US     fairness bound for D in microseconds; default 20000
 * Prints counters every second and once more on exit.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <signal.h>
#include <bpf/bpf.h>
#include <bpf/libbpf.h>
#include <scx/common.h>
#include "scx_straggler.bpf.skel.h"

#define POL_DISPATCH	1
#define POL_TICK	2
#define POL_KICK	4

static volatile int exit_req;
static void on_signal(int sig) { exit_req = 1; }

static int parse_mode(const char *s, unsigned *pol)
{
	*pol = 0;
	if (!strcmp(s, "none"))
		return 0;
	for (; *s; s++) {
		if (*s == 'D') *pol |= POL_DISPATCH;
		else if (*s == 'T') *pol |= POL_TICK;
		else if (*s == 'K') *pol |= POL_KICK;
		else return -1;
	}
	return 0;
}

static void print_counters(struct scx_straggler *skel, int probe_only)
{
	printf("arrivals=%llu barriers=%llu straggler_runs=%llu\n",
	       (unsigned long long)skel->bss->nr_arrivals,
	       (unsigned long long)skel->bss->nr_barriers,
	       (unsigned long long)skel->bss->nr_straggler_runs);
	if (!probe_only)
		printf("policy: boosts=%llu lag_denied=%llu tick_yields=%llu kicks=%llu\n",
		       (unsigned long long)skel->bss->nr_boosts,
		       (unsigned long long)skel->bss->nr_lag_denied,
		       (unsigned long long)skel->bss->nr_tick_yields,
		       (unsigned long long)skel->bss->nr_kicks);
	fflush(stdout);
}

int main(int argc, char **argv)
{
	LIBBPF_OPTS(bpf_uprobe_opts, uopts, .func_name = "ggml_barrier");
	struct scx_straggler *skel;
	struct bpf_link *link = NULL, *ulink = NULL;
	int probe_only = 0, no_probe = 0, opt;
	unsigned pol = POL_DISPATCH | POL_TICK;
	unsigned long slice_us = 3000, lag_us = 20000;
	const char *mode = "DT";

	while ((opt = getopt(argc, argv, "pxm:s:l:")) != -1) {
		switch (opt) {
		case 'p': probe_only = 1; break;
		case 'x': no_probe = 1; break;
		case 'm': mode = optarg; break;
		case 's': slice_us = strtoul(optarg, NULL, 0); break;
		case 'l': lag_us = strtoul(optarg, NULL, 0); break;
		default: goto usage;
		}
	}
	if (parse_mode(mode, &pol) || (probe_only && no_probe) || slice_us < 100 || slice_us > 100000)
		goto usage;
	if (!no_probe && optind >= argc)
		goto usage;
	if (no_probe)
		pol = 0;		/* the policy needs the probe's arrival data */

	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);

	skel = SCX_OPS_OPEN(straggler_ops, scx_straggler);
	if (!no_probe && optind + 1 < argc)
		skel->rodata->n_graph_off = strtoul(argv[optind + 1], NULL, 0);
	skel->rodata->slice_ns = slice_us * 1000ULL;
	skel->rodata->lag_ns = lag_us * 1000ULL;
	skel->rodata->policy = pol;
	/*
	 * SCX_OPS_ATTACH attaches every auto-attachable program in the object,
	 * which includes the fexit kick program; keep it detached unless K is on.
	 */
	if (probe_only || !(pol & POL_KICK))
		bpf_program__set_autoattach(skel->progs.on_swbp_exit, false);
	SCX_OPS_LOAD(skel, straggler_ops, scx_straggler, uei);
	if (!probe_only)
		link = SCX_OPS_ATTACH(skel, straggler_ops, scx_straggler);

	if (!no_probe) {
		ulink = bpf_program__attach_uprobe_opts(skel->progs.on_barrier, -1, argv[optind], 0, &uopts);
		if (!ulink) {
			fprintf(stderr, "failed to attach uprobe to ggml_barrier in %s\n", argv[optind]);
			exit_req = 1;
		}
	}
	if (!probe_only && (pol & POL_KICK) && !skel->links.on_swbp_exit) {
		fprintf(stderr, "fexit/handle_swbp is not attached (needed for mode K)\n");
		exit_req = 1;
	}

	if (probe_only)
		printf("scx_straggler: probe only (default scheduler), uprobe on %s:ggml_barrier, n_graph offset %u\n",
		       argv[optind], skel->rodata->n_graph_off);
	else
		printf("scx_straggler: scheduler loaded, mode %s, slice %lu us, lag %lu us, uprobe %s\n",
		       pol ? mode : "none", slice_us, lag_us, no_probe ? "off" : argv[optind]);

	while (!exit_req && (probe_only || !UEI_EXITED(skel, uei))) {
		print_counters(skel, probe_only);
		sleep(1);
	}
	print_counters(skel, probe_only);	/* final, up-to-date counts */

	if (ulink)
		bpf_link__destroy(ulink);
	if (link)
		bpf_link__destroy(link);
	if (!probe_only)
		UEI_REPORT(skel, uei);
	scx_straggler__destroy(skel);
	return 0;

usage:
	fprintf(stderr, "usage: %s [-p | -x] [-m D|T|K letters or none] [-s SLICE_US] [-l LAG_US] "
		"LIBGGML_CPU_SO [N_GRAPH_OFFSET]\n", argv[0]);
	return 1;
}
