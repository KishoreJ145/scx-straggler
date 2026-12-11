#!/bin/bash
# c5check.sh - the overload check (C5 of sxcheck.sh) on its own, with a progress line for every
# llama-bench run so a long quiet stretch never looks like a hang. For each slice it runs
# scx_straggler -m DT for STRESS_S seconds under 16 hogs with llama-bench in a loop, then checks
# that the scheduler stayed enabled, unloaded cleanly, and that the kernel printed no stall/error.
#   sudo bash ~/week3/c5check.sh          (about 21 minutes; overnight.sh runs it after the sweep)
H=${H:-/home/optimumpride}
LB=$H/llama.cpp; M=$H/models/Qwen2.5-7B-Instruct-Q4_K_M.gguf
B=$LB/build-noomp/bin/llama-bench; LIB=$LB/build-noomp/bin/libggml-cpu.so
SX=$H/linux-7.3/tools/sched_ext/build/bin/scx_straggler
SXD=${SXD:-/sys/kernel/sched_ext}
STRESS_S=${STRESS_S:-600}; SLICES=${SLICES:-"1000 3000"}
[ "$(id -u)" = 0 ] || { echo "Run it with sudo:  sudo bash $0"; exit 1; }
OUT=$H/c5check-$(date +%Y%m%d-%H%M).txt; W=$(mktemp -d /tmp/c5check.XXXXXX)
exec > >(trap '' INT TERM HUP; exec tee "$OUT") 2>&1
P=0; F=0; FAILS=""
ok()  { echo "PASS  $1"; P=$((P+1)); }
bad() { echo "FAIL  $1   (expected: $2)"; F=$((F+1)); FAILS="$FAILS
  - $1"; }
info() { echo "INFO  $1"; }
SCHP=""; HOGP=""
cleanup() { [ -n "$HOGP" ] && kill -INT $HOGP 2>/dev/null; pkill stress-ng 2>/dev/null; pkill -x llama-bench 2>/dev/null
            [ -n "$SCHP" ] && kill -INT $SCHP 2>/dev/null; sleep 1; rm -rf "$W"; chown "${SUDO_USER:-optimumpride}:" "$OUT" 2>/dev/null; }
trap cleanup EXIT
trap 'echo; echo "INTERRUPTED - cleaning up"; exit 130' INT TERM HUP
sx_wait() { local i; for i in $(seq 1 "$2"); do [ "$(cat $SXD/state)" = "$1" ] && return 0; sleep 0.5; done; return 1; }

echo "c5check.sh  $(date -u)  $(uname -r)  slices(us): $SLICES  ${STRESS_S}s each"
for _ in $(seq 1 30); do   # right after the sweep, its last hogs may still be exiting
  [ "$(cat $SXD/state)" = disabled ] && [ "$(pgrep -c stress-ng)" = 0 ] && [ "$(pgrep -c -x llama-bench)" = 0 ] && break; sleep 1
done
[ "$(cat $SXD/state)" = disabled ] || { echo "STOP: sched_ext is not disabled"; exit 1; }
[ "$(pgrep -c stress-ng)" = 0 ] && [ "$(pgrep -c -x llama-bench)" = 0 ] || { echo "STOP: stress-ng or llama-bench already running"; exit 1; }
for s in $SLICES; do
  echo; echo "===== DT -s $s for ${STRESS_S} s under 16 hogs =====   [$(date -u +%H:%M:%S) UTC]"
  dm0=$(dmesg | grep -c 'sched_ext:')
  "$SX" -m DT -s "$s" "$LIB" 104 > $W/sx.log 2>&1 & SCHP=$!
  if ! sx_wait enabled 60; then
    bad "DT -s $s: scheduler did not start ($(tail -2 $W/sx.log | tr '\n' ' '))" "enabled"
    kill -INT $SCHP 2>/dev/null; wait $SCHP 2>/dev/null; SCHP=""; continue
  fi
  stress-ng --cpu 16 --cpu-method int64 -t ${STRESS_S}s --metrics-brief --yaml $W/st.yaml > /dev/null 2>&1 & HOGP=$!
  t0=$(date +%s); end=$(( t0 + STRESS_S - 10 )); runs=0; okruns=0; dropped=no
  while [ $(date +%s) -lt $end ]; do
    timeout 300 $B -m $M -t 8 -p 32 -n 4 -r 1 --no-warmup > /dev/null 2>&1 && okruns=$((okruns + 1)); runs=$((runs + 1))
    st=$(cat $SXD/state)
    echo "  run $runs done at +$(( $(date +%s) - t0 ))s, scheduler $st"
    [ "$st" = enabled ] || { dropped=yes; break; }
  done
  wait $HOGP 2>/dev/null; HOGP=""
  if [ "$dropped" = no ]; then ok "DT -s $s: scheduler stayed enabled through the overload"
  else bad "DT -s $s: scheduler state became '$(cat $SXD/state)'" "enabled the whole time"; fi
  info "DT -s $s: llama-bench runs finished: $okruns of $runs; $(grep '^policy:' $W/sx.log | tail -1)"
  info "DT -s $s: background $(grep -m1 -o 'bogo-ops-per-second-real-time: *[0-9.]*' $W/st.yaml)"
  kill -INT $SCHP 2>/dev/null; wait $SCHP 2>/dev/null; SCHP=""
  sx_wait disabled 20
  l=$(dmesg | grep 'sched_ext: BPF scheduler' | tail -1)
  case "$l" in *'"straggler" disabled (unregistered from user space)'*) ok "DT -s $s: unloaded cleanly";;
               *) bad "DT -s $s: last kernel line '${l#*] }'" "disabled (unregistered from user space)";; esac
  EJ=$(dmesg | grep 'sched_ext:' | tail -n +$((dm0 + 1)) | grep -iE 'stall|error|watchdog')
  if [ -z "$EJ" ]; then ok "DT -s $s: no watchdog or error lines from sched_ext"
  else bad "DT -s $s: sched_ext kernel lines: $(echo "$EJ" | head -2 | tr '\n' ' ')" "none"; fi
  sleep 15
done
echo; echo "===== SUMMARY: $P passed, $F failed   ($(date -u)) ====="
[ $F -gt 0 ] && echo "Failed:$FAILS"
echo "saved: $OUT"
