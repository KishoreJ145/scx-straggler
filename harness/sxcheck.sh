#!/bin/bash
# sxcheck.sh - acceptance test for scx_straggler v2 on the VM, before any measurement:
#   C1 the installed sources and binary are the new ones
#   C2 probe-only mode counts every barrier exactly; probe cost from 5 alternating pairs
#   C3 every mode loads, does its job (counters move) and unloads cleanly
#   C4 exact counts in scheduler mode (DT) with real llama-bench, idle and with 2 hogs,
#      and a speed gate: DT at idle must keep at least 85% of EEVDF's idle speed
#   C5 10 minutes of heavy overload (16 hogs + llama-bench) under DT with no watchdog ejection
# Run inside tmux:  sudo bash ~/week2/sxcheck.sh      (about 20 minutes)
H=${H:-/home/optimumpride}
LB=$H/llama.cpp; M=$H/models/Qwen2.5-7B-Instruct-Q4_K_M.gguf
B=$LB/build-noomp/bin/llama-bench; LIB=$LB/build-noomp/bin/libggml-cpu.so; TB=$LB/build-noomp/bin/test-barrier
SXDIR=$H/linux-7.3/tools/sched_ext; SX=$SXDIR/build/bin/scx_straggler
SXD=${SXD:-/sys/kernel/sched_ext}
STRESS_S=${STRESS_S:-600}
[ "$(id -u)" = 0 ] || { echo "Run it with sudo:  sudo bash $0"; exit 1; }
OUT=$H/sxcheck-$(date +%Y%m%d-%H%M).txt; W=$(mktemp -d /tmp/sxcheck.XXXXXX)
exec > >(trap '' INT TERM; exec tee "$OUT") 2>&1
P=0; F=0; FAILS=""; CUR=""
ok()  { echo "PASS  $1"; P=$((P+1)); }
bad() { echo "FAIL  $1   (expected: $2)"; F=$((F+1)); FAILS="$FAILS
  - [$CUR] $1"; }
info() { echo "INFO  $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1: $2"; else bad "$1: got '$2'" "$3"; fi; }
gt0() { if [ "${2:-0}" -gt 0 ] 2>/dev/null; then ok "$1: $2"; else bad "$1: got '${2}'" "more than 0"; fi; }
sec() { CUR=$1; echo; echo "===== $* =====   [$(date -u +%H:%M:%S) UTC]"; }
num() { echo "$2" | grep -o "$1=[0-9]*" | cut -d= -f2; }
SCHP=""; HOGP=""
cleanup() { [ -n "$HOGP" ] && kill -INT $HOGP 2>/dev/null; pkill stress-ng 2>/dev/null; pkill -x llama-bench 2>/dev/null; pkill -x test-barrier 2>/dev/null
            [ -n "$SCHP" ] && kill -INT $SCHP 2>/dev/null; sleep 1; rm -rf "$W"; chown "${SUDO_USER:-optimumpride}:" "$OUT" 2>/dev/null; }
trap cleanup EXIT
trap 'echo; echo "INTERRUPTED - cleaning up"; exit 130' INT TERM
sx_wait() { local i; for i in $(seq 1 "$2"); do [ "$(cat $SXD/state)" = "$1" ] && return 0; sleep 0.5; done; return 1; }
start_sx() { "$SX" "$@" > $W/sx.log 2>&1 & SCHP=$!; sx_wait enabled 60; }
stop_sx() {  # $1 label; checks a clean unload
  kill -INT $SCHP 2>/dev/null; wait $SCHP 2>/dev/null; SCHP=""
  sx_wait disabled 20
  local l; l=$(dmesg | grep 'sched_ext: BPF scheduler' | tail -1)
  case "$l" in *'"straggler" disabled (unregistered from user space)'*) ok "$1: unloaded cleanly";;
               *) bad "$1: last kernel line '${l#*] }'" "disabled (unregistered from user space)";; esac
}
lastts() { python3 -c 'import csv,sys; print([r["avg_ts"] for r in csv.DictReader(sys.stdin)][-1])' 2>/dev/null; }

echo "sxcheck.sh  $(date -u)  $(uname -r)"
[ "$(cat $SXD/state)" = disabled ] || { echo "STOP: sched_ext is not disabled"; exit 1; }

sec C1 "installed sources and binary"
for f in scx_straggler.bpf.c:46cdce15dc90970309479213c610fc19 scx_straggler.c:77104d96b9b4722dc0c44573b1a32500; do
  n=${f%%:*}; eq "$n content (whitespace-insensitive md5)" "$(tr -d ' \t\r\n' < $SXDIR/$n | md5sum | cut -d' ' -f1)" "${f#*:}"; done
eq "binary built after the sources" "$(find $SXDIR/scx_straggler.bpf.c $SXDIR/scx_straggler.c -newer $SX | wc -l)" "0"
"$SX" -m Q x.so > $W/u.txt 2>&1; eq "bad option is refused" "$?/$(grep -c usage $W/u.txt)" "1/1"

sec C2 "probe only: exact counts and probe cost (5 alternating pairs, tg32 at t8)"
$B -m $M -t 8 -p 0 -n 32 -r 1 > /dev/null 2>&1
no=(); yes=(); exact=0
for i in 1 2 3 4 5; do
  a=$($B -m $M -t 8 -p 0 -n 32 -r 1 --no-warmup -o csv 2>/dev/null | lastts); no+=("$a")
  "$SX" -p $LIB 104 > $W/p$i.log 2>&1 & SCHP=$!
  for _ in $(seq 1 40); do grep -q "probe only" $W/p$i.log && break; sleep 0.5; done
  b=$($B -m $M -t 8 -p 0 -n 32 -r 1 --no-warmup -o csv 2>/dev/null | lastts); yes+=("$b")
  kill -INT $SCHP; wait $SCHP 2>/dev/null; SCHP=""
  last=$(grep '^arrivals=' $W/p$i.log | tail -1)
  info "pair $i: no probe ${a:-?} | probe ${b:-?} | $last"
  [ "$last" = "arrivals=202240 barriers=25280 straggler_runs=0" ] && exact=$((exact + 1))
  sleep 5
done
eq "probe-only runs with exact counts" "$exact/5" "5/5"
python3 - "${no[@]}" "${yes[@]}" > $W/pc.txt <<'PY'
import statistics as st, sys
v = [float(x) for x in sys.argv[1:] if x]; n = len(v) // 2; a, b = v[:n], v[n:]
d = [100 * (1 - y / x) for x, y in zip(a, b)]
print("INFO  probe overhead per pair: " + " ".join("%.2f%%" % x for x in d))
print("INFO  probe overhead mean %.2f%%, median %.2f%% (Nov 13: 1.28%% from 3 pairs; Nov 23: 2.66%%)" % (st.mean(d), st.median(d)))
mu = st.mean(d)
if mu <= 3: print("PASS  probe overhead mean %.2f%% (go: at most 3%%)" % mu)
elif mu <= 10: print("PASS  probe overhead mean %.2f%% (3-10%%: continue, and the report must state this cost)" % mu)
else: print("FAIL  probe overhead mean %.2f%%   (expected: at most 10%%; above 10%% the per-barrier probe is too costly)" % mu)
PY

cat $W/pc.txt; grep -q '^FAIL' $W/pc.txt && { F=$((F+1)); FAILS="$FAILS
  - [C2] probe overhead above 10%"; } || P=$((P+1))

sec C3 "every mode loads, works and unloads (test-barrier 8 threads, 3 rounds, under 4 hogs)"
for args in "-x" "-m none" "-m DT" "-m DT -s 1000" "-m DTK"; do
  lab="mode [$args]"
  if ! start_sx $args $LIB 104; then bad "$lab: never reached enabled ($(tail -2 $W/sx.log | tr '\n' ' '))" "enabled"; kill -INT $SCHP 2>/dev/null; SCHP=""; continue; fi
  eq "$lab: ops name" "$(cat $SXD/root/ops)" "straggler"
  stress-ng --cpu 4 --cpu-method int64 -t 300s > /dev/null 2>&1 & HOGP=$!; sleep 1
  timeout 300 $TB 8 3 > $W/tb.txt 2>&1; rc=$?
  kill -INT $HOGP; wait $HOGP 2>/dev/null; HOGP=""; pkill stress-ng; sleep 2
  eq "$lab: test-barrier finished" "$rc" "0"
  eq "$lab: still enabled after the run" "$(cat $SXD/state)" "enabled"
  c=$(grep '^arrivals=' $W/sx.log | tail -1); p=$(grep '^policy:' $W/sx.log | tail -1)
  info "$lab: $c | $p"
  case "$args" in
    -x) eq "$lab: no arrivals counted without the probe" "$(num arrivals "$c")" "0" ;;
    *)  gt0 "$lab: arrivals counted" "$(num arrivals "$c")" ;;
  esac
  case "$args" in *D*) gt0 "$lab: boosts" "$(num boosts "$p")";; esac
  case "$args" in *T*) gt0 "$lab: tick yields" "$(num tick_yields "$p")";; esac
  case "$args" in *K*) gt0 "$lab: kicks" "$(num kicks "$p")";; *) eq "$lab: no kicks" "$(num kicks "$p")" "0";; esac
  stop_sx "$lab"
  sleep 3
done

sec C4 "exact counts and idle speed in scheduler mode (DT), real llama-bench"
idle_csv() { $B -m $M -t 8 -p 128 -n 16 -r 2 -o csv 2>/dev/null | python3 -c '
import csv, sys
d = {("pp" if r["n_prompt"] != "0" else "tg"): r["avg_ts"] for r in csv.DictReader(sys.stdin)}
print(d.get("pp", "0"), d.get("tg", "0"))' 2>/dev/null; }
E=$(idle_csv); info "EEVDF idle t8: pp128/tg16 = $E"
if start_sx -m DT $LIB 104; then
  S=$(idle_csv); info "DT idle t8:    pp128/tg16 = $S"
  python3 -c '
import sys
ep, et, sp, st = map(float, sys.argv[1:5])
for lab, a, b in (("pp128", ep, sp), ("tg16", et, st)):
    r = b / a if a else 0
    print(("PASS  DT idle %s keeps %.0f%% of EEVDF (gate: at least 85%%)" if r >= 0.85 else
           "FAIL  DT idle %s keeps only %.0f%% of EEVDF   (expected: at least 85%%; do not start the decisive run)") % (lab, 100 * r))
' $E $S > $W/gate.txt 2>&1
  cat $W/gate.txt; P=$((P + $(grep -c '^PASS' $W/gate.txt))); nf=$(grep -c '^FAIL' $W/gate.txt)
  [ "$(grep -c -E '^(PASS|FAIL)' $W/gate.txt)" = 2 ] || { nf=$((nf + 1)); echo "FAIL  speed gate could not be computed (EEVDF '$E', DT '$S')"; }
  [ "$nf" -gt 0 ] && { F=$((F + nf)); FAILS="$FAILS
  - [C4] DT speed gate failed"; }
  stop_sx "C4 DT (speed)"; sleep 3
else bad "C4: scheduler did not start for the speed gate" "enabled"; fi
if start_sx -m DT $LIB 104; then
  r1=$(timeout 300 $B -m $M -t 8 -p 0 -n 8 -r 1 --no-warmup -o csv 2>/dev/null | lastts); sleep 2.5
  c1=$(grep '^arrivals=' $W/sx.log | tail -1)
  eq "counts after idle t8 tg8 (8 x 790 x 8)" "${c1% straggler_runs=*}" "arrivals=50560 barriers=6320"
  stress-ng --cpu 2 --cpu-method int64 -t 900s > /dev/null 2>&1 & HOGP=$!; sleep 2
  r2=$(timeout 600 $B -m $M -t 8 -p 0 -n 4 -r 1 --no-warmup -o csv 2>/dev/null | lastts); sleep 2.5
  kill -INT $HOGP; wait $HOGP 2>/dev/null; HOGP=""; pkill stress-ng
  c2=$(grep '^arrivals=' $W/sx.log | tail -1); p2=$(grep '^policy:' $W/sx.log | tail -1)
  eq "counts after t8 tg4 with 2 hogs (cumulative)" "${c2% straggler_runs=*}" "arrivals=75840 barriers=9480"
  info "tok/s under DT: idle tg8 ${r1:-?}, tg4 with 2 hogs ${r2:-?} (one run each, not a result) | $p2"
  stop_sx "C4 DT"
else bad "C4: scheduler did not start" "enabled"; fi

sec C5 "overload: DT for $STRESS_S s under 16 hogs, llama-bench in a loop"
dm0=$(dmesg | grep -c 'sched_ext:')
if start_sx -m DT $LIB 104; then
  stress-ng --cpu 16 --cpu-method int64 -t ${STRESS_S}s --metrics-brief --yaml $W/st.yaml > /dev/null 2>&1 & HOGP=$!
  end=$(( $(date +%s) + STRESS_S - 10 )); runs=0; okruns=0; dropped=no
  while [ $(date +%s) -lt $end ]; do
    timeout 300 $B -m $M -t 8 -p 32 -n 4 -r 1 --no-warmup > /dev/null 2>&1 && okruns=$((okruns + 1)); runs=$((runs + 1))
    [ "$(cat $SXD/state)" = enabled ] || { dropped=yes; break; }
  done
  wait $HOGP 2>/dev/null; HOGP=""
  eq "scheduler stayed enabled through the overload" "$dropped" "no"
  info "llama-bench runs during overload: $okruns of $runs finished; $(grep '^policy:' $W/sx.log | tail -1)"
  info "background throughput: $(grep -m1 -o 'bogo-ops-per-second-real-time: *[0-9.]*' $W/st.yaml)"
  [ "$dropped" = no ] && stop_sx "C5 overload"
else bad "C5: scheduler did not start" "enabled"; fi
EJ=$(dmesg | grep 'sched_ext:' | tail -n +$((dm0 + 1)) | grep -iE 'stall|error|watchdog')
if [ -z "$EJ" ]; then ok "no watchdog or error lines from sched_ext during C5"; else bad "sched_ext kernel lines: $(echo "$EJ" | head -2 | tr '\n' ' ')" "none"; fi

echo; echo "===== SUMMARY: $P passed, $F failed   ($(date -u)) ====="
[ $F -gt 0 ] && echo "Failed:$FAILS"
echo "saved: $OUT"
