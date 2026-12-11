#!/bin/bash
# demo.sh - the live comparison from my demo video, about 2 minutes: llama-bench with 8 threads on
# Qwen2.5-7B beside 2 CPU hogs, first under EEVDF (the default Linux scheduler), then under
# scx_straggler (policy DT, 1 ms slice). It prints both results and scx_straggler's counters, then
# stops the hogs and unloads the scheduler. Absolute speeds depend on the machine; the gap between
# the two runs is what matters.
#   sudo bash harness/demo.sh
# Optional environment: H (home with llama.cpp, linux-7.3, models; default: the sudo user's home),
# MODEL=/path/to/model.gguf, HOGS=N (default 2).
set -u
U=${SUDO_USER:-${USER:-root}}
H=${H:-$(getent passwd "$U" | cut -d: -f6)}
LB=$H/llama.cpp; M=${MODEL:-$H/models/Qwen2.5-7B-Instruct-Q4_K_M.gguf}
BENCH=$LB/build-noomp/bin/llama-bench; LIB=$LB/build-noomp/bin/libggml-cpu.so
SX=$H/linux-7.3/tools/sched_ext/build/bin/scx_straggler
SXD=${SXD:-/sys/kernel/sched_ext}; HOGS=${HOGS:-2}

[ "$(id -u)" = 0 ] || { echo "Run it with sudo:  sudo bash $0"; exit 1; }
for f in "$BENCH" "$LIB" "$SX" "$M"; do [ -e "$f" ] || { echo "STOP: not found: $f"; exit 1; }; done
command -v stress-ng > /dev/null || { echo "STOP: stress-ng is not installed (sudo apt install stress-ng)"; exit 1; }
[ "$(cat "$SXD/state")" = disabled ] || { echo "STOP: a sched_ext scheduler is already loaded ($(cat "$SXD/root/ops" 2>/dev/null)); stop it first"; exit 1; }

HOGP=""; SCHP=""; LOG=$(mktemp /tmp/scx_straggler-demo.XXXXXX)
cleanup() {
  [ -n "$SCHP" ] && { kill -INT "$SCHP" 2>/dev/null; wait "$SCHP" 2>/dev/null; }
  [ -n "$HOGP" ] && { kill -TERM "$HOGP" 2>/dev/null; wait "$HOGP" 2>/dev/null; }
}
trap cleanup EXIT
trap 'echo; echo "interrupted"; exit 130' INT TERM
say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
bench() { "$BENCH" -m "$M" -t 8 -p 128 -n 16 -r 1 2> /dev/null | grep '^|'; }

say "Scheduler now: sched_ext is $(cat "$SXD/state"), so EEVDF (the default) schedules every task"
say "Starting $HOGS CPU hogs (stress-ng --cpu $HOGS) as background load"
stress-ng --cpu "$HOGS" --cpu-method int64 -t 900s > /dev/null 2>&1 & HOGP=$!
sleep 2

say "Run 1: llama-bench, 8 threads, prefill (pp128) and decode (tg16), under EEVDF"
bench

say "Loading scx_straggler: dispatch boost (D) + tick yield (T), 1 ms slice"
"$SX" -m DT -s 1000 "$LIB" > "$LOG" 2>&1 & SCHP=$!
for _ in $(seq 1 60); do [ "$(cat "$SXD/state")" = enabled ] && break; kill -0 "$SCHP" 2>/dev/null || break; sleep 0.5; done
if [ "$(cat "$SXD/state")" != enabled ]; then echo "STOP: scx_straggler did not load:"; tail -5 "$LOG"; exit 1; fi
echo "sched_ext state: $(cat "$SXD/state"), scheduler: $(cat "$SXD/root/ops" 2>/dev/null)"

say "Run 2: the same llama-bench beside the same hogs, under scx_straggler"
bench

say "Unloading scx_straggler; its final counters:"
kill -INT "$SCHP" 2>/dev/null; wait "$SCHP" 2>/dev/null; SCHP=""
grep -E 'arrivals=|policy:' "$LOG" | tail -2
kill -TERM "$HOGP" 2>/dev/null; wait "$HOGP" 2>/dev/null; HOGP=""
say "Done: hogs stopped, sched_ext is $(cat "$SXD/state") again (back to EEVDF)"
rm -f "$LOG"
