#!/usr/bin/env python3
"""summarize.py RESULTS.csv - tables from run_matrix.sh output.

T1  every configuration x cell x test: n, mean, sd, median, min, max tok/s, background share
T2  load sweep at 8 threads (constant background; T2b for the OpenMP build if present): pp128 and tg16 for every number of
    background hogs N, with the fair-share cap = EEVDF idle x 8 / (8 + N), and the background share
T3  idle cost: t8 alone, pp128 and tg16, against EEVDF (mean and median)
T4  dynamic load (5 s on / 5 s off), for every N that has varying cells: best fixed thread count
    under EEVDF against the per-phase best, and every other configuration's t8 under the same load
T5  no oversubscription (4 threads + 4 hogs): every configuration against EEVDF
Only runs whose scheduler unloaded cleanly (sched_ok == ok) count.
"""
import csv, math, statistics as st, sys
from collections import defaultdict

NCPU = 8
rows = list(csv.DictReader(open(sys.argv[1])))
bad = [r for r in rows if r["sched_ok"] != "ok"]
good = [r for r in rows if r["sched_ok"] == "ok" and r["rc"] == "0" and r["tok_s"]]
print("runs: %d rows, %d usable, %d not usable" % (len(rows), len(good), len(rows) - len(good)))
for r in bad:
    print("  NOT USABLE: rep %s %s %s %s -> %s" % (r["rep"], r["config"], r["cell"], r["test"], r["sched_ok"]))
for r in rows:
    if r["sched_ok"] == "ok" and r["rc"] != "0":
        print("  BENCH FAILED: rep %s %s %s rc=%s" % (r["rep"], r["config"], r["cell"], r["rc"]))

order = []
for r in rows:
    if r["config"] not in order:
        order.append(r["config"])
G = defaultdict(list); B = defaultdict(list); NS = defaultdict(list); C = defaultdict(list)
for r in good:
    k = (r["config"], r["cell"], r["test"])
    G[k].append(float(r["tok_s"]))
    if r["bg_share"]:
        B[k].append(float(r["bg_share"]))
    if r["avg_ns"]:
        NS[k].append(float(r["avg_ns"]))
    if r["boosts"]:
        C[k].append((int(r["boosts"] or 0), int(r["tick_yields"] or 0), int(r["kicks"] or 0), int(r["lag_denied"] or 0)))

def m(k):
    return st.mean(G[k]) if G.get(k) else None

def ci95(v):
    if len(v) < 2:
        return float("nan")
    t = {2: 12.71, 3: 4.30, 4: 3.18, 5: 2.78, 6: 2.57, 7: 2.45, 8: 2.36, 9: 2.31, 10: 2.26}.get(len(v), 2.0)
    return t * st.stdev(v) / math.sqrt(len(v))

def cell(t, n, mode="c", build="noomp"):
    return "%s:%d:%d:%s" % (build, t, n, mode)

BUILDS = [b for b in ("noomp", "omp") if any(k[1].startswith(b + ":") for k in G)]

print("\nT1 all results (tok/s; bg = background CPU share of its fair share, constant cells only)")
print("%-16s %-16s %-6s %3s %8s %7s %8s %8s %8s %6s  %s" % ("config", "cell", "test", "n", "mean", "sd", "median", "min", "max", "bg", "boosts/yields/kicks/lagdenied per run"))
for cfg in order:
    for k in sorted(k for k in G if k[0] == cfg):
        v = G[k]
        bg = "%.2f" % st.mean(B[k]) if B.get(k) else "-"
        cc = ""
        if C.get(k):
            cc = "/".join("%d" % st.mean(x[i] for x in C[k]) for i in range(4))
        print("%-16s %-16s %-6s %3d %8.2f %7.2f %8.2f %8.2f %8.2f %6s  %s" % (k[0], k[1], k[2], len(v), st.mean(v),
              st.stdev(v) if len(v) > 1 else 0, st.median(v), min(v), max(v), bg, cc))

# ---------------------------------------------------------------- T2 load sweep at t8
for BLD in BUILDS:
  NS_C = sorted({int(k[1].split(":")[2]) for k in G if k[1].startswith(BLD + ":8:") and k[1].endswith(":c")})
  if not NS_C:
      continue
  print("\nT2%s load sweep, %s build: 8 threads + N constant hogs (mean +- 95%% CI, and %% of the fair-share cap EEVDF noomp idle x 8/(8+N))" % ("" if BLD == "noomp" else "b", BLD))
  for test in ("pp128", "tg16"):
    idle = m(("eevdf", cell(8, 0), test))
    print("  %s   (EEVDF noomp idle t8 = %s)" % (test, "%.2f" % idle if idle else "not measured"))
    print("  %-14s" % "config" + "".join("%20s" % ("N=%d" % n) for n in NS_C))
    for cfg in order:
        line = ""; any_ = False
        for n in NS_C:
            v = G.get((cfg, cell(8, n, "c", BLD), test))
            if v:
                any_ = True
                cap = idle * NCPU / (NCPU + n) if idle else None
                pc = " (%3.0f%%)" % (100 * st.mean(v) / cap) if cap else ""
                ci = ci95(v)
                line += "%20s" % ("%.2f+-%s%s" % (st.mean(v), "-" if math.isnan(ci) else "%.2f" % ci, pc))
            else:
                line += "%20s" % "."
        if any_:
            print("  %-14s%s" % (cfg, line))
  print("  background share (1.00 = the hogs got exactly their fair share; from the pp128+tg16 run)")
  print("  %-14s" % "config" + "".join("%20s" % ("N=%d" % n) for n in NS_C if n > 0))
  for cfg in order:
    line = ""; any_ = False
    for n in NS_C:
        if n == 0:
            continue
        b = B.get((cfg, cell(8, n, "c", BLD), "pp128"))
        if b:
            any_ = True
        line += "%20s" % ("%.2f" % st.mean(b) if b else ".")
    if any_:
        print("  %-14s%s" % (cfg, line))

# ---------------------------------------------------------------- T3 idle cost
print("\nT3 idle cost: t8 alone against EEVDF (mean, and median in case one run was disturbed)")
for test in ("pp128", "tg16"):
    k0 = ("eevdf", cell(8, 0), test)
    if not G.get(k0):
        continue
    ref, refm = st.mean(G[k0]), st.median(G[k0])
    for cfg, BLD in [(c, b) for b in BUILDS for c in order]:
        k = (cfg, cell(8, 0, "c", BLD), test)
        if G.get(k):
            print("  %-16s %-6s mean %7.2f (%+5.1f%%)   median %7.2f (%+5.1f%%)   n=%d" % (
                cfg + ("" if BLD == "noomp" else " [omp]"), test, st.mean(G[k]), 100 * (st.mean(G[k]) / ref - 1), st.median(G[k]), 100 * (st.median(G[k]) / refm - 1), len(G[k])))

# ---------------------------------------------------------------- T4 dynamic load
def vrate(cfg, c):
    k = (cfg, c, "pp128")
    return [128e9 / x for x in NS[k]] if NS.get(k) else ([x for x in G[k]] if G.get(k) else [])

NS_V = sorted({int(k[1].split(":")[2]) for k in G if k[1].endswith(":v")})
print("\nT4 dynamic load: N hogs 5 s on / 5 s off (throughput = 128 tokens / mean batch time)")
if not NS_V:
    print("  no varying cells")
for n in NS_V:
    r8i = m(("eevdf", cell(8, 0), "pp128"))
    loaded = [(m(("eevdf", cell(t, n), "pp128")), t) for t in range(1, 17) if G.get(("eevdf", cell(t, n), "pp128"))]
    fixed = [(st.mean(vrate("eevdf", cell(t, n, "v"))), t) for t in range(1, 17) if vrate("eevdf", cell(t, n, "v"))]
    print("  N=%d" % n)
    if not (r8i and loaded and fixed):
        print("    (no per-phase best: needs eevdf rows for noomp:8:0:c, a noomp:T:%d:c and a noomp:T:%d:v)" % (n, n))
        for cfg, BLD in [(c, b) for b in BUILDS for c in order]:
            v = vrate(cfg, cell(8, n, "v", BLD))
            if v:
                print("    %-14s t8 %8.2f +- %.2f" % (cfg + ("" if BLD == "noomp" else " [omp]"), st.mean(v), ci95(v)))
        continue
    bl, bt = max(loaded)
    oracle = 0.5 * r8i + 0.5 * bl
    print("    EEVDF constant with %d hogs: " % n + ", ".join("t%d %.2f" % (t, x) for x, t in sorted(loaded, key=lambda z: -z[1])))
    print("    per-phase best (t8 when idle, t%d when loaded) = 0.5 x %.2f + 0.5 x %.2f = %.2f tok/s" % (bt, r8i, bl, oracle))
    for x, t in sorted(fixed, key=lambda z: -z[1]):
        v = vrate("eevdf", cell(t, n, "v"))
        print("    EEVDF fixed t%-2d %8.2f +- %.2f  (%.1f%% below the per-phase best)" % (t, x, ci95(v), 100 * (1 - x / oracle)))
    bx, btf = max(fixed)
    best = vrate("eevdf", cell(btf, n, "v"))
    loss = [100 * (1 - x / oracle) for x in best]
    lm, lc = st.mean(loss), ci95(loss)
    print("    loss of the best fixed count (t%d): %.1f%% (95%% CI %.1f to %.1f)" % (btf, lm, lm - lc, lm + lc))
    if n == 2:
        print("    G3 %s (rule: loss >= 10%%)" % ("HOLDS -> keep the straggler policy" if lm >= 10 else "FAILS -> the report's rule says switch to the fallback; tell Claude"))
    for cfg, BLD in [(c, b) for b in BUILDS for c in order]:
        if cfg == "eevdf" and BLD == "noomp":
            continue
        v = vrate(cfg, cell(8, n, "v", BLD))
        if v:
            print("    %-14s t8 %8.2f +- %.2f  (%.1f%% of the per-phase best; %+.1f%% vs best fixed EEVDF)" % (
                cfg + ("" if BLD == "noomp" else " [omp]"), st.mean(v), ci95(v), 100 * st.mean(v) / oracle, 100 * (st.mean(v) / bx - 1)))

# ---------------------------------------------------------------- T5 no oversubscription
print("\nT5 no oversubscription: 4 threads + 4 constant hogs, against EEVDF")
for test in ("pp128", "tg16"):
    k0 = ("eevdf", cell(4, 4), test)
    if not G.get(k0):
        continue
    ref = st.mean(G[k0])
    for cfg in order:
        k = (cfg, cell(4, 4), test)
        if G.get(k):
            print("  %-16s %-6s %7.2f +- %.2f  (%+.1f%% vs EEVDF)" % (cfg, test, st.mean(G[k]), ci95(G[k]), 100 * (st.mean(G[k]) / ref - 1)))
