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



JOINED = {}
for mat in sorted(SESS):
    rows, n, dropped = join(mat)
    JOINED[mat] = Data(rows)
