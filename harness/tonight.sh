#!/bin/bash
# tonight.sh - everything that needs no reboot, one after the other (about 7 hours):
#   improve.sh (B1 decode reference + B2 second model, ~3 h), batch2.sh (~3 h), skewtest.sh as the
#   skew_tick control run (~50 min). One sudo covers all three. Run inside tmux:  sudo bash ~/week4/tonight.sh
HERE=$(cd "$(dirname "$0")" && pwd)
[ "$(id -u)" = 0 ] || { echo "Run it with sudo:  sudo bash $0"; exit 1; }
if grep -qw 'skew_tick=1' "${CMDLINE_FILE:-/proc/cmdline}"; then echo "STOP: skew_tick=1 is set; tonight's runs need the normal boot"; exit 1; fi
bash "$HERE/improve.sh" && bash "$HERE/batch2.sh" && bash "$HERE/skewtest.sh" && echo "===== tonight.sh finished $(date -u) ====="
