#!/bin/bash
# run_matrix.sh (v4: variant spinN sets GOMP_SPINCOUNT=N; v3: MODEL= and VREPS= may be set; v2: the probe library follows the cell's build) - runs every (configuration x cell) of a matrix file, REPS times, in a shuffled
# order that is the same every time (seeded). A configuration is a scheduler setup; a cell is a
# workload. Results go to ~/runs/<matrix>-<date>-<time>/results.csv, then summarize.py prints
# the tables. Run inside tmux:
#   sudo bash ~/week2/run_matrix.sh ~/week2/decisive.matrix 3
# Matrix line:  label | scheduler | eevdf base_slice_ns | variant | cells
#   scheduler: eevdf | simple | sx <scx_straggler options> | scx <binary in ~/scx/target/release> [args]
#              (the word LAYERED is replaced by ~/layered-infer.json)
#   base_slice_ns: blank = 2800000 (only meaningful with eevdf)
#   variant:   none | nice20 | batch | idlebg | passive | spinN (GOMP_SPINCOUNT=N for the OpenMP build)
#   cells:     build:threads:hogs:mode ...   mode c = constant background,
#              v = background 5 s on / 5 s off (pp128 only, VREPS reps per run, default 40)
# Optional environment: MODEL=/path/to/model.gguf (default Qwen2.5-7B-Instruct-Q4_K_M), VREPS=N
set -u
MAT=${1:?usage: sudo bash run_matrix.sh MATRIX_FILE [REPS]}
R=${2:-3}
H=${H:-/home/optimumpride}
LB=$H/llama.cpp; M=${MODEL:-$H/models/Qwen2.5-7B-Instruct-Q4_K_M.gguf}; VREPS=${VREPS:-40}
SXB=$H/linux-7.3/tools/sched_ext/build/bin; SCX=$H/scx/target/release
LIB=$LB/build-noomp/bin/libggml-cpu.so
SXD=${SXD:-/sys/kernel/sched_ext}; DBG=${DBG:-/sys/kernel/debug/sched}; PROCF=${PROCF:-/proc}
COOL=${COOL:-15}; NCPU=$(nproc); DEF_SLICE=2800000
HERE=$(cd "$(dirname "$0")" && pwd)

[ "$(id -u)" = 0 ] || { echo "Run it with sudo:  sudo bash $0 $*"; exit 1; }
[ -f "$MAT" ] || { echo "matrix file not found: $MAT"; exit 1; }
if [ -z "${NOTMUX:-}" ]; then
  p=$$; intmux=no
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' '); [ -z "$p" ] || [ "$p" -le 1 ] && break
    case "$(ps -o comm= -p "$p")" in tmux*) intmux=yes; break;; esac
  done
  [ $intmux = yes ] || { echo "Start tmux first (tmux new -s runs), then run this again inside it."; exit 1; }
fi

NAME=$(basename "$MAT" .matrix)
D=$H/runs/$NAME-$(date +%Y%m%d-%H%M); RAW=$D/raw; mkdir -p "$RAW"
cp "$MAT" "$D/"
exec > >(trap '' INT TERM; exec tee -a "$D/run.log") 2>&1
CSV=$D/results.csv
echo "session,rep,config,cell,build,threads,hogs,mode,variant,test,tok_s,avg_ns,stddev_ts,n_samples,rc,secs,bg_ops_s,bg_cpu_s,window_s,bg_share,sched_ok,arrivals,barriers,straggler_runs,boosts,lag_denied,tick_yields,kicks,record" > "$CSV"

# ---------------------------------------------------------------- cleanup
HOGP=""; BENCHP=""; SCHP=""; TIMERS_STOPPED=""
cleanup() {
  [ -n "$BENCHP" ] && kill "$BENCHP" 2>/dev/null
  [ -n "$HOGP" ] && kill -TERM "$HOGP" 2>/dev/null
  pkill stress-ng 2>/dev/null; pkill -x llama-bench 2>/dev/null
  [ -n "$SCHP" ] && kill -INT "$SCHP" 2>/dev/null
  for _ in $(seq 1 20); do [ "$(cat $SXD/state 2>/dev/null)" != enabled ] && break; sleep 0.5; done
  [ "$(cat $DBG/base_slice_ns 2>/dev/null)" != "$DEF_SLICE" ] && echo $DEF_SLICE > $DBG/base_slice_ns
  [ -n "$TIMERS_STOPPED" ] && systemctl start $TIMERS_STOPPED 2>/dev/null
  chown -R "${SUDO_USER:-optimumpride}:" "$D" 2>/dev/null
}
trap cleanup EXIT
trap 'echo; echo "INTERRUPTED - cleaning up (finished runs are kept in $CSV)"; exit 130' INT TERM

# ---------------------------------------------------------------- matrix
LABELS=(); SCHEDS=(); SLICES=(); VARIANTS=(); CELLS=()
while IFS= read -r line; do
  line=${line%%#*}; [ -z "${line// }" ] && continue
  IFS='|' read -r lab sch sl var cel <<< "$line"
  trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; echo "${s%"${s##*[![:space:]]}"}"; }
  lab=$(trim "$lab"); sch=$(trim "$sch"); sl=$(trim "$sl"); var=$(trim "$var"); cel=$(trim "$cel")
  [ -z "$lab" ] || [ -z "$sch" ] || [ -z "$cel" ] && { echo "bad matrix line: $line"; exit 1; }
  case "$var" in ""|none|nice20|batch|idlebg|passive) ;; spin*) [[ "$var" =~ ^spin[0-9]+$ ]] || { echo "bad variant '$var' in: $line"; exit 1; } ;; *) echo "bad variant '$var' in: $line"; exit 1;; esac
  for c in $cel; do [[ "$c" =~ ^(noomp|omp):[0-9]+:[0-9]+:[cv]$ ]] || { echo "bad cell '$c' in: $line"; exit 1; }; done
  LABELS+=("$lab"); SCHEDS+=("$sch"); SLICES+=("${sl:-$DEF_SLICE}"); VARIANTS+=("${var:-none}"); CELLS+=("$cel")
done < "$MAT"
NC=${#LABELS[@]}; [ "$NC" -gt 0 ] || { echo "no configurations in $MAT"; exit 1; }

# ---------------------------------------------------------------- helpers
cat > $D/bgcpu.py <<'PY'
import os, sys
out = []                                     # pid:ticks for every stress-ng process (utime + stime)
for p in os.listdir(sys.argv[1]):
    if not p.isdigit(): continue
    try:
        s = open(os.path.join(sys.argv[1], p, "stat")).read()
    except OSError:
        continue
    comm = s[s.index("(") + 1:s.rindex(")")]
    if comm.startswith("stress-ng"):
        f = s[s.rindex(")") + 2:].split()
        out.append("%s:%d" % (p, int(f[11]) + int(f[12])))
print(";".join(out) or "-")
PY
start_sched() {   # $1 spec, $2 log file, $3 probe library (build-specific); sets SCHP; returns 1 if it never reached enabled
  local spec=$1 log=$2 lib=${3:-$LIB}; SCHP=""
  case "$spec" in
    eevdf) return 0 ;;
    simple) "$SXB/scx_simple" > "$log" 2>&1 & SCHP=$! ;;
    sx|sx\ *) "$SXB/scx_straggler" ${spec#sx} "$lib" > "$log" 2>&1 & SCHP=$! ;;
    scx\ *) local a=${spec#scx }; a=${a//LAYERED/$H/layered-infer.json}; set -- $a
            local bin=$SCX/$1; shift; "$bin" "$@" > "$log" 2>&1 & SCHP=$! ;;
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
  case "$l" in *"unregistered from user space"*) echo ok ;; "") echo "no-disable-line" ;; *) echo "EJECTED:${l##*disabled }" | tr ',' ';' ;; esac
}

# ---------------------------------------------------------------- preflight
echo "run_matrix.sh  $(date -u)  matrix $MAT  reps $R  configs $NC  model $(basename "$M")  vreps $VREPS  -> $D"
[ -f "$M" ] || { echo "STOP: model file not found: $M"; exit 1; }
[[ "$VREPS" =~ ^[0-9]+$ ]] && [ "$VREPS" -ge 10 ] || { echo "STOP: VREPS must be a number >= 10 (got $VREPS)"; exit 1; }
[ "$(cat $SXD/state)" = disabled ] || { echo "STOP: sched_ext is not disabled"; exit 1; }
[ "$(pgrep -c stress-ng)" = 0 ] && [ "$(pgrep -c -x llama-bench)" = 0 ] || { echo "STOP: stress-ng or llama-bench already running"; exit 1; }
[ "$(cat $DBG/base_slice_ns)" = "$DEF_SLICE" ] || { echo "STOP: base_slice_ns is not $DEF_SLICE"; exit 1; }
for t in sysstat-collect.timer sysstat-summary.timer sysstat-rotate.timer motd-news.timer upki-fetch.timer \
         apt-daily.timer apt-daily-upgrade.timer dpkg-db-backup.timer systemd-tmpfiles-clean.timer \
         e2scrub_all.timer xfs_scrub_all.timer fstrim.timer logrotate.timer man-db.timer fwupd-refresh.timer; do
  [ "$(systemctl is-active $t 2>/dev/null)" = active ] && systemctl stop $t 2>/dev/null && TIMERS_STOPPED="$TIMERS_STOPPED $t"
done
echo "timers paused:${TIMERS_STOPPED:- none}"
REC=$(HOME=$H bash $H/record.sh 2>/dev/null | sed -n 's/^saved //p' | head -1); echo "record: ${REC:-none}"
up=$(cut -d. -f1 $PROCF/uptime); [ "$up" -lt 900 ] && { echo "VM up ${up}s: waiting $((900 - up))s (fresh-boot rule)"; sleep $((900 - up)); }
"$LB/build-noomp/bin/llama-bench" -m "$M" -t 8 -p 128 -n 16 -r 1 > /dev/null 2>&1; echo "warm-up done"

# ---------------------------------------------------------------- run list
ITEMS=()
for rep in $(seq 1 "$R"); do
  L=()
  for ci in $(seq 0 $((NC - 1))); do for cell in ${CELLS[$ci]}; do L+=("$rep|$ci|$cell"); done; done
  while IFS= read -r it; do ITEMS+=("$it"); done < <(printf '%s\n' "${L[@]}" | shuf --random-source=<(yes "$rep"))
done
echo "runs to do: ${#ITEMS[@]}"

# ---------------------------------------------------------------- one run
k=0
for it in "${ITEMS[@]}"; do
  k=$((k + 1)); IFS='|' read -r rep ci cell <<< "$it"
  lab=${LABELS[$ci]}; sch=${SCHEDS[$ci]}; sl=${SLICES[$ci]}; var=${VARIANTS[$ci]}
  IFS=: read -r b t n mode <<< "$cell"
  tag="r${rep}_${lab}_${b}_t${t}_n${n}_${mode}"
  pre=""; envv="X=1"; bgwrap=""
  case $var in nice20) pre="nice -n -20";; batch) pre="chrt -b 0";; idlebg) bgwrap="chrt --idle 0";; passive) envv="OMP_WAIT_POLICY=passive";; spin*) envv="GOMP_SPINCOUNT=${var#spin}";; esac
  if [ "$mode" = v ]; then targs="-p 128 -n 0 -r $VREPS"; else targs="-p 128 -n 16 -r 1"; fi
  [ "$sl" != "$DEF_SLICE" ] && echo "$sl" > $DBG/base_slice_ns
  dm0=$(dmesg | grep -c 'sched_ext: BPF scheduler')
  if ! start_sched "$sch" "$RAW/$tag.sched" "$LB/build-$b/bin/libggml-cpu.so"; then
    echo "$(date -u +%T) [$k/${#ITEMS[@]}] $tag: scheduler did not start ($(tail -2 "$RAW/$tag.sched" | tr '\n' ' '))"
    echo "$NAME,$rep,$lab,$cell,$b,$t,$n,$mode,$var,none,,,,,,,,,,,nostart,,,,,,,,$REC" >> "$CSV"
    [ "$sl" != "$DEF_SLICE" ] && echo $DEF_SLICE > $DBG/base_slice_ns
    continue
  fi
  HOGP=""; Y=""
  if [ "$n" -gt 0 ]; then
    if [ "$mode" = c ]; then
      Y=$RAW/$tag.bg.yaml
      $bgwrap stress-ng --cpu "$n" --cpu-method int64 -t 3600s --metrics-brief --yaml "$Y" > /dev/null 2>&1 & HOGP=$!
    else
      ( while :; do $bgwrap stress-ng --cpu "$n" --cpu-method int64 -t 5s > /dev/null 2>&1; sleep 5; done ) & HOGP=$!
    fi
    sleep 2
  fi
  c0=$(python3 $D/bgcpu.py /proc); w0=$(date +%s.%N)
  env "$envv" timeout 1800 $pre "$LB/build-$b/bin/llama-bench" -m "$M" -t "$t" $targs -o csv > "$RAW/$tag.csv" 2> "$RAW/$tag.err" &
  BENCHP=$!; wait $BENCHP; rc=$?; BENCHP=""
  w1=$(date +%s.%N); c1=$(python3 $D/bgcpu.py /proc)
  if [ -n "$HOGP" ]; then
    if [ "$mode" = c ]; then kill -INT $HOGP 2>/dev/null; else kill -TERM $HOGP 2>/dev/null; fi
    wait $HOGP 2>/dev/null; sleep 1; pkill stress-ng 2>/dev/null; HOGP=""
  fi
  cnt=$(grep '^arrivals=' "$RAW/$tag.sched" 2>/dev/null | tail -1); pol=$(grep '^policy:' "$RAW/$tag.sched" 2>/dev/null | tail -1)
  ok=$(stop_sched "$dm0")
  [ "$sl" != "$DEF_SLICE" ] && echo $DEF_SLICE > $DBG/base_slice_ns
  python3 - "$RAW/$tag.csv" "$CSV" "$NAME,$rep,$lab,$cell,$b,$t,$n,$mode,$var" "$rc" "$w0" "$w1" "$c0" "$c1" "${Y:-}" "$ok" "$cnt" "$pol" "$NCPU" "$REC" <<'PY'
import csv, os, re, sys
src, out, key, rc, w0, w1, c0, c1, y, ok, cnt, pol, ncpu, rec = sys.argv[1:]
f = key.split(","); W, N, mode = int(f[5]), int(f[6]), f[7]
win = float(w1) - float(w0)
snap = lambda t: dict((int(x.split(":")[0]), int(x.split(":")[1])) for x in t.split(";") if ":" in x)
s0, s1 = snap(c0), snap(c1)                  # only processes alive at both snapshots count
bgc = sum(s1[p] - s0[p] for p in s1 if p in s0) / os.sysconf("SC_CLK_TCK")
bgops = ""
if y:
    try:
        m = re.search(r"bogo-ops-per-second-real-time:\s*([\d.]+)", open(y).read()); bgops = m.group(1) if m else ""
    except OSError:
        pass
share = ""
if N > 0 and mode == "c" and win > 0:
    share = "%.3f" % (bgc / (win * N * min(1.0, int(ncpu) / (W + N))))
g = lambda k, s: (re.search(k + r"=(\d+)", s).group(1) if re.search(k + r"=(\d+)", s) else "")
counters = [g("arrivals", cnt), g("barriers", cnt), g("straggler_runs", cnt),
            g("boosts", pol), g("lag_denied", pol), g("tick_yields", pol), g("kicks", pol)]
rows = []
try:
    for r in csv.DictReader(open(src)):
        test = "pp%s" % r["n_prompt"] if r["n_prompt"] != "0" else "tg%s" % r["n_gen"]
        n = r.get("samples_ns", "").count(",") + 1 if r.get("samples_ns") else ""
        rows.append([test, r["avg_ts"], r.get("avg_ns", ""), r.get("stddev_ts", ""), str(n)])
except (OSError, KeyError):
    pass
if not rows:
    rows = [["none", "", "", "", ""]]
with open(out, "a") as fh:
    for t in rows:
        fh.write(",".join([key] + t + [rc, "%.1f" % win, bgops, "%.2f" % bgc, "%.2f" % win, share, ok] + counters + [rec]) + "\n")
print("pp/tg = " + " ".join("%s=%s" % (t[0], t[1][:6]) for t in rows) + ("  bg_share=" + share if share else ""))
PY
  echo "      ^ $(date -u +%T) [$k/${#ITEMS[@]}] $tag rc=$rc sched=$ok"
  sleep "$COOL"
done

echo; echo "===== all runs done $(date -u) ====="
python3 "$HERE/summarize.py" "$CSV" | tee "$D/summary.txt"
echo "results: $CSV"; echo "summary: $D/summary.txt"
