#!/bin/bash
# mech.sh - mechanism runs for the report: why 8 threads + 2 hogs decode slowly under EEVDF, and what
# the DT policy changes, with the OpenMP build in passive waiting (threads sleep at barriers) for
# comparison. Each setup gets REPS reps of decode (llama-bench -p 0 -n 8, 8 threads), measured
# three times per rep, one tool at a time so they never add to each other's cost:
#   perf sched  - decode: every time a llama thread gets a CPU back, how long it had waited (the
#                 "sch delay"), plus how much CPU llama and the hogs got
#   bpftrace    - decode, then prefill (pp64): entry and return of ggml_barrier, i.e. how long each
#                 thread waits in each barrier
# Then the probe cost for the report: 10 pairs of tg32 at 8 threads with and without the probe-only
# loader (scx_straggler -p, default scheduler), alternating the order (ABBA) to cancel drift.
# Results: ~/mech-<date>-<time>/summary.txt (tables), raw/ (per-run files: .dly = one wait per line in
# ms, .bt / .pp.bt = bpftrace output, .th.gz = full perf timehist), probecost.txt, and the run log.
# Run inside tmux:  sudo bash ~/week3/mech.sh        (about 55 minutes)
# v4 options: MECH_SETUPS_FILE=file (setup lines in the format below, # comments allowed) replaces the
# built-in setups; MECH_TAG=name puts the results in ~/mech-name-<date>-<time>; PROBECOST=0 skips the
# probe-cost pairs.
set -u
H=${H:-/home/optimumpride}
LB=$H/llama.cpp; M=$H/models/Qwen2.5-7B-Instruct-Q4_K_M.gguf
B=$LB/build-noomp/bin/llama-bench; LIB=$LB/build-noomp/bin/libggml-cpu.so
SXB=$H/linux-7.3/tools/sched_ext/build/bin; SCX=$H/scx/target/release
SXD=${SXD:-/sys/kernel/sched_ext}; DBG=${DBG:-/sys/kernel/debug/sched}; PROCF=${PROCF:-/proc}
REPS=${REPS:-5}; COOL=${COOL:-10}; DEF_SLICE=2800000; NTOK=8
HERE=$(cd "$(dirname "$0")" && pwd)
# label | scheduler | eevdf base_slice_ns (blank = default) | hogs | build (blank = noomp) | environment
SETUPS="eevdf_idle|eevdf||0||
eevdf_n2|eevdf||2||
eevdf_s1_n2|eevdf|1000000|2||
sx_none_s1_n2|sx -m none -s 1000||2||
sx_DT_s1_n2|sx -m DT -s 1000||2||
sx_DT_s1_idle|sx -m DT -s 1000||0||
cosmos_n2|scx scx_cosmos||2||
omp_pas_idle|eevdf||0|omp|OMP_WAIT_POLICY=passive
omp_pas_n2|eevdf||2|omp|OMP_WAIT_POLICY=passive
omp_pas_DT_n2|sx -m DT -s 1000||2|omp|OMP_WAIT_POLICY=passive"
PROBECOST=${PROBECOST:-1}
if [ -n "${MECH_SETUPS_FILE:-}" ]; then
  [ -f "$MECH_SETUPS_FILE" ] || { echo "STOP: setups file not found: $MECH_SETUPS_FILE"; exit 1; }
  SETUPS=$(grep -v '^[[:space:]]*#' "$MECH_SETUPS_FILE" | grep -v '^[[:space:]]*$')
  [ -n "$SETUPS" ] || { echo "STOP: no setups in $MECH_SETUPS_FILE"; exit 1; }
  while IFS='|' read -r lab sch sl n bld ev; do
    [[ "$lab" =~ ^[A-Za-z0-9_]+$ ]] && [[ "$n" =~ ^[0-9]+$ ]] && [[ "${bld:-noomp}" =~ ^(noomp|omp)$ ]] || { echo "STOP: bad setup line: $lab|$sch|$sl|$n|$bld|$ev"; exit 1; }
  done <<< "$SETUPS"
fi

[ "$(id -u)" = 0 ] || { echo "Run it with sudo:  sudo bash $0"; exit 1; }
if [ -z "${NOTMUX:-}" ]; then
  p=$$; intmux=no
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' '); [ -z "$p" ] || [ "$p" -le 1 ] && break
    case "$(ps -o comm= -p "$p")" in tmux*) intmux=yes; break;; esac
  done
  [ $intmux = yes ] || { echo "Start tmux first (tmux new -s mech), then run this again inside it."; exit 1; }
fi
D=$H/mech${MECH_TAG:+-$MECH_TAG}-$(date +%Y%m%d-%H%M); RAW=$D/raw; W=$(mktemp -d /tmp/mech.XXXXXX); mkdir -p "$RAW"
exec > >(trap '' INT TERM HUP; exec tee -a "$D/run.log") 2>&1
HOGP=""; SCHP=""; TIMERS_STOPPED=""
cleanup() {
  [ -n "$HOGP" ] && kill -INT "$HOGP" 2>/dev/null
  pkill stress-ng 2>/dev/null; pkill -x llama-bench 2>/dev/null; pkill -x bpftrace 2>/dev/null; pkill -x perf 2>/dev/null
  [ -n "$SCHP" ] && kill -INT "$SCHP" 2>/dev/null
  for _ in $(seq 1 20); do [ "$(cat $SXD/state 2>/dev/null)" != enabled ] && break; sleep 0.5; done
  [ "$(cat $DBG/base_slice_ns 2>/dev/null)" != "$DEF_SLICE" ] && echo $DEF_SLICE > $DBG/base_slice_ns
  [ -n "$TIMERS_STOPPED" ] && systemctl start $TIMERS_STOPPED 2>/dev/null
  rm -rf "$W"; chown -R "${SUDO_USER:-optimumpride}:" "$D" 2>/dev/null
}
trap cleanup EXIT
trap 'echo; echo "INTERRUPTED - cleaning up (finished runs are kept in $D/raw)"; exit 130' INT TERM HUP

start_sched() {   # $1 spec, $2 log, $3 probe library; sets SCHP; returns 1 if it never reached enabled
  local spec=$1 log=$2 lib=${3:-$LIB}; SCHP=""
  case "$spec" in
    eevdf) return 0 ;;
    sx\ *) "$SXB/scx_straggler" ${spec#sx} "$lib" > "$log" 2>&1 & SCHP=$! ;;
    scx\ *) local a=${spec#scx }; set -- $a; local bin=$SCX/$1; shift; "$bin" "$@" > "$log" 2>&1 & SCHP=$! ;;
    *) echo "unknown scheduler spec: $spec" > "$log"; return 1 ;;
  esac
  for _ in $(seq 1 60); do [ "$(cat $SXD/state)" = enabled ] && return 0; kill -0 $SCHP 2>/dev/null || break; sleep 0.5; done
  kill -INT $SCHP 2>/dev/null; wait $SCHP 2>/dev/null; SCHP=""; return 1
}
stop_sched() {    # $1 dmesg line count before start; prints ok / reason
  [ -z "$SCHP" ] && { echo ok; return; }
  kill -INT $SCHP 2>/dev/null; wait $SCHP 2>/dev/null; SCHP=""
  for _ in $(seq 1 20); do [ "$(cat $SXD/state)" = disabled ] && break; sleep 0.5; done
  local l; l=$(dmesg | grep 'sched_ext: BPF scheduler' | tail -n +$(( $1 + 1 )) | grep ' disabled (' | tail -1)
  case "$l" in *"unregistered from user space"*) echo ok ;; "") echo "no-disable-line" ;; *) echo "EJECTED:${l##*disabled }" ;; esac
}
hogs_on()  { [ "$1" -gt 0 ] || return 0; stress-ng --cpu "$1" --cpu-method int64 -t 3600s > /dev/null 2>&1 & HOGP=$!; sleep 2; }
hogs_off() { [ -n "$HOGP" ] || return 0; kill -INT $HOGP 2>/dev/null; wait $HOGP 2>/dev/null; sleep 1; pkill stress-ng 2>/dev/null; HOGP=""; }

for bld in noomp omp; do BLIB=$LB/build-$bld/bin/libggml-cpu.so
cat > $W/bar_$bld.bt <<EOF
uprobe:$BLIB:ggml_barrier /pid == cpid/ { @s[tid] = nsecs; }
uretprobe:$BLIB:ggml_barrier /pid == cpid && @s[tid] != 0/ {
  \$d = nsecs - @s[tid]; @s[tid] = 0;
  @calls = count(); @wait_ns = sum(\$d); @hist_us = hist(\$d / 1000);
  if (\$d >= 100000) { @ge100us = count(); }
  if (\$d >= 1000000) { @ge1ms = count(); @ge1ms_ns = sum(\$d); }
  if (\$d >= 3000000) { @ge3ms = count(); }
}
END { clear(@s); }
EOF
done

cat > $W/one.py <<'PY'
# one.py LABEL REP THFILE BTFILE PERFCSV DLYOUT HOGS NTOK PPBTFILE -> prints one result line (key=value ...)
import csv, io, re, statistics as st, sys
lab, rep, thf, btf, pcsv, dly, hogs, ntok, ppbt = sys.argv[1:]; ntok = int(ntok)
rx = re.compile(r"^\s*([\d.]+)\s+\[(\d+)\]\s+(.+?)\[([\d/]+)\]\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s*$")
L, runL, runS, t0, t1 = [], 0.0, 0.0, None, None
for line in open(thf):
    m = rx.match(line)
    if not m: continue
    t, comm, sch, run = float(m.group(1)), m.group(3).strip(), float(m.group(6)), float(m.group(7))
    if comm.startswith("llama-bench"):
        L.append(sch); runL += run; t0 = t if t0 is None else t0; t1 = t
    elif comm.startswith("stress-ng"):
        runS += run
open(dly, "w").write("".join("%.4f\n" % x for x in L))
out = {"label": lab, "rep": rep, "hogs": hogs}
def rate(text, key="n_gen"):
    for r in csv.DictReader(io.StringIO(text)):
        if r.get(key) and r[key] != "0":
            return float(r["avg_ts"]), float(r["avg_ns"])
    return None, None
pr, _ = rate("\n".join(l for l in open(pcsv) if l.count(",") > 5))
out["tg_perf"] = "%.3f" % pr if pr else ""
if L:
    q = lambda a, p: sorted(a)[min(len(a) - 1, int(p * len(a)))]
    win = (t1 - t0) * 1000 or 1
    out.update(switches=len(L), delay_mean_ms="%.3f" % st.mean(L), delay_p50_ms="%.3f" % q(L, .5),
               delay_p90_ms="%.3f" % q(L, .9), delay_p99_ms="%.3f" % q(L, .99),
               delay_ge1ms_pct="%.1f" % (100 * sum(x >= 1 for x in L) / len(L)),
               llama_cpus="%.2f" % (runL / win), hog_cpus="%.2f" % (runS / win))
bt = open(btf).read()
br, bns = rate("\n".join(l for l in bt.splitlines() if l.count(",") > 5))
out["tg_bt"] = "%.3f" % br if br else ""
g = lambda k: (int(re.search(r"^@%s: (\d+)" % k, bt, re.M).group(1)) if re.search(r"^@%s: (\d+)" % k, bt, re.M) else 0)
calls, wait = g("calls"), g("wait_ns")
if calls:
    out.update(barrier_calls=calls, calls_per_token="%.1f" % (calls / 8.0 / ntok), wait_mean_us="%.1f" % (wait / calls / 1000),
               ge100us_pct="%.1f" % (100 * g("ge100us") / calls), ge1ms_pct="%.2f" % (100 * g("ge1ms") / calls),
               ge3ms_pct="%.2f" % (100 * g("ge3ms") / calls),
               ge1ms_share_of_wait_pct="%.1f" % (100 * g("ge1ms_ns") / wait if wait else 0))
    if bns:
        out["thread_time_in_barrier_pct"] = "%.1f" % (100 * wait / (8.0 * bns))
try:
    pt = open(ppbt).read()
except OSError:
    pt = ""
prr, prns = rate("\n".join(l for l in pt.splitlines() if l.count(",") > 5), "n_prompt")
gp = lambda k: (int(re.search(r"^@%s: (\d+)" % k, pt, re.M).group(1)) if re.search(r"^@%s: (\d+)" % k, pt, re.M) else 0)
pc, pw = gp("calls"), gp("wait_ns")
if prr:
    out["pp_bt"] = "%.2f" % prr
if pc:
    out.update(pp_barrier_calls=pc, pp_wait_mean_us="%.1f" % (pw / pc / 1000), pp_ge1ms_pct="%.2f" % (100 * gp("ge1ms") / pc))
    if prns:
        out["pp_thread_time_in_barrier_pct"] = "%.1f" % (100 * pw / (8.0 * prns))
print(" ".join("%s=%s" % kv for kv in out.items()))
PY

cat > $W/summ.py <<'PY'
# summ.py RESULTS_FILE -> table of means over reps per setup
import statistics as st, sys
from collections import OrderedDict
R = OrderedDict()
for line in open(sys.argv[1]):
    d = dict(kv.split("=", 1) for kv in line.split())
    R.setdefault(d["label"], []).append(d)
cols = [("tg_perf", "tg8 under perf"), ("tg_bt", "tg8 under bpftrace"), ("switches", "llama switches"),
        ("delay_p50_ms", "wait per switch p50 ms"), ("delay_p90_ms", "p90 ms"), ("delay_p99_ms", "p99 ms"),
        ("delay_ge1ms_pct", "switches waiting >=1 ms %"), ("llama_cpus", "llama CPUs"), ("hog_cpus", "hog CPUs"),
        ("calls_per_token", "barrier calls per thread per token"), ("wait_mean_us", "mean barrier wait us"),
        ("ge1ms_pct", "barrier waits >=1 ms %"), ("ge3ms_pct", "barrier waits >=3 ms %"),
        ("ge1ms_share_of_wait_pct", "share of barrier time in waits >=1 ms %"),
        ("thread_time_in_barrier_pct", "thread time spent waiting in barriers %"),
        ("pp_bt", "PREFILL pp64 tok/s under bpftrace"), ("pp_barrier_calls", "pp64 barrier calls (8 threads)"),
        ("pp_wait_mean_us", "pp64 mean barrier wait us"), ("pp_ge1ms_pct", "pp64 barrier waits >=1 ms %"),
        ("pp_thread_time_in_barrier_pct", "pp64 thread time waiting in barriers %")]
labs = list(R)
print("%-40s" % "measure (mean over reps)" + "".join("%16s" % l[:15] for l in labs))
for k, name in cols:
    row = ""
    for l in labs:
        v = [float(d[k]) for d in R[l] if d.get(k)]
        row += "%16s" % ("%.2f" % st.mean(v) if v else "-")
    print("%-40s%s" % (name, row))
print("reps: " + ", ".join("%s %d" % (l, len(R[l])) for l in labs))
PY

echo "mech.sh  $(date -u)  $(uname -r)  reps $REPS  -> $D"
[ "$(cat $SXD/state)" = disabled ] || { echo "STOP: sched_ext is not disabled"; exit 1; }
[ "$(pgrep -c stress-ng)" = 0 ] && [ "$(pgrep -c -x llama-bench)" = 0 ] && [ "$(pgrep -c -x bpftrace)" = 0 ] || { echo "STOP: stress-ng, llama-bench or bpftrace already running"; exit 1; }
[ "$(cat $DBG/base_slice_ns)" = "$DEF_SLICE" ] || { echo "STOP: base_slice_ns is not $DEF_SLICE"; exit 1; }
for t in sysstat-collect.timer sysstat-summary.timer sysstat-rotate.timer motd-news.timer upki-fetch.timer \
         apt-daily.timer apt-daily-upgrade.timer dpkg-db-backup.timer systemd-tmpfiles-clean.timer \
         e2scrub_all.timer xfs_scrub_all.timer fstrim.timer logrotate.timer man-db.timer fwupd-refresh.timer; do
  [ "$(systemctl is-active $t 2>/dev/null)" = active ] && systemctl stop $t 2>/dev/null && TIMERS_STOPPED="$TIMERS_STOPPED $t"
done
echo "timers paused:${TIMERS_STOPPED:- none}"
REC=$(HOME=$H bash $H/record.sh 2>/dev/null | sed -n 's/^saved //p' | head -1); echo "record: ${REC:-none}"
up=$(cut -d. -f1 $PROCF/uptime); [ "$up" -lt 900 ] && { echo "VM up ${up}s: waiting $((900 - up))s (fresh-boot rule)"; sleep $((900 - up)); }
"$B" -m "$M" -t 8 -p 128 -n 16 -r 1 > /dev/null 2>&1; echo "warm-up done"
# bpftrace check: the barrier probe must count exactly 8 threads x 790 barriers x NTOK tokens when idle
bpftrace -q $W/bar_noomp.bt -c "$B -m $M -t 8 -p 0 -n $NTOK -r 1 --no-warmup -o csv" > $RAW/probecheck.bt 2>&1
c=$(grep -o '^@calls: [0-9]*' $RAW/probecheck.bt | grep -o '[0-9]*$')
if [ "${c:-0}" = $((8 * 790 * NTOK)) ]; then echo "probe check: barrier calls = $c (8 x 790 x $NTOK, exact)"
else echo "STOP: barrier probe counted '${c:-nothing}', expected $((8 * 790 * NTOK)); see $RAW/probecheck.bt"; tail -5 $RAW/probecheck.bt; exit 1; fi
RES=$D/results.txt; : > $RES
NS=$(echo "$SETUPS" | wc -l); k=0
for rep in $(seq 1 $REPS); do
  while IFS='|' read -r lab sch sl n bld ev; do
    k=$((k + 1)); tag=${lab}_r$rep; kind=idle; [ "$n" -gt 0 ] && kind=load
    bld=${bld:-noomp}; ev=${ev:-X=1}; BB=$LB/build-$bld/bin/llama-bench; BT=$W/bar_$bld.bt
    [ -n "$sl" ] && echo "$sl" > $DBG/base_slice_ns
    dm0=$(dmesg | grep -c 'sched_ext: BPF scheduler')
    if ! start_sched "$sch" "$RAW/$tag.sched" "$LB/build-$bld/bin/libggml-cpu.so"; then
      echo "$(date -u +%T) [$k/$((NS * REPS))] $tag: scheduler did not start ($(tail -2 "$RAW/$tag.sched" | tr '\n' ' '))"
      [ -n "$sl" ] && echo $DEF_SLICE > $DBG/base_slice_ns; continue
    fi
    hogs_on "$n"
    env "$ev" perf sched record -q -o $W/$tag-$kind.data -- "$BB" -m "$M" -t 8 -p 0 -n $NTOK -r 1 --no-warmup -o csv > $W/$tag.pcsv 2> $W/$tag.perr
    prc=$?
    hogs_off; sleep 3; hogs_on "$n"
    env "$ev" bpftrace -q $BT -c "$BB -m $M -t 8 -p 0 -n $NTOK -r 1 --no-warmup -o csv" > $RAW/$tag.bt 2>&1
    brc=$?
    env "$ev" bpftrace -q $BT -c "$BB -m $M -t 8 -p 64 -n 0 -r 1 --no-warmup -o csv" > $RAW/$tag.pp.bt 2>&1
    hogs_off
    ok=$(stop_sched "$dm0")
    [ -n "$sl" ] && echo $DEF_SLICE > $DBG/base_slice_ns
    perf sched timehist -i $W/$tag-$kind.data 2>/dev/null > $W/$tag.th
    line=$(python3 $W/one.py "$lab" "$rep" $W/$tag.th $RAW/$tag.bt $W/$tag.pcsv $RAW/$tag.dly "$n" $NTOK $RAW/$tag.pp.bt 2>&1)
    gzip -c $W/$tag.th > $RAW/$tag.th.gz; cp $W/$tag.pcsv $RAW/$tag.perf.csv; rm -f $W/$tag-$kind.data $W/$tag.th
    if [ $prc = 0 ] && [ $brc = 0 ] && [ "$ok" = ok ] && [[ "$line" == label=* ]]; then
      echo "$line" >> $RES; echo "$(date -u +%T) [$k/$((NS * REPS))] $tag ok: $(echo "$line" | grep -o ' tg_perf=[^ ]*\| delay_p50_ms=[^ ]*\| wait_mean_us=[^ ]*\| thread_time_in_barrier_pct=[^ ]*' | tr '\n' ' ')"
    else
      echo "$(date -u +%T) [$k/$((NS * REPS))] $tag NOT USED: perf rc=$prc bpftrace rc=$brc sched=$ok parse='${line:0:120}'"
    fi
    sleep "$COOL"
  done <<< "$SETUPS"
done
PC=$D/probecost.txt
if [ "$PROBECOST" = 1 ]; then
echo; echo "===== probe cost: 10 pairs of tg32 at t8, no probe (A) vs probe-only loader (B), ABBA order =====   [$(date -u +%T) UTC]"
lastts() { python3 -c 'import csv,sys; r=[x["avg_ts"] for x in csv.DictReader(sys.stdin)]; print(r[-1] if r else "")' 2>/dev/null; }
probe_on() { "$SXB/scx_straggler" -p "$LIB" 104 > $W/pc.log 2>&1 & SCHP=$!; for _ in $(seq 1 40); do grep -q "probe only" $W/pc.log && return 0; sleep 0.5; done; return 1; }
probe_off() { kill -INT $SCHP 2>/dev/null; wait $SCHP 2>/dev/null; SCHP=""; grep '^arrivals=' $W/pc.log | tail -1; }
: > $PC
for i in $(seq 1 10); do
  if [ $((i % 2)) = 1 ]; then order="A B"; else order="B A"; fi
  a=""; b=""; cnt=""
  for x in $order; do
    if [ $x = A ]; then a=$("$B" -m "$M" -t 8 -p 0 -n 32 -r 1 --no-warmup -o csv 2>/dev/null | lastts)
    else
      if probe_on; then b=$("$B" -m "$M" -t 8 -p 0 -n 32 -r 1 --no-warmup -o csv 2>/dev/null | lastts); cnt=$(probe_off)
      else probe_off > /dev/null; cnt="probe did not start"; fi
    fi
    sleep 3
  done
  echo "pair $i ($order): no_probe=${a:-?} probe=${b:-?} | $cnt" | tee -a $PC
done
python3 - $PC <<'PY' | tee -a $PC
import re, statistics as st, sys
d, exact = [], 0
for l in open(sys.argv[1]):
    m = re.search(r"no_probe=([\d.]+) probe=([\d.]+)", l)
    if m:
        d.append(100 * (1 - float(m.group(2)) / float(m.group(1))))
    exact += "arrivals=202240 barriers=25280 straggler_runs=0" in l
if len(d) >= 2:
    ci = {10: 2.26, 9: 2.31, 8: 2.36, 7: 2.45, 6: 2.57, 5: 2.78}.get(len(d), 2.0) * st.stdev(d) / len(d) ** 0.5
    print("probe cost: mean %.2f%% (95%% CI %.2f to %.2f), median %.2f%%, %d pairs; exact counts in %d of %d probe runs" % (st.mean(d), st.mean(d) - ci, st.mean(d) + ci, st.median(d), len(d), exact, len(d)))
else:
    print("probe cost: not enough pairs (%d)" % len(d))
PY
fi
echo; echo "===== all runs done $(date -u) ====="
{ python3 $W/summ.py $RES; [ -s $PC ] && { echo; tail -1 $PC; }; } | tee $D/summary.txt
echo "results: $RES"; echo "summary: $D/summary.txt"
