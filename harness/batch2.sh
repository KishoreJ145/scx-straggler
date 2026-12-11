#!/bin/bash
# batch2.sh - b2.matrix (spin-then-block and 0.3 ms baselines, 5 reps, about 2.6 h), then the mechanism
# subset in mech2.setups (5 reps, about 25 min). Run inside tmux:  sudo bash ~/week4/batch2.sh
HERE=$(cd "$(dirname "$0")" && pwd)
[ "$(id -u)" = 0 ] || { echo "Run it with sudo:  sudo bash $0"; exit 1; }
echo "batch2.sh  $(date -u)"
bash "$HERE/run_matrix.sh" "$HERE/b2.matrix" "${REPS:-5}" || { echo "STOP: b2.matrix did not finish; mechanism subset not started"; exit 1; }
MECH_SETUPS_FILE="$HERE/mech2.setups" MECH_TAG=b2 PROBECOST=0 bash "$HERE/mech.sh"
