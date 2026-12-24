#!/usr/bin/env bash
# backup-local.sh: DATA backup of every service on the server, without stopping anything and without sudo.
#
# Usage:   backup-local.sh [target_dir]      default: ~/backups/<today>  (last 7 kept, KEEP=10 to change)
# Takes:   Docker volumes (.tar.gz) · PostgreSQL dump · n8n workflows as readable JSON · systemd units, crontab,
#          libvirt VM/network XML · own apps (code + .env + SQLite data) · notes vault · selected /etc files
# Skips:   things that can be rebuilt (.venv, node_modules, dist), VM disks, big media (→ backup-disk.sh)
set -euo pipefail

TARGET="${1:-$HOME/backups/$(date +%F)}"
HELPER_IMAGE="valkey/valkey:9-alpine"      # small image that is already pulled and has tar
VOLUMES=(portainer_data n8n_data paperless_data paperless_media paperless_redisdata uptime-kuma_data caddy_tailscale_state caddy_caddy_data)
APPS=(app-one app-two app-three)          # folders under $HOME with your own projects
SQLITE_DBS=("$HOME/app-one/data/app.db" "$HOME/app-two/data/jobs.db")

log() { printf '[%s] %s\n' "$(date +%T)" "$*"; }
mkdir -p "$TARGET"; chmod 700 "$TARGET"
log "Target: $TARGET"

# 1) Docker volumes: a throw-away container mounts the volume READ-ONLY and tars it
for v in "${VOLUMES[@]}"; do
  if docker volume inspect "$v" >/dev/null 2>&1; then
    log "volume: $v"
    docker run --rm -v "$v":/v:ro -v "$TARGET":/b "$HELPER_IMAGE" \
      sh -c "tar czf /b/vol-$v.tar.gz -C /v . && chown $(id -u):$(id -g) /b/vol-$v.tar.gz && chmod 600 /b/vol-$v.tar.gz"
  else
    log "WARNING: volume missing, skipped: $v"
  fi
done

# 2) PostgreSQL: a real dump, not a copy of live database files
log "paperless database (pg_dump)"
docker exec paperless-db-1 pg_dump -U paperless -Fc paperless > "$TARGET/paperless-db.dump"

# 3) n8n workflows as readable JSON (the volume backup has them too, this copy is diff-able)
log "n8n workflows"
mkdir -p "$TARGET/n8n-workflows"
docker exec n8n_automation sh -c 'rm -rf /tmp/exp && mkdir -p /tmp/exp && n8n export:workflow --all --separate --output=/tmp/exp/ >/dev/null 2>&1'
docker cp n8n_automation:/tmp/exp/. "$TARGET/n8n-workflows/" >/dev/null
docker exec n8n_automation rm -rf /tmp/exp

# 4) Recipes: how things are wired (units, cron, VMs, compose files incl. .env → folder is 700)
log "systemd units, crontab, VM definitions, stacks"
mkdir -p "$TARGET/systemd-user" "$TARGET/vm"
cp ~/.config/systemd/user/*.service ~/.config/systemd/user/*.timer "$TARGET/systemd-user/"
crontab -l > "$TARGET/crontab.txt" 2>/dev/null || true
for vm in $(virsh -c qemu:///system list --all --name); do virsh -c qemu:///system dumpxml "$vm" > "$TARGET/vm/$vm.xml"; done
for n in $(virsh -c qemu:///system net-list --all --name); do virsh -c qemu:///system net-dumpxml "$n" > "$TARGET/vm/net-$n.xml"; done
tar czf "$TARGET/stacks.tar.gz" -C "$HOME/homelab" stacks

# 5) Own apps: code + .env + data. SQLite is copied with the backup API (a plain cp can catch a half-written file)
log "own apps (code + .env + data)"
mkdir -p "$TARGET/apps"
for db in "${SQLITE_DBS[@]}"; do
  [ -f "$db" ] || continue
  name=$(echo "${db#$HOME/}" | tr '/' '_')
  python3 -I -c 'import sqlite3,sys; s=sqlite3.connect(sys.argv[1]); d=sqlite3.connect(sys.argv[2]); s.backup(d); d.close(); s.close()' "$db" "$TARGET/apps/$name"
done
for app in "${APPS[@]}"; do
  [ -d "$HOME/$app" ] || continue
  tar czf "$TARGET/apps/$app.tar.gz" -C "$HOME" \
    --exclude='.venv' --exclude='node_modules' --exclude='dist' --exclude='__pycache__' \
    --exclude='*.db' --exclude='*.db-wal' --exclude='*.db-shm' --exclude='logs' "$app"
done

# 6) Notes vault as an UNCOMPRESSED tar: restic then uploads only the changed chunks.
#    With .tar.gz, one edited note would change the whole file.
log "notes vault, /etc settings"
tar cf "$TARGET/notes-vault.tar" --sort=name -C "$HOME" notes-vault
( ls -d /etc/samba/smb.conf /etc/ssh/sshd_config /etc/ssh/sshd_config.d /etc/sysctl.d /etc/docker/daemon.json \
    /etc/default/ufw /etc/fstab /etc/apt/sources.list.d /etc/smartd.conf 2>/dev/null || true ) \
  | tar czf "$TARGET/etc.tar.gz" -C / -T - 2>/dev/null

# 7) Verify: every archive must open
log "verify"
FAIL=0
for f in "$TARGET"/*.tar.gz "$TARGET"/apps/*.tar.gz; do tar tzf "$f" >/dev/null 2>&1 || { log "BROKEN: $f"; FAIL=1; }; done
tar tf "$TARGET/notes-vault.tar" >/dev/null 2>&1 || { log "BROKEN: notes-vault.tar"; FAIL=1; }
[ -s "$TARGET/paperless-db.dump" ] || { log "BROKEN: empty database dump"; FAIL=1; }
chmod -R go-rwx "$TARGET"
log "Done: $(du -sh "$TARGET" | cut -f1)  fail=$FAIL"

# 8) Rotation: only in the default folder, only when nothing failed
KEEP="${KEEP:-7}"
if [ -z "${1:-}" ] && [ "$FAIL" = 0 ]; then
  ls -1d "$HOME"/backups/20??-??-?? 2>/dev/null | sort | head -n -"$KEEP" | while read -r old; do log "removing old backup: $old"; rm -rf "$old"; done
fi
exit $FAIL
