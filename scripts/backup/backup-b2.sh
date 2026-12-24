#!/usr/bin/env bash
# backup-b2.sh: sends the latest local backup, ENCRYPTED, to Backblaze B2 with restic.
# Settings: ~/.config/restic/b2.env (S3 key, repository, restic password, Uptime Kuma push URL) — never in Git.
# restic is not installed on the host: pinned Docker image, cache in a named volume.
# 3-2-1: (1) local copy on the server (2) Syncthing → laptop (3) this script → B2 (off-site, encrypted)
# Retention: 7 daily + 4 weekly + 2 monthly snapshots.
# On success: push to Uptime Kuma. No push for 30 h → Kuma alerts on Telegram.
set -euo pipefail

CONF="$HOME/.config/restic/b2.env"
IMAGE="restic/restic:0.20.0"
log() { printf '[%s] %s\n' "$(date +%T)" "$*"; }

LATEST=$(ls -1d "$HOME"/backups/20??-??-?? 2>/dev/null | sort | tail -1)
[ -n "$LATEST" ] || { log "ERROR: no local backup"; exit 1; }
log "Sending: $LATEST ($(du -sh "$LATEST" | cut -f1))"

# Always mounted at the same path (/backup/latest) → restic compares with the previous snapshot and uploads only changes
restic() {
  docker run --rm --env-file "$CONF" --hostname homelab \
    -v restic_cache:/root/.cache/restic \
    -v "$LATEST":/backup/latest:ro \
    "$IMAGE" "$@"
}

log "1) backup";            restic backup /backup/latest --host homelab --tag daily --tag "$(basename "$LATEST")"
log "2) forget + prune";    restic forget --host homelab --group-by host --keep-daily 7 --keep-weekly 4 --keep-monthly 2 --prune
if [ "$(date +%u)" = 7 ]; then   # Sundays only: download and verify 5% of the data
  log "3) check";           restic check --read-data-subset=5%
fi
log "4) status";            restic snapshots --compact; restic stats --mode raw-data | grep -i 'total size' || true

PUSH=$(grep -oP '^KUMA_PUSH_URL=\K.*' "$CONF" || true)
[ -z "$PUSH" ] || { curl -fsS -m 10 "${PUSH%%\?*}?status=up&msg=B2-OK" >/dev/null && log "Kuma push sent"; }
log "Done"
