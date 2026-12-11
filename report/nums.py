#!/usr/bin/env python3
"""Every number the report uses, recomputed from the raw VM results (exclusion rule applied)."""
import sys, os, json, glob, re, statistics as st
HERE = os.path.dirname(os.path.abspath(__file__)); DATA_DIR = os.path.join(HERE, "..", "results")
sys.argv = ["x", DATA_DIR]
exec(open(os.path.join(os.path.dirname(__file__), "loader.py")).read())

N = {}
def put(k, v):
    N[k] = v

S, DR, OM, M2, B2, SOFF, SON, DEC = (JOINED[k] for k in ("sweep", "dref", "omp", "m2", "b2", "skewoff", "skewon", "decisive"))

# run counts
put("runs_by_session", {m: len({(r["_rep"], r["config"], r["cell"]) for r in D.rows}) for m, D in JOINED.items()})
put("left_out", {m: len(D.flagged) for m, D in JOINED.items()})
mech_runs = {}
for d in sorted(glob.glob(os.path.join(DATA_DIR, "mech-*"))):
    mech_runs[os.path.basename(d)] = sum(1 for _ in open(os.path.join(d, "results.txt")))
put("mech_runs", mech_runs)
ej = 0
for m, D in JOINED.items():
    ej += sum(1 for r in D.rows if r["sched_ok"] not in ("ok", ""))
put("not_ok_rows", ej)

# idle scaling and measured-scaling cap (EEVDF, idle): t2/t4/t6 from dref, t8 from sweep
idle = {2: DR.m("eevdf", cell(2, 0)), 4: DR.m("eevdf", cell(4, 0)), 6: DR.m("eevdf", cell(6, 0)), 8: S.m("eevdf", cell(8, 0))}
put("idle_pp", idle)
put("idle_tg", {2: DR.m("eevdf", cell(2, 0), "tg16"), 4: DR.m("eevdf", cell(4, 0), "tg16"), 6: DR.m("eevdf", cell(6, 0), "tg16"), 8: S.m("eevdf", cell(8, 0), "tg16")})
def mcap(n):
    c = 64 / (8 + n)
    xs = sorted(idle)
    for a, b in zip(xs, xs[1:]):
        if a <= c <= b:
            return idle[a] + (c - a) / (b - a) * (idle[b] - idle[a])
put("cpus_fair", {n: 64 / (8 + n) for n in (1, 2, 4, 8)})
put("mcap", {n: mcap(n) for n in (1, 2, 4, 8)})
put("lcap", {n: idle[8] * 8 / (8 + n) for n in (1, 2, 4, 8)})

cfgs = ["eevdf", "eevdf_s1", "eevdf_s075", "cosmos", "layered", "sx_none_s1", "sx_DT_s1", "sx_DT_s3", "eevdf_nice", "eevdf_idlebg"]
T1 = {}
for c in cfgs:
    for n in (0, 1, 2, 4, 8):
        for t in ("pp128", "tg16"):
            v = S.v(c, cell(8, n), t)
            if v:
                T1["%s|%d|%s" % (c, n, t)] = (st.mean(v), ci95(v), len(v))
        b = S.B.get((c, cell(8, n), "pp128"))
        if b:
            T1["%s|%d|bg" % (c, n)] = st.mean(b)
put("T1", T1)
put("pct_mcap_DT", {n: 100 * S.m("sx_DT_s1", cell(8, n)) / mcap(n) for n in (1, 2, 4, 8)})
put("pct_lcap_DT", {n: 100 * S.m("sx_DT_s1", cell(8, n)) / (idle[8] * 8 / (8 + n)) for n in (1, 2, 4, 8)})
put("pct_mcap_all", {c: {n: 100 * S.m(c, cell(8, n)) / mcap(n) for n in (1, 2, 4, 8) if S.m(c, cell(8, n))} for c in cfgs})
put("DT_vs_eevdf_pp", {n: 100 * (S.m("sx_DT_s1", cell(8, n)) / S.m("eevdf", cell(8, n)) - 1) for n in (1, 2, 4, 8)})
put("abl_pp", {n: 100 * (S.m("sx_DT_s1", cell(8, n)) / S.m("sx_none_s1", cell(8, n)) - 1) for n in (1, 2, 4, 8)})
put("abl_tg", {n: 100 * (S.m("sx_DT_s1", cell(8, n), "tg16") / S.m("sx_none_s1", cell(8, n), "tg16") - 1) for n in (1, 2, 4, 8)})
put("DT_vs_cosmos_pp", {n: 100 * (S.m("sx_DT_s1", cell(8, n)) / S.m("cosmos", cell(8, n)) - 1) for n in (1, 2, 4, 8)})
put("idle_cost", {c: {t: 100 * (S.m(c, cell(8, 0), t) / S.m("eevdf", cell(8, 0), t) - 1) for t in ("pp128", "tg16")} for c in ("sx_DT_s1", "sx_none_s1", "cosmos")})
put("eevdf_loss_n2", {t: 100 * (1 - S.m("eevdf", cell(8, 2), t) / S.m("eevdf", cell(8, 0), t)) for t in ("pp128", "tg16")})
put("eevdf_tg_n2_range", (min(S.v("eevdf", cell(8, 2), "tg16")), max(S.v("eevdf", cell(8, 2), "tg16"))))
put("fit_4_4", {c: {t: S.m(c, cell(4, 4), t) for t in ("pp128", "tg16")} for c in ("eevdf", "sx_DT_s1")})
# fewer threads references
put("fewer", {"t6n2_pp": S.m("eevdf", cell(6, 2)), "t4n4_pp": S.m("eevdf", cell(4, 4)), "t4n2_tg_dref": DR.m("eevdf", cell(4, 2), "tg16"),
              "t4n4_tg": S.m("eevdf", cell(4, 4), "tg16"), "t4n1_tg": DR.m("eevdf", cell(4, 1), "tg16"), "t4n4_tg_dref": DR.m("eevdf", cell(4, 4), "tg16"),
              "t6n8_pp_dref": DR.m("eevdf", cell(6, 8)), "t2n8_tg": DR.m("eevdf", cell(2, 8), "tg16"), "t4n8_tg": DR.m("eevdf", cell(4, 8), "tg16")})
# policy counters per run (sweep, DT 1 ms)
cnt = {}
for n, mo in ((0, "c"), (1, "c"), (2, "c"), (4, "c"), (8, "c"), (2, "v"), (4, "v")):
    rs = [r for r in S.rows if r["config"] == "sx_DT_s1" and r["cell"] == cell(8, n, mo) and r["test"] == "pp128" and not r["_flag"]]
    if rs:
        cnt["%d%s" % (n, mo)] = {k: st.mean(float(r[k]) for r in rs) for k in ("boosts", "lag_denied", "tick_yields", "barriers")}
put("counters", cnt)

# G3 / changing load (sweep)
def g3(D, n, tfix):
    oracle = 0.5 * D.m("eevdf", cell(8, 0)) + 0.5 * D.m("eevdf", cell(tfix, n))
    fixed = {t: D.vrate("eevdf", cell(t, n, "v")) for t in (8, 7, 6, 4) if D.vrate("eevdf", cell(t, n, "v"))}
    bt = max(fixed, key=lambda t: st.mean(fixed[t]))
    loss = [100 * (1 - x / oracle) for x in fixed[bt]]
    out = {"oracle": oracle, "fixed": {t: st.mean(v) for t, v in fixed.items()}, "best_fixed_t": bt,
           "loss": st.mean(loss), "loss_ci": (st.mean(loss) - ci95(loss), st.mean(loss) + ci95(loss)), "cfg": {}}
    for c in ("eevdf_s1", "eevdf_s075", "cosmos", "layered", "sx_none_s1", "sx_DT_s1", "sx_DT_s3", "eevdf_omp_pas", "sx_DT_s1_omp_pas", "sx_DT_s1_omp", "eevdf_omp"):
        cc = cell(8, n, "v", "omp" if "omp" in c else "noomp")
        v = D.vrate(c, cc)
        if v:
            out["cfg"][c] = (st.mean(v), ci95(v), 100 * st.mean(v) / oracle, 100 * (st.mean(v) / st.mean(fixed[bt]) - 1))
    return out
put("G3_n2", g3(S, 2, 6))
put("G3_n4", g3(S, 4, 4))
put("G3_omp_n2", g3(OM, 2, 6))

# OpenMP sweep (clean)
OMT = {}
for c in ("eevdf_omp", "eevdf_omp_pas", "sx_DT_s1_omp", "sx_DT_s1_omp_pas"):
    for n in (0, 1, 2, 4, 8):
        for t in ("pp128", "tg16"):
            v = OM.v(c, cell(8, n, "c", "omp"), t)
            if v:
                OMT["%s|%d|%s" % (c, n, t)] = st.mean(v)
        b = OM.B.get((c, cell(8, n, "c", "omp"), "pp128"))
        if b:
            OMT["%s|%d|bg" % (c, n)] = st.mean(b)
    v = OM.vrate(c, cell(8, 4, "v", "omp"))
    if v:
        OMT["%s|4v" % c] = st.mean(v)
OMT["eevdf_noomp_idle_tg"] = OM.m("eevdf", cell(8, 0), "tg16")
OMT["eevdf_noomp_idle_pp"] = OM.m("eevdf", cell(8, 0))
put("OMP", OMT)

# batch 2 (spin counts, 0.3 ms slice)
B2T = {}
for c in ("eevdf", "eevdf_s03", "eevdf_s075", "eevdf_omp", "eevdf_omp_pas", "eevdf_omp_sp1k", "eevdf_omp_sp10k", "eevdf_omp_sp100k", "sx_DT_s1_omp", "sx_DT_s1_omp_sp10k"):
    bld = "omp" if "omp" in c else "noomp"
    for n in (0, 2, 4, 8):
        for t in ("pp128", "tg16"):
            v = B2.v(c, cell(8, n, "c", bld), t)
            if v:
                B2T["%s|%d|%s" % (c, n, t)] = st.mean(v)
        b = B2.B.get((c, cell(8, n, "c", bld), "pp128"))
        if b:
            B2T["%s|%d|bg" % (c, n)] = st.mean(b)
    v = B2.vrate(c, cell(8, 2, "v", bld))
    if v:
        B2T["%s|2v" % c] = st.mean(v)
put("B2", B2T)

# second model
M = {}
for c in ("eevdf", "eevdf_s075", "cosmos", "sx_none_s1", "sx_DT_s1"):
    for n in (0, 2, 4, 8):
        for t in ("pp128", "tg16"):
            v = M2.v(c, cell(8, n), t)
            if v:
                M["%s|%d|%s" % (c, n, t)] = st.mean(v)
    b = M2.B.get((c, cell(8, 2), "pp128"))
    if b:
        M["%s|2|bg" % c] = st.mean(b)
M["t6n2_pp"] = M2.m("eevdf", cell(6, 2)); M["t4n4_pp"] = M2.m("eevdf", cell(4, 4))
M["t6n2_tg"] = M2.m("eevdf", cell(6, 2), "tg16"); M["t4n4_tg"] = M2.m("eevdf", cell(4, 4), "tg16")
oracle = 0.5 * M2.m("eevdf", cell(8, 0)) + 0.5 * M2.m("eevdf", cell(6, 2))
v8, v6 = M2.vrate("eevdf", cell(8, 2, "v")), M2.vrate("eevdf", cell(6, 2, "v"))
best = v6 if st.mean(v6) >= st.mean(v8) else v8
loss = [100 * (1 - x / oracle) for x in best]
M["G3"] = {"oracle": oracle, "loss": st.mean(loss), "ci": (st.mean(loss) - ci95(loss), st.mean(loss) + ci95(loss)),
           "cfg": {c: (st.mean(M2.vrate(c, cell(8, 2, "v"))), 100 * st.mean(M2.vrate(c, cell(8, 2, "v"))) / oracle,
                       100 * (st.mean(M2.vrate(c, cell(8, 2, "v"))) / st.mean(best) - 1)) for c in ("eevdf_s075", "cosmos", "sx_none_s1", "sx_DT_s1")}}
M["abl_pp"] = {n: 100 * (M2.m("sx_DT_s1", cell(8, n)) / M2.m("sx_none_s1", cell(8, n)) - 1) for n in (2, 4, 8)}
M["abl_tg"] = {n: 100 * (M2.m("sx_DT_s1", cell(8, n), "tg16") / M2.m("sx_none_s1", cell(8, n), "tg16") - 1) for n in (2, 4, 8)}
M["idle_cost"] = {t: 100 * (M2.m("sx_DT_s1", cell(8, 0), t) / M2.m("eevdf", cell(8, 0), t) - 1) for t in ("pp128", "tg16")}
M["none_idle_cost_tg"] = 100 * (M2.m("sx_none_s1", cell(8, 0), "tg16") / M2.m("eevdf", cell(8, 0), "tg16") - 1)
put("M2", M)

# skew_tick
SK = {}
for nm, D in (("off", SOFF), ("on", SON)):
    for c in ("eevdf", "eevdf_s1", "sx_none_s1", "sx_DT_s1"):
        for n in (0, 2, 4, 8):
            for t in ("pp128", "tg16"):
                v = D.v(c, cell(8, n), t)
                if v:
                    SK["%s|%s|%d|%s" % (nm, c, n, t)] = st.mean(v)
        v = D.vrate(c, cell(8, 2, "v"))
        if v:
            SK["%s|%s|2v" % (nm, c)] = st.mean(v)
put("SKEW", SK)
put("skew_gain", {k.split("|", 1)[1]: 100 * (SK["on|" + k.split("|", 1)[1]] / SK[k] - 1) for k in SK if k.startswith("off|") and "on|" + k.split("|", 1)[1] in SK})

# mechanism runs
def mech(path):
    R = {}
    for line in open(path):
        d = dict(kv.split("=", 1) for kv in line.split())
        R.setdefault(d["label"], []).append(d)
    return R
ME = {}
for d in sorted(glob.glob(os.path.join(DATA_DIR, "mech-*"))):
    R = mech(os.path.join(d, "results.txt"))
    out = {}
    for lab, L in R.items():
        o = {}
        for k in L[0]:
            try:
                xs = [float(x[k]) for x in L if x.get(k) not in (None, "", "nan")]
                if xs:
                    o[k] = st.mean(xs)
            except ValueError:
                pass
        o["n"] = len(L)
        out[lab] = o
    ME[os.path.basename(d)] = out
put("MECH", ME)
put("probecost", open(os.path.join(DATA_DIR, "mech-20261125-0050", "probecost.txt")).read()[-600:])

json.dump(N, open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "nums.json"), "w"), indent=1, default=str)
print("ok", len(N))
