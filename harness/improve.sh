#!/bin/bash
# improve.sh - the two extra runs before the report, one after the other (about 3 hours in all):
#   B1  dref.matrix: EEVDF at 2/4/6 threads x 0-8 hogs, the decode reference (main model), 5 reps
#   B2  m2.matrix:   the second model (Llama-3.2-3B-Instruct Q4_K_M), headline cells, 5 reps
# First it checks the second model file (size and SHA256) and that llama-bench loads it.
# Run inside tmux:  sudo bash ~/week4/improve.sh       (ONLY_B2=1 skips B1, ONLY_B1=1 skips B2)
H=${H:-/home/optimumpride}; HERE=$(cd "$(dirname "$0")" && pwd)
M2=${M2:-$H/models/Llama-3.2-3B-Instruct-Q4_K_M.gguf}
M2_SIZE=${M2_SIZE:-2019377696}; M2_SHA=${M2_SHA:-6c1a2b41161032677be168d354123594c0e6e67d2b9227c84f296ad037c728ff}
B=$H/llama.cpp/build-noomp/bin/llama-bench
[ "$(id -u)" = 0 ] || { echo "Run it with sudo:  sudo bash $0"; exit 1; }
echo "improve.sh  $(date -u)"
if [ -z "${ONLY_B1:-}" ]; then
  [ -f "$M2" ] || { echo "STOP: second model not found at $M2 (download it first)"; exit 1; }
  sz=$(stat -c %s "$M2")
  [ "$sz" = "$M2_SIZE" ] || { echo "STOP: $M2 is $sz bytes, expected $M2_SIZE (download incomplete? run the wget command again, it resumes)"; exit 1; }
  echo "checking SHA256 of $(basename "$M2") ..."
  sh=$(sha256sum "$M2" | cut -d' ' -f1)
  [ "$sh" = "$M2_SHA" ] || { echo "STOP: SHA256 $sh does not match $M2_SHA (corrupt download: delete the file and download again)"; exit 1; }
  echo "PASS  second model: $sz bytes, SHA256 matches"
  out=$("$B" -m "$M2" -t 8 -p 32 -n 4 -r 1 2>&1); rc=$?
  if [ $rc = 0 ] && echo "$out" | grep -q "tg4"; then echo "PASS  llama-bench loads the second model: $(echo "$out" | grep -E 'pp32|tg4' | awk -F'|' '{print $(NF-2) $(NF-1)}' | tr -s ' ' | tr '\n' ' ')"
  else echo "STOP: llama-bench could not run the second model (rc=$rc):"; echo "$out" | tail -5; exit 1; fi
fi
if [ -z "${ONLY_B2:-}" ]; then
  echo; echo "===== B1 decode reference (dref.matrix, 5 reps) ====="
  bash "$HERE/run_matrix.sh" "$HERE/dref.matrix" "${REPS:-5}" || { echo "STOP: B1 did not finish; B2 not started"; exit 1; }
fi
if [ -z "${ONLY_B1:-}" ]; then
  echo; echo "===== B2 second model (m2.matrix, 5 reps) ====="
  MODEL="$M2" VREPS=60 bash "$HERE/run_matrix.sh" "$HERE/m2.matrix" "${REPS:-5}"
fi
