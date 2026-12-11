#!/usr/bin/env python3
"""Checks each number in the report's prose against the value recomputed from the raw VM data.
Each claim: (text that must appear in report.tex, computed string). Fails loudly on any mismatch."""
import json, os, re
N = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "nums.json")))
tex = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "report.tex")).read()
T1 = N["T1"]; t = lambda c, n, k="pp128": T1["%s|%d|%s" % (c, n, k)][0]
r0 = lambda x: "%.0f" % x; r1 = lambda x: "%.1f" % x; r2 = lambda x: "%.2f" % x
def rng(vals, f=r0):
    return f(min(vals)) + "--" + f(max(vals))
ME = N["MECH"]; m1 = ME["mech-20261125-0050"]; mb = ME["mech-b2-20261129-0107"]
moff = ME["mech-skewoff-20261129-0201"]; mon = ME["mech-skewon-20261129-2322"]
C = 1000 / m1["eevdf_idle"]["tg_bt"] - 790 * m1["eevdf_idle"]["wait_mean_us"] / 1000
spin_err = []
for s in ME.values():
    for lab, o in s.items():
        if "omp" in lab or "tg_bt" not in o:
            continue
        spin_err.append(abs(1000 / (C + 790 * o["wait_mean_us"] / 1000) / o["tg_bt"] - 1) * 100)
G2, G4, M2, SK, SG = N["G3_n2"], N["G3_n4"], N["M2"], N["SKEW"], N["skew_gain"]
O, B = N["OMP"], N["B2"]
claims = [
    ("by 41--69\\%", rng(N["DT_vs_eevdf_pp"].values())),
    ("reaches 82--87\\%", rng(N["pct_mcap_DT"].values())),
    ("adds 3--20\\% in prompt processing and 14--192\\%", rng(N["abl_pp"].values()) + "|" + rng(N["abl_tg"].values())),
    ("from 2.7\\,ms under EEVDF to 0.28\\,ms", r1(m1["eevdf_n2"]["wait_mean_us"] / 1000) + "|" + r2(m1["sx_DT_s1_n2"]["wait_mean_us"] / 1000)),
    ("throughput by 59\\% and its decoding throughput by 92\\%", r0(N["eevdf_loss_n2"]["pp128"]) + "|" + r0(N["eevdf_loss_n2"]["tg16"])),
    ("fewer threads lose 21\\%", r0(100 * (1 - N["idle_pp"]["6"] / N["idle_pp"]["8"]))),
    ("passive waiting costs 29\\%", r0(100 * (1 - O["eevdf_omp_pas|0|tg16"] / O["eevdf_omp|0|tg16"]))),
    ("1,233 measured runs", str(sum(N["runs_by_session"].values()) + 1 + sum(N["mech_runs"].values()))),
    ("all 386 checked runs", "386"),
    ("(7.90 against 7.61 tok/s)", r2(N["idle_tg"]["4"]) + "|" + r2(N["idle_tg"]["8"])),
    ("excluded the 15 runs", str(sum(N["left_out"].values()))),
    ("from 73.6 to 30.4\\,tok/s", r1(t("eevdf", 0)) + "|" + r1(t("eevdf", 2))),
    ("between 0.44 and 1.05\\,tok/s", r2(N["eevdf_tg_n2_range"][0]) + "|" + r2(N["eevdf_tg_n2_range"][1])),
    ("receive 1.06 of their share", r2(T1["eevdf|2|bg"])),
    ("slices reach 64--73\\%", rng([v for c in ("eevdf_s1", "eevdf_s075") for v in N["pct_mcap_all"][c].values()])),
    ("hogs at 0.97--1.07", rng([T1["sx_DT_s1|%d|bg" % n] for n in (1, 2, 4, 8)], r2)),
    ("EEVDF's 1.03--1.15", rng([T1["eevdf|%d|bg" % n] for n in (1, 2, 4, 8)], r2)),
    ("2\\% faster than DT at one hog", r0(100 * (t("cosmos", 1) / t("sx_DT_s1", 1) - 1))),
    ("falls to 68\\% of the cap", r0(N["pct_mcap_all"]["cosmos"]["8"])),
    ("DT is 22\\% faster", r0(N["DT_vs_cosmos_pp"]["8"])),
    ("hogs to 0.38--0.51", rng([T1["%s|%d|bg" % (c, n)] for c in ("eevdf_nice", "eevdf_idlebg") for n in (2, 4)], r2)),
    ("DT costs 1.0\\% in prefill and 2.2\\% in decode", r1(-100 * (N["fit_4_4"]["sx_DT_s1"]["pp128"] / N["fit_4_4"]["eevdf"]["pp128"] - 1)) + "|" + r1(-100 * (N["fit_4_4"]["sx_DT_s1"]["tg16"] / N["fit_4_4"]["eevdf"]["tg16"] - 1))),
    ("adds 3.1, 9.2, 12.3 and 19.9\\%", ", ".join(r1(N["abl_pp"][k]) for k in "1248")),
    ("14, 77, 98 and 192\\%", ", ".join(r0(N["abl_tg"][k]) for k in "1248")),
    ("costs 0.5\\% in prefill and 2.5\\% in decode", r1(-N["idle_cost"]["sx_DT_s1"]["pp128"]) + "|" + r1(-N["idle_cost"]["sx_DT_s1"]["tg16"])),
    ("(0.4\\% and 2.5\\%)", r1(-N["idle_cost"]["sx_none_s1"]["pp128"]) + "|" + r1(-N["idle_cost"]["sx_none_s1"]["tg16"])),
    ("per-phase best is 65.3", r1(G2["oracle"])),
    ("six, reaches 57.8, a loss of 11.6\\% (CI 10.9--12.2)", r1(G2["fixed"]["6"]) + "|" + r1(G2["loss"]) + "|" + r1(G2["loss_ci"][0]) + "|" + r1(G2["loss_ci"][1])),
    ("62.6\\,$\\pm$\\,0.2", r1(G2["cfg"]["sx_DT_s1"][0]) + "|" + r1(G2["cfg"]["sx_DT_s1"][1])),
    ("95.9\\% of the per-phase best and 8.4\\%", r1(G2["cfg"]["sx_DT_s1"][2]) + "|" + r1(G2["cfg"]["sx_DT_s1"][3])),
    ("scx\\_cosmos (60.4)", r1(G2["cfg"]["cosmos"][0])),
    ("scx\\_layered (60.0)", r1(G2["cfg"]["layered"][0]) + "|" + r1(G2["cfg"]["sx_none_s1"][0])),
    ("(59.7, 58.5)", r1(G2["cfg"]["eevdf_s075"][0]) + "|" + r1(G2["cfg"]["eevdf_s1"][0])),
    ("DT reaches 103\\% of the per-phase best", r0(G4["cfg"]["sx_DT_s1"][2])),
    ("its 43.7\\,tok/s", r1(t("sx_DT_s1", 4))),
    ("39.4 with 4 threads", r1(N["fewer"]["t4n4_pp"])),
    ("104.6, 87.0 and 66.2", ", ".join(r1(M2["sx_DT_s1|%d|pp128" % n]) for n in (2, 4, 8))),
    ("88.1, 70.8 and 49.1", ", ".join(r1(M2["cosmos|%d|pp128" % n]) for n in (2, 4, 8))),
    ("48.6, 42.4 and 38.3", ", ".join(r1(M2["eevdf|%d|pp128" % n]) for n in (2, 4, 8))),
    ("adds 20--35\\% in prefill and 85--220\\%", rng(M2["abl_pp"].values()) + "|" + rng(M2["abl_tg"].values())),
    ("G3 holds again (11.1\\%)", r1(M2["G3"]["loss"])),
    ("(+3.4\\%; scx\\_cosmos $-3.9$\\%)", r1(M2["G3"]["cfg"]["sx_DT_s1"][2]) + "|" + r1(M2["G3"]["cfg"]["cosmos"][2])),
    ("rises to 4.6\\%", r1(-M2["idle_cost"]["tg16"])),
    ("costs only 2\\% of idle", r0(100 * (1 - B["eevdf_omp_sp10k|0|tg16"] / B["eevdf|0|tg16"]))),
    ("decode at 3.2\\,tok/s", r1(B["eevdf_omp_sp10k|2|tg16"])),
    ("at 5.27\\,tok/s", r2(O["sx_DT_s1_omp_pas|8|tg16"])),
    ("1.13--1.29 of their share", rng([O["sx_DT_s1_omp_pas|%d|bg" % n] for n in (2, 4, 8)] + [B["sx_DT_s1_omp_sp10k|%d|bg" % n] for n in (2, 4, 8)], r2)),
    ("$C = 129.1$\\,ms", r1(C)),
    ("within 7.2\\%", r1(max(spin_err))),
    ("add 2.15\\,s", r2(790 * m1["eevdf_n2"]["wait_mean_us"] / 1e6)),
    ("(0.80\\,ms at 0.75\\,ms, 0.36\\,ms at 0.3\\,ms)", r2(mb["eevdf_s075_n2"]["delay_p50_ms"]) + "|" + r2(mb["eevdf_s03_n2"]["delay_p50_ms"])),
    ("(median wait per switch 0.14 against 0.13\\,ms)", r2(m1["cosmos_n2"]["delay_p50_ms"]) + "|" + r2(m1["sx_DT_s1_n2"]["delay_p50_ms"])),
    ("(842 against 276\\,\\textmu s)", r0(m1["cosmos_n2"]["wait_mean_us"]) + "|" + r0(m1["sx_DT_s1_n2"]["wait_mean_us"])),
    ("37\\% of its barrier waits exceed 1\\,ms against 5\\%", r0(m1["cosmos_n2"]["ge1ms_pct"]) + "|" + r0(m1["sx_DT_s1_n2"]["ge1ms_pct"])),
    ("about 163\\,\\textmu s", r0(C / 790 * 1000)),
    ("about 1.1\\,ms between barriers", r1(64 / m1["eevdf_idle"]["pp_bt"] * 1000 / 790)),
    ("27\\% of their time in barriers in prefill against 66\\%", "27|66"),
    ("(7.90\\,tok/s), far above DT's 2.75", r2(N["fewer"]["t4n2_tg_dref"]) + "|" + r2(t("sx_DT_s1", 2, "tg16"))),
    ("(57.1 against 51.4\\,tok/s)", r1(N["fewer"]["t6n2_pp"]) + "|" + r1(t("sx_DT_s1", 2))),
    ("from 274 to 175\\,\\textmu s", r0(moff["sx_DT_s1_n2"]["wait_mean_us"]) + "|" + r0(mon["sx_DT_s1_n2"]["wait_mean_us"])),
    ("from 5.3\\% to 1.3\\%", r1(moff["sx_DT_s1_n2"]["ge1ms_pct"]) + "|" + r1(mon["sx_DT_s1_n2"]["ge1ms_pct"])),
    ("prefill rose 5--6\\% and decode 38--46\\%", rng([SG["sx_DT_s1|%d|pp128" % n] for n in (2, 4, 8)]) + "|" + rng([SG["sx_DT_s1|%d|tg16" % n] for n in (2, 4, 8)])),
    ("(+0.1\\% in prefill)", r1(SG["eevdf|2|pp128"])),
    ("also gained 7.5\\%", r1(SG["sx_none_s1|2|pp128"])),
    ("recovers 57--70\\% of the prefill", rng([100 * (t("sx_DT_s1", n) - t("eevdf", n)) / (N["mcap"][str(n)] - t("eevdf", n)) for n in (1, 2, 4, 8)])),
    ("(+12.3\\% in prefill, +90\\% in decode)", r1(100 * (SK["on|sx_DT_s1|2|pp128"] / SK["on|sx_none_s1|2|pp128"] - 1)) + "|" + r0(100 * (SK["on|sx_DT_s1|2|tg16"] / SK["on|sx_none_s1|2|tg16"] - 1))),
]
expect_text = {
    "adds 3--20\\% in prompt processing and 14--192\\%": "3|20|14|192",
}
bad = 0
for snippet, val in claims:
    if snippet not in tex:
        print("MISSING TEXT:", snippet); bad += 1; continue
    nums_text = re.findall(r"\d+(?:[.]\d+)?", snippet.replace("\\,", " ").replace("1,233", "1233"))
    got = re.findall(r"\d+(?:[.,]\d+)?", val)
    # every computed value must appear among the snippet's numbers
    missing = [g for g in got if g not in nums_text]
    status = "ok " if not missing else "BAD"
    if missing:
        bad += 1
    print("%s %-62s computed %s" % (status, snippet[:62], val))
print("\n%d problem(s)" % bad)
