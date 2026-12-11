#!/bin/bash
# skewtest.sh - the skew_tick test: skew.matrix (5 reps, about 35 min) and the mechanism subset in
# skew.setups (5 reps, about 15 min). Results are named after the boot setting found in /proc/cmdline:
# runs/skewon-... and mech-skewon-... with skew_tick=1, otherwise skewoff (the control).
# Run inside tmux:  sudo bash ~/week4/skewtest.sh
HERE=$(cd "$(dirname "$0")" && pwd); CMDLINE=${CMDLINE_FILE:-/proc/cmdline}
[ "$(id -u)" = 0 ] || { echo "Run it with sudo:  sudo bash $0"; exit 1; }
if grep -qw 'skew_tick=1' "$CMDLINE"; then TAG=skewon; else TAG=skewoff; fi
echo "skewtest.sh  $(date -u)  boot command line: $(cat "$CMDLINE")  -> $TAG"
T=$(mktemp -d /tmp/skew.XXXXXX); cp "$HERE/skew.matrix" "$T/$TAG.matrix"
bash "$HERE/run_matrix.sh" "$T/$TAG.matrix" "${REPS:-5}"; rc=$?
rm -rf "$T"
[ $rc = 0 ] || { echo "STOP: the $TAG matrix did not finish; mechanism subset not started"; exit 1; }
MECH_SETUPS_FILE="$HERE/skew.setups" MECH_TAG=$TAG PROBECOST=0 bash "$HERE/mech.sh"
