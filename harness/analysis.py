#!/usr/bin/env python3
"""analysis.py DATA_DIR - the analyses behind the report, recomputed from the raw results.

DATA_DIR holds runs/<matrix>-<date>-<time>/{results.csv,run.log} (run_matrix.sh sessions),
mech-<date>-<time>/results.txt (mech.sh) and the Windows logs hostmon-*.csv.

  E   exclusion rule: a run is left out when other Windows processes used more than 30% of one
      logical CPU (hostmon, 15 s samples) during it; sessions of the same matrix are joined in time
      order, keeping only complete reps
  P   probe sanity: in every scx_straggler run, arrivals = threads x barriers
  A1  per-token model (mechanism run): time per token = compute + barriers per token x mean barrier wait
  A2  reference: 8 threads under each scheduler against EEVDF with fewer threads, decode and prefill
  A3  ablation: DT against the same scheduler without the policy; the cosmos contrast
  M2  second model: load sweep, ablation, G3, fewer-threads reference
Every number printed is computed from the files; nothing is typed in.
"""
import csv, datetime as dt, glob, math, os, re, statistics as st, sys
from collections import defaultdict, OrderedDict

DATA = sys.argv[1] if len(sys.argv) > 1 else "."
NCPU, THRESH = 8, 30.0
TQ = {2: 12.71, 3: 4.30, 4: 3.18, 5: 2.78, 6: 2.57, 7: 2.45, 8: 2.36, 9: 2.31, 10: 2.26}


def ci95(v):
    return TQ.get(len(v), 2.0) * st.stdev(v) / math.sqrt(len(v)) if len(v) > 1 else float("nan")


def fmt(v, d=2):
    if not v:
        return "-"
    c = ci95(v)
    return ("%.*f" % (d, st.mean(v))) + ("" if math.isnan(c) else (" +-%.*f" % (d, c)))


def pct(a, b):
    return "%+.1f%%" % (100 * (a / b - 1)) if a and b else "-"


# ---------------------------------------------------------------- Windows activity (hostmon)
HOST = []
for f in sorted(glob.glob(os.path.join(DATA, "hostmon-*.csv"))):
    for r in csv.DictReader(open(f)):
        try:
            HOST.append((dt.datetime.strptime(r["utc_time"], "%Y-%m-%d %H:%M:%S"), float(r["others_pct_one_cpu"]), r["top1"]))
        except (KeyError, ValueError):
            pass
HOST.sort()


def host_max(t0, t1):
    v = [(h[1], h[2]) for h in HOST if t0 <= h[0] <= t1 + dt.timedelta(seconds=15)]
    return max(v) if v else None


# ---------------------------------------------------------------- run_matrix sessions
TAG = re.compile(r"\^ (\d\d):(\d\d):(\d\d) \[\d+/\d+\] r(\d+)_(.+)_(noomp|omp)_t(\d+)_n(\d+)_([cv]) ")


def load_session(d):
    name = os.path.basename(d)
    m = re.match(r"(.+)-(\d{8})-(\d{4})$", name)
    if not m or not os.path.exists(os.path.join(d, "results.csv")):
        return None
    mat, day = m.group(1), dt.datetime.strptime(m.group(2) + m.group(3), "%Y%m%d%H%M")
    ends, prev = {}, day
    for line in open(os.path.join(d, "run.log")):
        t = TAG.search(line)
        if not t:
            continue
        hh, mm, ss, rep, lab, b, th, n, mo = t.groups()
        e = prev.replace(hour=int(hh), minute=int(mm), second=int(ss))
        while e < prev - dt.timedelta(hours=1):     # past midnight
            e += dt.timedelta(days=1)
        prev = e
        ends[(rep, lab, "%s:%s:%s:%s" % (b, th, n, mo))] = e
    rows = list(csv.DictReader(open(os.path.join(d, "results.csv"))))
    for r in rows:
        r["_session"], r["_matrix"], r["_start"] = name, mat, day
        e = ends.get((r["rep"], r["config"], r["cell"]))
        r["_end"] = e
        r["_flag"] = ""
        if e and r["window_s"]:
            hm = host_max(e - dt.timedelta(seconds=float(r["window_s"]) + 3), e)
            if hm and hm[0] > THRESH:
                r["_flag"] = "%s %.0f%% of a CPU" % (hm[1], hm[0])
    return rows


SESS = defaultdict(list)
for d in sorted(glob.glob(os.path.join(DATA, "runs", "*"))):
    rows = load_session(d)
    if rows:
        SESS[rows[0]["_matrix"]].append(rows)


def join(matrix):
    """sessions of one matrix in time order; keep complete reps only, renumbered 1..n"""
    groups = sorted(SESS.get(matrix, []), key=lambda rs: rs[0]["_start"])
    cells = {(r["config"], r["cell"]) for rs in groups for r in rs}
    out, k, dropped = [], 0, []
    for rs in groups:
        by = defaultdict(list)
        for r in rs:
            by[r["rep"]].append(r)
        for rep in sorted(by, key=int):
            have = {(r["config"], r["cell"]) for r in by[rep]}
            if have != cells:
                dropped.append("%s rep %s (%d of %d runs)" % (rs[0]["_session"], rep, len(have), len(cells)))
                continue
            k += 1
            for r in by[rep]:
                r = dict(r); r["_rep"] = k; out.append(r)
    return out, k, dropped


class Data:
    def __init__(self, rows):
        self.rows = rows
        self.G = defaultdict(list); self.NS = defaultdict(list); self.B = defaultdict(list)
        self.flagged = [r for r in rows if r["_flag"] and r["test"] == "pp128"]
        for r in rows:
            if r["sched_ok"] != "ok" or r["rc"] != "0" or not r["tok_s"] or r["_flag"]:
                continue
            k = (r["config"], r["cell"], r["test"])
            self.G[k].append(float(r["tok_s"]))
            if r["avg_ns"]:
                self.NS[k].append(float(r["avg_ns"]))
            if r["bg_share"]:
                self.B[k].append(float(r["bg_share"]))

    def v(self, cfg, cell, test="pp128"):
        return self.G.get((cfg, cell, test), [])

    def m(self, cfg, cell, test="pp128"):
        x = self.v(cfg, cell, test)
        return st.mean(x) if x else None

    def vrate(self, cfg, cell):          # varying cells: 128 tokens / mean batch time, per run
        return [128e9 / x for x in self.NS.get((cfg, cell, "pp128"), [])]


def cell(t, n, mode="c", build="noomp"):
    return "%s:%d:%d:%s" % (build, t, n, mode)


def section(t):
    print("\n" + "=" * 100 + "\n" + t + "\n" + "=" * 100)


# ---------------------------------------------------------------- E: sessions and exclusions
section("E  sessions, complete reps, and runs left out for Windows activity (> %.0f%% of one CPU)" % THRESH)
JOINED = {}
for mat in sorted(SESS):
    rows, n, dropped = join(mat)
    D = Data(rows)
    JOINED[mat] = D
    print("%-10s sessions %s | complete reps %d | runs %d | left out %d" % (
        mat, ", ".join(rs[0]["_session"] for rs in SESS[mat]), n, len({(r["_rep"], r["config"], r["cell"]) for r in rows}), len(D.flagged)))
    for x in dropped:
        print("           incomplete rep dropped: " + x)
    for r in D.flagged:
        print("           left out: rep %d %s %s (%s UTC) - %s" % (r["_rep"], r["config"], r["cell"], r["_end"].strftime("%m-%d %H:%M:%S"), r["_flag"]))
if not HOST:
    print("NOTE: no hostmon-*.csv found, so no run was checked for Windows activity")

# ---------------------------------------------------------------- P: probe sanity
section("P  probe sanity: in every scx_straggler run, arrivals = threads x barriers")
print("  (the harness reads the loader's last once-a-second line; when that line was printed while a barrier")
print("   was filling, up to threads-1 extra arrivals show - a snapshot, not a miscount)")
for mat, D in JOINED.items():
    ok = mid = bad = 0
    for r in D.rows:
        if r["test"] != "pp128" or not r["arrivals"] or not r["barriers"]:
            continue
        a, b, t = int(r["arrivals"]), int(r["barriers"]), int(r["threads"])
        extra = a - t * b
        if b > 0 and extra == 0:
            ok += 1
        elif b > 0 and 0 < extra < t:
            mid += 1
        else:
            bad += 1
            print("  WRONG %s: rep %d %s %s arrivals %d, barriers %d, threads %d" % (mat, r["_rep"], r["config"], r["cell"], a, b, t))
    if ok or mid or bad:
        print("  %-10s %d runs exact, %d snapshots inside a barrier (1 to threads-1 extra arrivals), %d wrong" % (mat, ok, mid, bad))

# ---------------------------------------------------------------- A1: per-token model
section("A1 per-token model (decode, mechanism run): time/token = C + barriers/token x mean barrier wait")
mech = sorted(f for f in glob.glob(os.path.join(DATA, "mech-*", "results.txt"))
              if re.match(r"mech-\d{8}-\d{4}$", os.path.basename(os.path.dirname(f))))   # the full run, not tagged subsets
if not mech:
    print("  no mech-*/results.txt found")
else:
    R = OrderedDict()
    for line in open(mech[-1]):
        d = dict(kv.split("=", 1) for kv in line.split())
        R.setdefault(d["label"], []).append(d)
    g = lambda lab, k: [float(d[k]) for d in R.get(lab, []) if d.get(k)]
    print("  source: " + os.path.relpath(mech[-1], DATA) + "  (rates measured in the same bpftrace runs as the waits)")
    if "eevdf_idle" in R:
        bpt = st.mean(g("eevdf_idle", "calls_per_token"))
        C = 1000 / st.mean(g("eevdf_idle", "tg_bt")) - bpt * st.mean(g("eevdf_idle", "wait_mean_us")) / 1000
        print("  C (compute per token, from EEVDF idle) = %.1f ms; barriers per thread per token = %.0f" % (C, bpt))
        print("  %-22s %10s %12s %10s %10s %8s" % ("setup", "wait us", "wait ms/tok", "measured", "predicted", "error"))
        for lab in R:
            w, r = g(lab, "wait_mean_us"), g(lab, "tg_bt")
            if not w or not r:
                continue
            pred = 1000 / (C + bpt * st.mean(w) / 1000)
            note = "   (threads sleep at barriers: the spin model does not apply)" if "omp_pas" in lab else ""
            print("  %-22s %10.1f %12.1f %10.2f %10.2f %8s%s" % (lab, st.mean(w), bpt * st.mean(w) / 1000, st.mean(r), pred, pct(pred, st.mean(r)), note))

# ---------------------------------------------------------------- A3: ablation and cosmos contrast
section("A3 ablation: the same scheduler with and without the policy (main sweep, 8 threads, constant hogs)")
S = JOINED.get("sweep")
if S:
    for test in ("pp128", "tg16"):
        print("  %s   %-8s %18s %18s %10s %18s %10s" % (test, "hogs", "no policy 1 ms", "DT 1 ms", "DT gain", "cosmos", "DT vs cosmos"))
        for n in (1, 2, 4, 8):
            a, b, c = S.v("sx_none_s1", cell(8, n), test), S.v("sx_DT_s1", cell(8, n), test), S.v("cosmos", cell(8, n), test)
            if a and b:
                print("  %-8s %-8s %18s %18s %10s %18s %10s" % ("", n, fmt(a), fmt(b), pct(st.mean(b), st.mean(a)), fmt(c), pct(st.mean(b), st.mean(c)) if c else "-"))
DEC = JOINED.get("decisive")
if DEC and DEC.v("sx_none_s3", cell(8, 2)) and DEC.v("sx_DT_s3", cell(8, 2)):
    for test in ("pp128", "tg16"):
        a, b = DEC.v("sx_none_s3", cell(8, 2), test), DEC.v("sx_DT_s3", cell(8, 2), test)
        print("  3 ms slice, 2 hogs (decisive run) %s: no policy %s, DT %s, DT gain %s" % (test, fmt(a), fmt(b), pct(st.mean(b), st.mean(a))))
if mech:
    print("\n  cosmos contrast (mechanism run, decode, 2 hogs): how fast a thread gets a CPU back vs how long barriers wait")
    print("  %-16s %14s %20s %18s %20s %10s" % ("setup", "wait p50 ms", "waits >=1 ms %", "barrier wait us", "barrier waits>=1ms %", "tok/s"))
    for lab in ("eevdf_n2", "eevdf_s1_n2", "cosmos_n2", "sx_none_s1_n2", "sx_DT_s1_n2"):
        if lab in R:
            print("  %-16s %14s %20s %18s %20s %10s" % (lab, fmt(g(lab, "delay_p50_ms"), 3), fmt(g(lab, "delay_ge1ms_pct"), 1), fmt(g(lab, "wait_mean_us"), 0), fmt(g(lab, "ge1ms_pct"), 1), fmt(g(lab, "tg_perf"))))

# ---------------------------------------------------------------- A2: fewer-threads reference
section("A2 reference: 8 threads under each scheduler against EEVDF with fewer threads (main model)")
REF = [x for x in (JOINED.get("sweep"), JOINED.get("dref")) if x]
if S:
    print("  idle scaling under EEVDF (decode is memory-bound: fewer threads do not slow it)")
    for t in (2, 4, 6, 8):
        for X, nm in ((S, "sweep"), (JOINED.get("dref"), "dref")):
            if X and X.v("eevdf", cell(t, 0)):
                print("    t%d (%s): pp128 %s   tg16 %s" % (t, nm, fmt(X.v("eevdf", cell(t, 0))), fmt(X.v("eevdf", cell(t, 0), "tg16"))))
    DR = JOINED.get("dref")
    if DR:
        for n in (0, 2):
            a, b = S.m("eevdf", cell(8, n)), DR.m("eevdf", cell(8, n))
            if a and b:
                print("  drift check, EEVDF t8 with %d hogs: sweep %.2f, dref %.2f (%s)" % (n, a, b, pct(b, a)))
    for test in ("pp128", "tg16"):
        print("\n  %s  %-6s %16s %16s %16s | EEVDF with fewer threads (best marked *)" % (test, "hogs", "EEVDF t8", "DT t8", "cosmos t8"))
        for n in (1, 2, 4, 8):
            cand = []
            for X, nm in ((S, "sweep"), (JOINED.get("dref"), "dref")):
                if not X:
                    continue
                for t in (2, 4, 6, 7):
                    v = X.v("eevdf", cell(t, n), test)
                    if v:
                        cand.append((st.mean(v), t, nm, v))
            best = max(cand) if cand else None
            fewer = "  ".join("%st%d %s (%s)" % ("*" if c is best else "", c[1], fmt(c[3]), c[2]) for c in sorted(cand, key=lambda z: (z[1], z[2])))
            dtv = S.v("sx_DT_s1", cell(8, n), test)
            tail = ("   -> DT t8 = %.0f%% of the best fewer-threads result" % (100 * st.mean(dtv) / best[0])) if (best and dtv) else ""
            print("  %-6s %-6s %16s %16s %16s | %s%s" % ("", n, fmt(S.v("eevdf", cell(8, n), test)), fmt(dtv), fmt(S.v("cosmos", cell(8, n), test)), fewer or "(no fewer-threads cells yet: run dref.matrix)", tail))
else:
    print("  main sweep not found")

# ---------------------------------------------------------------- M2: second model
section("M2 second model (m2.matrix)")
M2 = JOINED.get("m2")
if not M2:
    print("  not run yet")
else:
    idle = {t: M2.m("eevdf", cell(8, 0), t) for t in ("pp128", "tg16")}
    cfgs = [c for c in ("eevdf", "eevdf_s075", "cosmos", "sx_none_s1", "sx_DT_s1") if M2.v(c, cell(8, 0))]
    for test in ("pp128", "tg16"):
        print("  %s  (EEVDF idle t8 = %s; %% of fair-share cap = idle x 8/(8+N))" % (test, "%.2f" % idle[test] if idle[test] else "-"))
        for c in cfgs:
            line = ""
            for n in (0, 2, 4, 8):
                v = M2.v(c, cell(8, n), test)
                cap = idle[test] * NCPU / (NCPU + n) if idle[test] else None
                line += "%24s" % (("%s (%3.0f%%)" % (fmt(v), 100 * st.mean(v) / cap)) if v and cap else fmt(v))
            print("    %-12s%s" % (c, line))
        for n in (2, 4):
            a, b = M2.v("sx_none_s1", cell(8, n), test), M2.v("sx_DT_s1", cell(8, n), test)
            if a and b:
                print("    ablation, %d hogs: DT %s vs no policy %s (%s)" % (n, fmt(b), fmt(a), pct(st.mean(b), st.mean(a))))
        for t, n in ((6, 2), (4, 4)):
            v = M2.v("eevdf", cell(t, n), test)
            if v:
                print("    fewer threads: EEVDF t%d with %d hogs %s" % (t, n, fmt(v)))
    r8i, r6l = M2.m("eevdf", cell(8, 0)), M2.m("eevdf", cell(6, 2))
    v8, v6 = M2.vrate("eevdf", cell(8, 2, "v")), M2.vrate("eevdf", cell(6, 2, "v"))
    if r8i and r6l and v8 and v6:
        oracle = 0.5 * r8i + 0.5 * r6l
        best = v6 if st.mean(v6) >= st.mean(v8) else v8
        loss = [100 * (1 - x / oracle) for x in best]
        print("  G3 (2 hogs 5 s on/off): per-phase best %.2f; EEVDF fixed t8 %.2f, t6 %.2f; loss of best fixed %.1f%% (CI %.1f to %.1f) -> %s" % (
            oracle, st.mean(v8), st.mean(v6), st.mean(loss), st.mean(loss) - ci95(loss), st.mean(loss) + ci95(loss), "HOLDS" if st.mean(loss) >= 10 else "does not hold"))
        for c in cfgs:
            if c == "eevdf":
                continue
            v = M2.vrate(c, cell(8, 2, "v"))
            if v:
                print("    %-12s t8 %.2f +-%.2f = %.1f%% of the per-phase best (%s vs best fixed EEVDF)" % (c, st.mean(v), ci95(v), 100 * st.mean(v) / oracle, pct(st.mean(v), st.mean(best))))
    for c in cfgs:
        b = M2.B.get((c, cell(8, 2), "pp128"))
        if b:
            print("  hogs' share at 2 hogs, %-12s %.2f" % (c, st.mean(b)))
