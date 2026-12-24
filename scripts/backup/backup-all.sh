#!/usr/bin/env bash
# backup-all.sh: run nightly by backup.service (03:30).
# Order: local backup → off-site (B2) + second disk. If the local backup fails, stop.
# B2 and disk don't depend on each other: if one fails the other still runs, and the script exits non-zero
# at the end → systemd OnFailure → Telegram (scripts/alerting).
set -uo pipefail
B="$(dirname "$0")"; FAIL=0
"$B/backup-local.sh" || { echo "ERROR: local backup"; exit 1; }
"$B/backup-b2.sh"    || { echo "ERROR: B2"; FAIL=1; }
"$B/backup-disk.sh"  || { echo "ERROR: backup disk"; FAIL=1; }
exit $FAIL
