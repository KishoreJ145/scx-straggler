#!/usr/bin/env python3
"""Writes the report's tables straight from nums.json, so no table number is typed by hand."""
import json, os
N = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "nums.json")))
T1, mcap = N["T1"], N["mcap"]
f1 = lambda x: "%.1f" % x
f2 = lambda x: "%.2f" % x

# ---------------- Table 1: main sweep
rows = [("EEVDF, 2.8\\,ms slice (default)", "eevdf"), ("EEVDF, 1\\,ms slice", "eevdf_s1"), ("EEVDF, 0.75\\,ms slice", "eevdf_s075"),
        ("scx\\_cosmos", "cosmos"), ("scx\\_layered", "layered"), ("scx\\_straggler, no policy", "sx_none_s1"),
        ("\\textbf{scx\\_straggler, DT}", "sx_DT_s1")]
L = []
L.append("\\begin{table*}[t]\\centering\\footnotesize\\setlength{\\tabcolsep}{4.2pt}")
L.append("\\begin{tabular}{l r rrrr r rrrr c}")
L.append("\\hline")
L.append(" & \\multicolumn{5}{c}{Prefill, pp128: tok/s (\\% of fair-share cap)} & \\multicolumn{5}{c}{Decode, tg16: tok/s} & Hogs'\\\\")
L.append("Scheduler, 8 threads & idle & 1 hog & 2 hogs & 4 hogs & 8 hogs & idle & 1 hog & 2 hogs & 4 hogs & 8 hogs & share\\\\")
L.append("\\hline")
L.append("Fair-share cap & -- & %s & %s & %s & %s & \\multicolumn{5}{c}{(not defined for memory-bound decode)} & \\\\" % tuple(f1(mcap[str(n)]) for n in (1, 2, 4, 8)))
for name, c in rows:
    cells = []
    for n in (0, 1, 2, 4, 8):
        k = "%s|%d|pp128" % (c, n)
        if k not in T1:
            cells.append("--"); continue
        v = T1[k][0]
        cells.append(f1(v) if n == 0 else "%s (%d)" % (f1(v), round(100 * v / mcap[str(n)])))
    for n in (0, 1, 2, 4, 8):
        k = "%s|%d|tg16" % (c, n)
        cells.append(f2(T1[k][0]) if k in T1 else "--")
    bg = T1.get("%s|2|bg" % c)
    cells.append(f2(bg) if bg else "--")
    if c == "sx_DT_s1":
        cells = ["\\textbf{%s}" % x for x in cells]
    L.append(name + " & " + " & ".join(cells) + "\\\\")
L.append("\\hline")
for name, c in (("EEVDF, llama-bench at nice $-20$", "eevdf_nice"), ("EEVDF, hogs in SCHED\\_IDLE", "eevdf_idlebg")):
    pp = ["%s (%d)" % (f1(T1["%s|%d|pp128" % (c, n)][0]), round(100 * T1["%s|%d|pp128" % (c, n)][0] / mcap[str(n)])) for n in (2, 4)]
    tg = [f2(T1["%s|%d|tg16" % (c, n)][0]) for n in (2, 4)]
    L.append("%s & -- & -- & %s & %s & -- & -- & -- & %s & %s & -- & %s\\\\" % (name, pp[0], pp[1], tg[0], tg[1], f2(T1["%s|2|bg" % c])))
L.append("\\hline\\end{tabular}")
L.append("\\caption{Main sweep: Qwen2.5-7B, 8 llama-bench threads beside $N$ constant CPU hogs; mean of 5 runs (4 in a few cells after exclusions). "
         "The cap is EEVDF's idle prefill throughput with the $64/(8+N)$ CPUs fair sharing gives the 8 threads, interpolated from idle runs with 2--8 threads. "
         "Hogs' share is the hogs' CPU time over their fair share at 2 hogs. scx\\_straggler uses a 1\\,ms slice.}")
L.append("\\label{tab:main}\\end{table*}")
open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "table1.tex"), "w").write("\n".join(L) + "\n")

# ---------------- Table 2: mechanism (decode, 2 hogs)
M = N["MECH"]; m1 = M["mech-20261125-0050"]; mb = M["mech-b2-20261129-0107"]; mon = M["mech-skewon-20261129-2322"]; moff = M["mech-skewoff-20261129-0201"]
C = 1000 / m1["eevdf_idle"]["tg_bt"] - 790 * m1["eevdf_idle"]["wait_mean_us"] / 1000
rows = [("EEVDF, 2.8\\,ms", m1["eevdf_n2"]), ("EEVDF, 1\\,ms", m1["eevdf_s1_n2"]),
        ("EEVDF, 0.75\\,ms$^\\dagger$", mb["eevdf_s075_n2"]), ("EEVDF, 0.3\\,ms$^\\dagger$", mb["eevdf_s03_n2"]),
        ("scx\\_cosmos", m1["cosmos_n2"]), ("No policy, 1\\,ms", m1["sx_none_s1_n2"]), ("DT, 1\\,ms", m1["sx_DT_s1_n2"]),
        ("DT, skew\\_tick off$^\\ddagger$", moff["sx_DT_s1_n2"]), ("DT, skew\\_tick on$^\\ddagger$", mon["sx_DT_s1_n2"])]
L = ["\\begin{table}[t]\\centering\\footnotesize\\setlength{\\tabcolsep}{3.2pt}", "\\begin{tabular}{l rrrrr}", "\\hline",
     " & Wait/ & Barrier & Waits & \\multicolumn{2}{c}{Decode tok/s}\\\\",
     "Setup (2 hogs) & switch & wait & $\\geq$1\\,ms & meas. & model\\\\", "\\hline"]
for name, o in rows:
    pred = 1000 / (C + 790 * o["wait_mean_us"] / 1000)
    L.append("%s & %.2f\\,ms & %d\\,\\textmu s & %.0f\\%% & %.2f & %.2f\\\\" % (name, o["delay_p50_ms"], round(o["wait_mean_us"]), o["ge1ms_pct"], o["tg_bt"], pred))
L += ["\\hline\\end{tabular}",
      "\\caption{Mechanism runs, decode with 8 threads. Wait/switch: median time a llama-bench thread waited for a CPU (perf sched). "
      "Barrier wait: mean time per ggml\\_barrier() call, and the share of calls over 1\\,ms (bpftrace). "
      "Model: $1/(C + 790\\,w)$ with $C = %.1f$\\,ms. Mean of 5 runs; $^\\dagger$, $^\\ddagger$: later sessions.}" % C,
      "\\label{tab:mech}\\end{table}"]
open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "table2.tex"), "w").write("\n".join(L) + "\n")

# ---------------- Table 3: application-side waiting (OpenMP build)
O, B = N["OMP"], N["B2"]
rows = [("EEVDF, spin (default)", O, "eevdf_omp"), ("EEVDF, passive", O, "eevdf_omp_pas"), ("EEVDF, 10k spins$^\\dagger$", B, "eevdf_omp_sp10k"),
        ("DT, spin", O, "sx_DT_s1_omp"), ("DT, passive", O, "sx_DT_s1_omp_pas"), ("DT, 10k spins$^\\dagger$", B, "sx_DT_s1_omp_sp10k")]
L = ["\\begin{table}[t]\\centering\\footnotesize\\setlength{\\tabcolsep}{3.0pt}", "\\begin{tabular}{l r rrr rrr}", "\\hline",
     " & Idle & \\multicolumn{3}{c}{Prefill, hogs} & \\multicolumn{3}{c}{Decode, hogs}\\\\",
     "Waiting, scheduler & decode & 2 & 4 & 8 & 2 & 4 & 8\\\\", "\\hline"]
for name, X, c in rows:
    v = [f2(X["%s|0|tg16" % c])] + [f1(X["%s|%d|pp128" % (c, n)]) for n in (2, 4, 8)] + [f2(X["%s|%d|tg16" % (c, n)]) for n in (2, 4, 8)]
    L.append(name + " & " + " & ".join(v) + "\\\\")
L += ["\\hline\\end{tabular}",
      "\\caption{OpenMP build, 8 threads, tok/s. Spin: libgomp's default; passive: OMP\\_WAIT\\_POLICY=passive; 10k spins: GOMP\\_SPINCOUNT=10000, then sleep. Mean of 5 runs; $^\\dagger$: later session.}",
      "\\label{tab:omp}\\end{table}"]
open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "table3.tex"), "w").write("\n".join(L) + "\n")
print("C = %.2f" % C)
