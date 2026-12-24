#!/usr/bin/env bash
# update-check.sh: step 1 of the monthly update routine. READ-ONLY: it answers "what should be updated?" and changes nothing.
# Usage: update-check.sh [folder with the Compose stacks]        needs: docker compose files, curl, jq
set -u
STACKS="${1:-$HOME/homelab/stacks}"
title() { printf '\n== %s ==\n' "$1"; }

title "1) Ubuntu packages"
echo "waiting: $(apt list --upgradable 2>/dev/null | tail -n +2 | wc -l)   (as of the last 'apt update')"
[ -f /var/run/reboot-required ] && echo "⚠️  reboot required" || echo "no reboot required"

title "2) Failed units (nothing listed = fine)"
systemctl --failed --no-legend --plain | sed 's/^/system: /'
systemctl --user --failed --no-legend --plain | sed 's/^/user:   /'

title "3) Docker images (in use → latest release)"
# image name → GitHub repository. One line per new stack.
declare -A REPO=(
  [ghcr.io/gethomepage/homepage]=gethomepage/homepage
  [ghcr.io/paperless-ngx/paperless-ngx]=paperless-ngx/paperless-ngx
  [ghcr.io/google/cadvisor]=google/cadvisor
  [n8nio/n8n]=n8n-io/n8n
  [portainer/portainer-ce]=portainer/portainer
  [louislam/uptime-kuma]=louislam/uptime-kuma
  [grafana/grafana]=grafana/grafana
  [prom/prometheus]=prometheus/prometheus
  [prom/node-exporter]=prometheus/node_exporter
  [amir20/dozzle]=amir20/dozzle
  [getwud/wud]=getwud/wud
  [tailscale/tailscale]=tailscale/tailscale
)
latest() { curl -fsS --max-time 10 "https://api.github.com/repos/$1/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' | sed -E 's/^n8n@//; s/^v//'; }
grep -HE '^\s*image:' "$STACKS"/*/docker-compose.yml | sed -E 's#^.*/([^/]+)/docker-compose.yml:\s*image:\s*#\1 #; s/\s*#.*//' |
while read -r stack image; do
  name=${image%:*}; tag=${image##*:}
  if [ -z "${REPO[$name]:-}" ]; then state="(not tracked here)"
  else
    new=$(latest "${REPO[$name]}")
    if   [ -z "$new" ]; then state="❔ no answer from GitHub"          # never report "up to date" without having checked
    elif [ "${tag#v}" = "$new" ]; then state="✅ up to date"
    else state="⬆️  $new"; fi
  fi
  printf '%-14s %-46s %s\n' "$stack" "$image" "$state"
done

title "4) Are the third-party apt sources still enabled?"
# A release upgrade disables them. Nothing fails after that: the programs simply never get another update.
# "local" in the apt list means: the installed version is not offered by any enabled source.
for package in docker-ce tailscale nodejs; do
  dpkg-query -W "$package" >/dev/null 2>&1 || continue
  if apt list --installed 2>/dev/null | grep -q "^$package/.*local\]"; then echo "❌ $package: no source, it will never be updated"
  else echo "✅ $package"; fi
done

title "5) Do the unit files in Git match the ones in use?"
different=0
for unit in "$HOME"/.config/systemd/user/*.service "$HOME"/.config/systemd/user/*.timer; do
  { [ -L "$unit" ] || [ ! -f "$unit" ]; } && continue
  cmp -s "$unit" "$(dirname "$STACKS")/systemd/$(basename "$unit")" || { echo "⚠️  differs or missing: $(basename "$unit")"; different=1; }
done
[ $different = 0 ] && echo "✅ identical"
exit 0
