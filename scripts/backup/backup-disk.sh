#!/usr/bin/env bash
# backup-disk.sh: versioned backup to a second internal 1 TB disk (restic).
# Takes:     latest local backup + big archives that don't fit the free off-site tier + the notes vault
# Retention: 7 daily + 5 weekly + 12 monthly. restic never writes the same chunk twice, so it grows slowly.
# Protects against: main disk failure, accidental deletion. (Fire/theft → the B2 copy.)
# Look:      backup-disk.sh snapshots
# Restore:   backup-disk.sh restore latest --target /out --include /src/notes-vault/...   (→ ~/restore)
# Safety:    the container runs with --network none (this job never needs the internet) and as the normal user.
#            The empty mount point is `chattr +i`, so nothing is written to the main disk if the backup disk is missing.
set -euo pipefail
DISK="${DISK:-/mnt/backupdisk}"; CONF="$HOME/.config/restic/b2.env"; IMAGE="restic/restic:0.20.0"
ARCHIVE="${ARCHIVE:-$HOME/archive}"; OUT="$HOME/restore"
log() { printf '[%s] %s\n' "$(date +%T)" "$*"; }

mountpoint -q "$DISK" || { log "ERROR: $DISK is not mounted"; exit 1; }
[ -w "$DISK" ] || { log "ERROR: $DISK is not writable"; exit 1; }
LATEST=$(ls -1d "$HOME"/backups/20??-??-?? 2>/dev/null | sort | tail -1)
[ -n "$LATEST" ] || { log "ERROR: no local backup"; exit 1; }
mkdir -p "$DISK/restic" "$HOME/.cache/restic-disk"; chmod 700 "$DISK/restic"
EXTRA=()   # optional folders: checked first, otherwise Docker would create the missing ones, empty and owned by root
for d in media incoming-videos; do if [ -d "$HOME/$d" ]; then EXTRA+=(-v "$HOME/$d":"/src/$d":ro); fi; done
[ "${1:-}" != restore ] || { mkdir -p "$OUT"; EXTRA+=(-v "$OUT":/out); }

restic() {
  docker run --rm --network none --user "$(id -u):$(id -g)" --env-file "$CONF" -e RESTIC_REPOSITORY=/repo --hostname homelab \
    -e RESTIC_CACHE_DIR=/cache -v "$HOME/.cache/restic-disk":/cache -v "$DISK/restic":/repo "${EXTRA[@]}" \
    -v "$LATEST":/src/latest-backup:ro -v "$ARCHIVE":/src/archive:ro -v "$HOME/notes-vault":/src/notes-vault:ro \
    "$IMAGE" "$@"
}
[ $# = 0 ] || { restic "$@"; exit; }

[ -f "$DISK/restic/config" ] || { log "creating repository"; restic init; }
log "1) backup";  restic backup /src --host homelab --tag daily --exclude node_modules --exclude .venv
log "2) forget";  restic forget --host homelab --group-by host --keep-daily 7 --keep-weekly 5 --keep-monthly 12 --prune --quiet
if [ "$(date +%u)" = 7 ]; then log "3) Sunday check (structure + 5% of data)"; restic check --read-data-subset=5%; fi
restic snapshots --compact | tail -3
log "Done · $(df -h "$DISK" | awk 'NR==2{print $3" used, "$4" free"}')"
