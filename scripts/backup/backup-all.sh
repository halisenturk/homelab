#!/usr/bin/env bash
# backup-all.sh: run nightly by backup.service (03:30).
# Order: local backup → off-site (B2) + second disk. No step stops another one: if one small part of the local backup
# fails, the rest still leaves the house. Both targets are versioned, so an incomplete night never replaces a good one.
# Any failure → non-zero exit at the end → systemd OnFailure → Telegram (scripts/alerting).
set -uo pipefail
B="$(dirname "$0")"; FAIL=0
"$B/backup-local.sh" || { echo "ERROR: local backup incomplete or broken"; FAIL=1; }
"$B/backup-b2.sh"    || { echo "ERROR: B2"; FAIL=1; }
"$B/backup-disk.sh"  || { echo "ERROR: backup disk"; FAIL=1; }
exit $FAIL
