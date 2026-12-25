#!/usr/bin/env bash
#
# server-care: maintenance for a small Ubuntu server that runs Docker stacks and user services around the clock.
#
# The rule: it NEVER changes anything on its own. The default command is a report. Every command that changes something
#   1) lists what it will do            2) waits for you to type "yes"
#   3) waits until the machine is idle (backup, apt, a restarting container, a job of yours)
#   4) takes a restore point            5) runs as a systemd unit, so a lost SSH/VPN connection cannot cut it in half
#   6) compares every service with its state before, and says what did not come back. It never reboots.
#
# Not repeated here, because Ubuntu already does it: security updates (unattended-upgrades), old kernels, TRIM, log rotation.
#
# Install (once):  sudo bash server-care.sh install     → /usr/local/sbin/server-care, owned by root
# There is no password-less sudo rule for it, on purpose: the decision to update stays with a person.
set -uo pipefail
export LC_ALL=C.UTF-8 PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 022

SELF=$(readlink -f "${BASH_SOURCE[0]}")
INSTALLED=/usr/local/sbin/server-care
OWNER=${SUDO_USER:-$(id -un)}; [ "$OWNER" != root ] || OWNER=$(getent passwd 1000 | cut -d: -f1)
OWNER_HOME=$(getent passwd "$OWNER" | cut -d: -f6); OWNER_ID=$(id -u "$OWNER")
STATE=/var/lib/server-care; LOGS=/var/log/server-care; UNIT=server-care-job

# ---- Settings: change them here or in /etc/server-care.conf ----
STACKS=$OWNER_HOME/homelab/stacks              # one folder per Compose stack
NOTIFY=$OWNER_HOME/homelab/scripts/alerting/notify-failure.sh   # called as: NOTIFY <name> <text>
BACKUP_DIR=$OWNER_HOME/backups                 # one folder per day, YYYY-MM-DD
BACKUP_UNIT=backup                             # user timer + service of the nightly backup
BUSY_PROCESSES='ffmpeg|blender|rsync'          # while one of these runs, maintenance waits
WAIT_MINUTES=180                               # still busy after this long → postponed, nothing was changed
KEEP_POINTS=3                                  # restore points to keep
RELEASES_API=https://api.github.com            # where the newest version is looked up
HELPER_IMAGE=valkey/valkey:9-alpine            # any small image with tar, used to copy volumes
# image → GitHub repository (where the newest version is looked up)
declare -A REPO=(
  [ghcr.io/gethomepage/homepage]=gethomepage/homepage [ghcr.io/paperless-ngx/paperless-ngx]=paperless-ngx/paperless-ngx
  [n8nio/n8n]=n8n-io/n8n [portainer/portainer-ce]=portainer/portainer [louislam/uptime-kuma]=louislam/uptime-kuma
  [grafana/grafana]=grafana/grafana [prom/prometheus]=prometheus/prometheus [prom/node-exporter]=prometheus/node_exporter
  [ghcr.io/google/cadvisor]=google/cadvisor [amir20/dozzle]=amir20/dozzle [getwud/wud]=getwud/wud [tailscale/tailscale]=tailscale/tailscale )
# shellcheck disable=SC1091
[ ! -r /etc/server-care.conf ] || . /etc/server-care.conf
# Units that come and go by themselves: not part of the before/after comparison
TRANSIENT='^[a-z]+ (session-|user@|user-runtime|packagekit|fwupd|apt-|unattended|server-care|systemd-(timedated|hostnamed|localed|machined)|snap\.|gvfs-|xdg-|run-|virt|libvirtd)'

usage() { cat <<'U'
Nothing is changed by:
  server-care                     report: what is waiting for you, then the details
  server-care check               services only
  server-care stack               container versions: in use → newest
  server-care status              output of the running or last job

These list their plan and wait for "yes" (add --plan to only see the plan):
  sudo server-care update         Ubuntu packages, Docker, Tailscale...
  sudo server-care rollback       back to the package versions before the last update   (--list, --unhold)
  server-care stack <name>        move one Compose stack to the newest version; if it does not start, the old version AND its data return

  sudo bash server-care.sh install
U
}

# ------------------------------------------------------------------ common
WAITING=(); PROBLEM=0
title() { printf '\n== %s ==\n' "$1"; }
ok()    { printf '✅ %s\n' "$*"; }
line()  { printf '   %s\n' "$*"; }
warn()  { printf '⚠️  %s\n' "$*"; WAITING+=("$*"); }
bad()   { printf '❌ %s\n' "$*"; WAITING+=("$*"); PROBLEM=1; }
log()   { printf '[%s] %s\n' "$(date +%T)" "$*"; }
die()   { printf '%s\n' "$*"; exit 1; }
have()  { command -v "$1" >/dev/null 2>&1; }
need_root() { ((EUID == 0)) || die "This needs sudo:  sudo server-care $*"; }
as_owner() {  # user services and Compose files belong to the normal user
  if ((EUID == 0)); then runuser -u "$OWNER" -- env HOME="$OWNER_HOME" XDG_RUNTIME_DIR="/run/user/$OWNER_ID" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$OWNER_ID/bus" "$@"
  else XDG_RUNTIME_DIR="/run/user/$OWNER_ID" "$@"; fi
}
uctl() { as_owner systemctl --user "$@"; }
notify() { [ ! -x "$NOTIFY" ] || as_owner "$NOTIFY" server-care "$1" || true; }
confirm() { local a=''; printf '\nDo this? Type "yes": '; read -r a || true; [ "$a" = yes ] || { echo "Cancelled, nothing was changed."; exit 0; }; }

# ------------------------------------------------------------------ is somebody working?
# One reason per line. No output = maintenance would not interrupt anything right now.
busy() {
  local name state temporary p
  if systemctl is-active --quiet apt-daily.service apt-daily-upgrade.service || pgrep -x 'apt|apt-get|dpkg' >/dev/null; then echo "Ubuntu is updating itself"; fi
  while read -r name _; do [ -z "$name" ] || echo "scheduled job running: $name"; done < <(uctl list-units --type=service --state=activating --no-legend --plain 2>/dev/null)
  p=$(pgrep -l -u "$OWNER" -x "$BUSY_PROCESSES" | awk '{print $2}' | sort -u | paste -sd' '); [ -z "$p" ] || echo "at work: $p"
  have docker || return 0
  while read -r name state temporary; do
    case $state in restarting|starting) echo "container $state: ${name#/}" ;; esac
    [ "$temporary" != true ] || echo "temporary container running: ${name#/}"
  done < <(docker ps -q 2>/dev/null | xargs -r docker inspect -f '{{.Name}} {{if .State.Health}}{{if eq .State.Health.Status "starting"}}starting{{else}}{{.State.Status}}{{end}}{{else}}{{.State.Status}}{{end}} {{.HostConfig.AutoRemove}}' 2>/dev/null)
}
wait_idle() {  # idle twice in a row; returns 1 when the time is over
  local end=$(( SECONDS + WAIT_MINUTES * 60 )) quiet=0 now before=''
  while :; do
    now=$(busy)
    if [ -z "$now" ]; then (( ++quiet >= 2 )) && return 0; sleep "${POLL:-20}"; continue; fi
    quiet=0; [ "$now" = "$before" ] || { log "waiting for:"; sed 's/^/           · /' <<<"$now"; before=$now; }
    (( SECONDS < end )) || return 1
    sleep "${POLL:-20}"
  done
}

# ------------------------------------------------------------------ services
# "kind name state" for everything that is supposed to run. Taken before and after a change, then compared.
units() {
  local kind=$1; shift; local -a u
  mapfile -t u < <("$@" list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '{print $1}'); ((${#u[@]})) || return 0
  # Started by D-Bus or by a timer/socket: normal that they stop again
  "$@" show -p Id -p Type -p TriggeredBy "${u[@]}" 2>/dev/null | awk -v RS= -F'\n' -v kind="$kind" '{ id=t=by=""
    for (i=1;i<=NF;i++) { if ($i~/^Id=/) id=substr($i,4); if ($i~/^Type=/) t=substr($i,6); if ($i~/^TriggeredBy=/) by=substr($i,13) }
    if (t!="dbus" && t!="oneshot" && by=="") print kind, id, "running" }' | grep -vE "$TRANSIENT"
}
picture() {
  if have docker; then docker ps -aq 2>/dev/null | xargs -r docker inspect -f '{{if ne .HostConfig.RestartPolicy.Name "no"}}container {{slice .Name 1}} {{if and .State.Health (eq .State.Status "running")}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}{{end}}' 2>/dev/null | sed '/^$/d'; fi
  units system systemctl; units user uctl
  findmnt -rno TARGET,SOURCE -t ext4,xfs,btrfs,vfat 2>/dev/null | sed 's/^/mount /'
}
lost() {  # $1 before, $2 after → was fine, is not fine now
  awk 'function fine(s) { return s!="exited" && s!="unhealthy" && s!="restarting" && s!="dead" && s!="created" && s!="paused" }
       NR==FNR { if (fine($3)) was[$1" "$2]=$3; next } { is[$1" "$2]=$3 }
       END { for (k in was) if (!(k in is)) print k": not running"; else if (!fine(is[k])) print k": "is[k] }' "$1" "$2" | sort
}
check() {
  local name state policy restarts file x n=0 before=$PROBLEM
  title "Services"
  if have docker && ! docker info >/dev/null 2>&1; then bad "Docker is not answering (systemctl status docker)"
  elif have docker; then
    while read -r name state policy restarts; do
      { [ -n "$name" ] && [ "$policy" != no ]; } || continue
      n=$((n + 1)); case $state in running|healthy|starting) ;; *) bad "container $name: $state (docker logs --tail 50 $name)" ;; esac
      ((restarts <= 3)) || warn "container $name restarted itself $restarts times"
    done < <(docker ps -aq | xargs -r docker inspect -f '{{slice .Name 1}} {{if and .State.Health (eq .State.Status "running")}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}} {{.HostConfig.RestartPolicy.Name}} {{.RestartCount}}')
    for file in "$STACKS"/*/docker-compose.yml; do [ -f "$file" ] || continue       # written down, but never started
      while read -r x; do [ -z "$x" ] || bad "$(basename "$(dirname "$file")"): service '$x' does not exist (docker compose up -d)"
      done < <(comm -23 <(as_owner docker compose -f "$file" config --services 2>/dev/null | sort) <(as_owner docker compose -f "$file" ps -a --services 2>/dev/null | sort)); done
    [ "$PROBLEM" != "$before" ] || ok "$n containers, all running"
  fi
  x=$PROBLEM; PROBLEM=0
  while read -r name _; do [ -z "$name" ] || bad "failed system unit: $name (systemctl status $name)"; done < <(systemctl --failed --no-legend --plain)
  while read -r name _; do [ -z "$name" ] || bad "failed user unit: $name (journalctl --user -u $name -n 30)"; done < <(uctl --failed --no-legend --plain 2>/dev/null)
  for file in "$OWNER_HOME"/.config/systemd/user/timers.target.wants/*.timer; do [ -e "$file" ] || continue
    [ "$(uctl is-active "$(basename "$file")")" = active ] || bad "timer stopped: $(basename "$file")"; done
  ((PROBLEM)) || ok "no failed units, all timers active"
  ((x)) && PROBLEM=1
  if have tailscale; then [ "$(tailscale status --json 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["BackendState"])' 2>/dev/null)" = Running ] && ok "Tailscale connected" || bad "Tailscale is not connected"; fi
}
reboot_reason() {
  local newest; newest=$(find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' 2>/dev/null | sed 's/vmlinuz-//' | sort -V | tail -1)
  if [ -n "$newest" ] && [ "$newest" != "$(uname -r)" ]; then echo "new kernel $newest"; elif [ -f /var/run/reboot-required ]; then echo "requested by Ubuntu"; fi
}

# ------------------------------------------------------------------ report
report() {
  local list n x f age
  echo "server-care · $(date '+%F %H:%M') · $(uptime -p)"
  check
  title "Updates"
  list=$(apt list --upgradable 2>/dev/null | tail -n +2); n=$(grep -c . <<<"$list")
  if ((n)); then warn "$n packages can be updated: sudo server-care update"; else ok "no package is waiting"; fi
  x=$(stat -c %Y /var/lib/apt/periodic/update-stamp 2>/dev/null || echo 0); ((x == 0 || $(date +%s) - x < 3 * 86400)) || warn "the package list is $(( ($(date +%s) - x) / 86400 )) days old (apt-daily.timer)"
  # A release upgrade disables third-party sources. Nothing fails after that: the programs simply never get an update again.
  list=$(apt list --installed 2>/dev/null)
  for x in docker-ce tailscale nodejs; do ! grep -q "^$x/.*local\]" <<<"$list" || warn "$x gets no updates: its apt source is disabled"; done
  x=$(apt-mark showhold 2>/dev/null | paste -sd' '); [ -z "$x" ] || warn "held packages, not updated: $x (sudo server-care rollback --unhold)"
  [ -z "$(dpkg --audit 2>/dev/null)" ] || bad "half-installed packages (sudo dpkg --configure -a)"
  x=$(reboot_reason); if [ -n "$x" ]; then warn "reboot needed when it suits you: $x"; else ok "no reboot needed"; fi
  list=$(versions | awk -F'\t' '$5=="new"{print "   " $1 ": " $3 " → " $4}')
  if [ -n "$list" ]; then echo "$list"; warn "$(wc -l <<<"$list") images have a newer version: server-care stack"; fi
  title "Backup"
  x=$(as_owner find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name '20??-??-??' 2>/dev/null | sort | tail -1)
  if [ -z "$x" ]; then bad "no backup in $BACKUP_DIR"; else
    age=$(( ($(date +%s) - $(stat -c %Y "$x")) / 3600 )); if ((age > 30)); then bad "the last backup is $age hours old"; else ok "$(basename "$x"), $age hours ago"; fi; fi
  [ "$(uctl show "$BACKUP_UNIT.service" -p Result --value 2>/dev/null)" = success ] || bad "the last backup job failed (journalctl --user -u $BACKUP_UNIT -n 40)"
  title "Machine"
  while read -r f x; do n=${x%\%}; if ((n >= 90)); then bad "$f is $x full"; elif ((n >= 80)); then warn "$f is $x full"; else line "$f $x full"; fi
  done < <(df --output=target,pcent -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs 2>/dev/null | tail -n +2)
  x=$(for f in /sys/class/hwmon/hwmon*; do case $(cat "$f/name") in coretemp|k10temp) cat "$f"/temp1_input ;; esac; done 2>/dev/null | sort -n | tail -1); [ -z "$x" ] || line "processor $((x / 1000)) °C"
  n=$(journalctl -k -b --no-pager -o cat 2>/dev/null | grep -ciE 'out of memory|i/o error|hardware error|nvme.*timeout|ext4-fs error'); ((n == 0)) || warn "$n hardware or memory errors in the kernel log (journalctl -k -b)"
  # Doors open to the network: anything new since the last report?
  f=$OWNER_HOME/.local/state/server-care-ports.txt; as_owner mkdir -p "$(dirname "$f")"
  list=$(ss -Htln 2>/dev/null | awk '{print $4}' | grep -vE '^(127\.|\[::1\]|\[::ffff:127)' | sed 's/%[^:]*:/:/' | awk -F: '$NF<32768' | sort -u)
  if [ -s "$f" ]; then x=$(comm -13 "$f" <(echo "$list") | paste -sd' '); [ -z "$x" ] || warn "new listening ports since the last report: $x (sudo ss -tlnp)"; fi
  as_owner tee "$f" <<<"$list" >/dev/null
  echo; if ((${#WAITING[@]})); then echo "WAITING FOR YOU (${#WAITING[@]})"; printf ' • %s\n' "${WAITING[@]}"; else echo "Nothing is waiting for you."; fi
  if [ "${1:-}" = --notify ] && ((${#WAITING[@]})); then notify "🧰 ${#WAITING[@]} waiting for you. First: ${WAITING[0]:0:200}"; fi
  return "$PROBLEM"
}

# ------------------------------------------------------------------ jobs that change something
background() {  # after the "yes" the work belongs to systemd: Docker or the VPN may restart, the terminal may die
  local job=$1 f t; shift; mkdir -p "$LOGS" "$STATE"; chmod 750 "$LOGS" "$STATE"
  ! systemctl is-active --quiet "$UNIT" || die "Another job is running: server-care status"
  f="$LOGS/$(date +%F_%H%M%S)-$job.log"; : >"$f"; ln -sfn "$f" "$LOGS/last.log"; systemctl reset-failed "$UNIT" 2>/dev/null
  systemd-run --quiet --unit="$UNIT" --collect -p StandardOutput="append:$f" -p StandardError="append:$f" -E POLL="${POLL:-20}" -E TRIES="${TRIES:-30}" \
    systemd-inhibit --what=shutdown:sleep --who=server-care --why="maintenance: $job" --mode=block "$SELF" "--run-$job" "$@" || die "Could not start"
  echo "Started. It goes on if the connection drops; look again with: sudo server-care status"; echo
  tail -n +1 -f "$f" & t=$!
  # systemd is silent for a moment while it updates itself: no answer does not mean finished
  while :; do case $(systemctl is-active "$UNIT" 2>/dev/null) in inactive|failed|unknown) break ;; esac; sleep 1; done
  sleep 1; kill "$t" 2>/dev/null; wait "$t" 2>/dev/null
  [[ $(grep '^RESULT' "$f" | tail -1) == 'RESULT: fine'* ]]
}
status() { local f; f=$(readlink "$LOGS/last.log" 2>/dev/null); systemctl is-active --quiet "$UNIT" && echo "A job is running." || echo "No job is running."; [ -z "$f" ] || { echo "$f"; tail -25 "$f"; }; }
begin() {
  exec 9>/run/server-care.lock; flock -n 9 || { echo "RESULT: another job is running"; exit 1; }
  log "server-care: $1"; wait_idle || { log "still busy after $WAIT_MINUTES minutes"; echo "RESULT: postponed, nothing was changed"; exit 75; }
  BEFORE=$(mktemp); picture >"$BEFORE"; log "before: $(wc -l <"$BEFORE") things running"
}
finish() {  # $1 = did the work itself fail? Services get up to 5 minutes to come back.
  local failed=$1 after i x; after=$(mktemp); log "comparing services"
  for i in $(seq 1 "${TRIES:-30}"); do picture >"$after"; x=$(lost "$BEFORE" "$after"); [ -z "$x" ] && ! grep -q ' starting$' "$after" && break; sleep 10; done
  if [ -n "$x" ]; then log "RAN BEFORE, DOES NOT RUN NOW:"; sed 's/^/   ❌ /' <<<"$x"; failed=1; else log "everything that ran before is running (try $i)"; fi
  check; x=$(reboot_reason); [ -z "$x" ] || log "reboot needed, no hurry: $x"
  ((PROBLEM)) && failed=1
  if ((failed)); then notify "🔴 maintenance ended with a problem: sudo server-care status"; echo "RESULT: PROBLEM (previous versions: sudo server-care rollback)"; exit 1; fi
  echo "RESULT: fine"; exit 0
}

APT=(apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -o DPkg::Lock::Timeout=600)
apt_plan() {  # package <TAB> old <TAB> new
  apt-get -s -o Debug::NoLocking=1 --with-new-pkgs upgrade 2>/dev/null | awk '/^Inst /{ p=$2; o="-"; i=3; if ($3~/^\[/) { o=$3; gsub(/[\[\]]/,"",o); i=4 } n=$i; sub(/^\(/,"",n); print p"\t"o"\t"n }'; }
update() {
  need_root update; local plan n x
  apt-get -qq update || echo "WARNING: some sources did not answer, going on with the others"
  plan=$(apt_plan); n=$(grep -c . <<<"$plan"); ((n)) || { echo "Nothing to update."; exit 0; }
  title "$n packages"; awk -F'\t' '{printf "   %-38s %s → %s\n",$1,$2,$3}' <<<"$plan"
  title "What you will notice"
  ! grep -qE '^(docker-ce|containerd\.io)\b' <<<"$plan" || line "Docker restarts: every container is down for a short time"
  ! grep -q '^tailscale' <<<"$plan" || line "Tailscale restarts: a remote connection drops for a few seconds"
  ! grep -qE '^(linux-image|libc6|systemd|dbus)' <<<"$plan" || line "a reboot will be needed afterwards (it is never done for you)"
  line "configuration files you changed are kept"; line "the old packages and /etc are saved first: sudo server-care rollback"
  x=$(busy); [ -z "$x" ] || { line "busy now, it will wait for (at most $WAIT_MINUTES min):"; sed 's/^/     · /' <<<"$x"; }
  [ "${1:-}" != --plan ] || exit 0
  confirm; background update
}
run_update() {
  begin update; export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l; local failed=0
  (( $(df --output=avail -BG / | tail -1 | tr -dc 0-9) >= 5 )) || { log "less than 5 GB free, nothing was updated"; finish 1; }
  restore_point || { log "no restore point, nothing was updated"; finish 1; }
  "${APT[@]}" --with-new-pkgs --download-only upgrade >/dev/null || { log "download failed, nothing was installed"; finish 1; }
  "${APT[@]}" --with-new-pkgs upgrade || { log "installation failed, repairing"; dpkg --configure -a; "${APT[@]}" -f install || failed=1; }
  finish "$failed"
}
restore_point() {  # the OLD version of every package that will change, plus /etc (ext4 has no snapshots)
  local dir pkg old deb scratch missing=0 now; now=$(date +%s)      # one moment for all packages, or each one would ask for its own archive
  dir="$STATE/points/$(date +%F_%H%M%S)"; mkdir -p "$dir/debs"; chmod 700 "$STATE/points" "$dir"; log "restore point $(basename "$dir")"
  apt_plan >"$dir/packages.tsv"; tar czf "$dir/etc.tar.gz" -C / etc 2>/dev/null; chmod 600 "$dir/etc.tar.gz"
  scratch=$(mktemp -d); chmod 755 "$scratch"; chown _apt "$scratch" 2>/dev/null
  while IFS=$'\t' read -r pkg old _; do
    [ "$old" != - ] && [[ $pkg != linux-* ]] || continue         # the old kernel stays on the disk anyway, in the GRUB menu
    deb="/var/cache/apt/archives/${pkg%%:*}_${old//:/%3a}_$(dpkg-query -W -f '${Architecture}' "$pkg" 2>/dev/null).deb"
    [ -f "$deb" ] || deb=$(find "$STATE/points" -path "*/debs/${deb##*/}" | head -1)     # after a rollback: an earlier restore point has it
    if [ -f "$deb" ]; then cp "$deb" "$dir/debs/"
    elif (cd "$scratch" && apt-get -qq download "$pkg=$old") 2>/dev/null || from_archive "$scratch" "$pkg" "$old"; then mv "$scratch"/*.deb "$dir/debs/"
    else missing=$((missing + 1)); echo "$pkg=$old" >>"$dir/missing.txt"; fi
  done <"$dir/packages.tsv"
  rm -rf "$scratch" "$STATE"/archive-*
  log "saved: $(find "$dir/debs" -name '*.deb' | wc -l) old packages, $(du -sh "$dir" | cut -f1)$( ((missing)) && echo ", $missing not found")"
  find "$STATE/points" -mindepth 1 -maxdepth 1 -name '20*' | sort | head -n -"$KEEP_POINTS" | xargs -r rm -rf --
  [ -s "$dir/etc.tar.gz" ] && [ -s "$dir/packages.tsv" ]
}
from_archive() {  # the mirrors only keep the newest version. snapshot.ubuntu.com has the archive as it was on the day the package was installed.
  local list day a; list=$(ls -t "/var/lib/dpkg/info/$2.list" "/var/lib/dpkg/info/$2:$(dpkg --print-architecture).list" 2>/dev/null | head -1)
  day=$(( ($(stat -c %Y "${list:-/var/lib/dpkg/status}") / 3600 + 1) * 3600 )); ((day < now)) || day=$((now - 60))
  day=$(date -ud "@$day" +%Y%m%dT%H%M%SZ); a="$STATE/archive-$day"
  local -a opt=(-o Dir::Etc::SourceParts="$a/sources" -o Dir::Etc::SourceList=/dev/null -o Dir::State::Lists="$a/lists")
  if [ ! -d "$a" ]; then mkdir -p "$a/lists/partial" "$a/sources"
    grep -v '^#' /etc/apt/sources.list.d/ubuntu.sources | awk -v RS= -v day="$day" '/ubuntu\.com/{print $0 "\nSnapshot: " day "\n"}' >"$a/sources/ubuntu.sources"
    timeout 300 apt-get -qq update "${opt[@]}" 2>/dev/null; fi
  (cd "$1" && apt-get -qq download "$2=$3" "${opt[@]}") 2>/dev/null
}
rollback() {
  need_root rollback; local dir x p plan=0
  case ${1:-} in
    --list) for dir in "$STATE"/points/20*; do [ ! -d "$dir" ] || echo "$(basename "$dir")  $(wc -l <"$dir/packages.tsv") packages"; done; exit 0 ;;
    --unhold) [ -s "$STATE/held" ] || { echo "Nothing is held by this script."; exit 0; }
      echo "These will be updated again: $(cat "$STATE/held")"; confirm; xargs apt-mark unhold <"$STATE/held"; rm -f "$STATE/held"; exit 0 ;;
    --plan) plan=1 ;; esac
  dir=$(find "$STATE/points" -mindepth 1 -maxdepth 1 -name '20*' 2>/dev/null | sort | tail -1)
  compgen -G "$dir/debs/*.deb" >/dev/null || die "No restore point with packages (an old kernel is in the GRUB menu, under Advanced options)"
  title "Back to $(basename "$dir")"
  for x in "$dir"/debs/*.deb; do p=$(dpkg-deb -f "$x" Package); printf '   %-38s %s → %s\n' "$p" "$(dpkg-query -W -f '${Version}' "$p:$(dpkg-deb -f "$x" Architecture)" 2>/dev/null)" "$(dpkg-deb -f "$x" Version)"; done
  [ ! -s "$dir/missing.txt" ] || line "stay as they are, no old copy: $(paste -sd' ' "$dir/missing.txt")"
  line "they are put on hold, or they would be updated again tomorrow (undo: sudo server-care rollback --unhold)"
  ((plan)) && exit 0
  confirm; background rollback "$dir"
}
run_rollback() {
  begin "rollback to $(basename "$1")"; export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l; local failed=0 x
  if "${APT[@]}" install --allow-downgrades "$1"/debs/*.deb; then
    for x in "$1"/debs/*.deb; do echo "$(dpkg-deb -f "$x" Package):$(dpkg-deb -f "$x" Architecture)"; done | sed 's/:all$//' >"$STATE/held"; xargs apt-mark hold <"$STATE/held" >/dev/null
  else dpkg --configure -a; failed=1; fi
  finish "$failed"
}

# ------------------------------------------------------------------ containers
versions() {  # stack <TAB> service <TAB> image <TAB> newest <TAB> same|new|unknown
  local file stack service image name tag repo
  for file in "$STACKS"/*/docker-compose.yml; do [ -f "$file" ] || continue; stack=$(basename "$(dirname "$file")")
    as_owner docker compose -f "$file" config --format json 2>/dev/null | python3 -I -c 'import json,sys; [print(sys.argv[1],k,v.get("image",""),sep="\t") for k,v in json.load(sys.stdin)["services"].items()]' "$stack" 2>/dev/null
  done | while IFS=$'\t' read -r stack service image; do
    image=${image#docker.io/}; name=${image%:*}; tag=${image##*:}; repo=${REPO[$name]:-}
    [ -n "$repo" ] || { printf '%s\t%s\t%s\t-\tunknown\n' "$stack" "$service" "$image"; continue; }
    ( new=$(newest "$repo"); state=same
      if [ -z "$new" ]; then new='?' state=unknown          # never "up to date" without having checked
      elif [ "${tag#v}" != "$new" ] && [ "$(printf '%s\n%s\n' "${tag#v}" "$new" | sort -V | tail -1)" = "$new" ]; then state=new; fi
      printf '%s\t%s\t%s\t%s\t%s\n' "$stack" "$service" "$image" "$new" "$state" ) &
  done | sort
}
newest() { curl -fsS --max-time 10 "$RELEASES_API/repos/$1/releases/latest" 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["tag_name"])' 2>/dev/null | sed -E 's/^n8n@//; s/^v//'; }
stack() {
  local s='' plan=0 x file list copy image new tag service failed=1 now i; local -A old; local -a vol
  for x in "$@"; do case $x in --plan) plan=1 ;; *) s=$x ;; esac; done
  if [ -z "$s" ]; then versions | awk -F'\t' '{printf "%s %-14s %-50s %s\n", ($5=="new"?"⬆️ ":$5=="same"?"✅":"· "), $1, $3, ($5=="new"?"→ "$4:"")}'; return 0; fi
  ((EUID)) || die "Run this one without sudo: the Compose files are yours"
  file="$STACKS/$s/docker-compose.yml"; [ -f "$file" ] || die "No such stack: $s"
  ! grep -qE '^\s*build:' "$file" || die "$s is built here: change its Dockerfile instead"
  list=$(versions | awk -F'\t' -v s="$s" '$1==s && $5=="new"')
  mapfile -t vol < <(docker compose -f "$file" config --format json | python3 -I -c 'import json,sys; [print(v["name"]) for v in (json.load(sys.stdin).get("volumes") or {}).values()]')
  title "$s"
  if [ -z "$list" ]; then line "no newer version; the same tag is pulled again (it may contain a security fix)"; fi
  while IFS=$'\t' read -r _ service image new _; do [ -n "$image" ] || continue; line "$image → $new   https://github.com/${REPO[${image%:*}]}/releases"
    tag=${image##*:}; tag=${tag#v}; [ "${tag%%.*}" = "${new%%.*}" ] || line "⚠️  new MAJOR version: read the release notes first"; done <<<"$list"
  line "pull → stop → copy the data (${vol[*]:-no volume}) → start → watch. If it does not start, the old version and the old data return."
  ((plan)) && return 0
  confirm; wait_idle || die "Still busy, nothing was changed."
  copy="$OWNER_HOME/.local/state/server-care/$s-$(date +%F_%H%M%S)"; mkdir -p "$copy"; chmod 700 "$copy"; cp -p "$file" "$copy/"
  # Remember the images by id, not by name: the tag may be the same (postgres:18) with different content
  while read -r x i; do old[$x]=$i; done < <(docker compose -f "$file" ps -a --format '{{.Image}}' | sort -u | while read -r x; do echo "$x $(docker image inspect -f '{{.Id}}' "$x" 2>/dev/null)"; done)
  while IFS=$'\t' read -r _ _ image new _; do [ -n "$image" ] || continue; tag=${image##*:}; [[ $tag != v* ]] || new="v$new"
    IMG=${image%:*} OLD=$tag NEW=$new python3 -I - "$file" <<'PY'
import os, re, sys
text = open(sys.argv[1]).read()
line = r"(?m)^(\s*image:\s*(?:docker\.io/)?" + re.escape(os.environ["IMG"]) + "):" + re.escape(os.environ["OLD"]) + r"(?=\s|$)"
open(sys.argv[1], "w").write(re.sub(line, lambda m: f"{m[1]}:{os.environ['NEW']}", text))
PY
  done <<<"$list"
  log "pulling"; docker compose -f "$file" pull -q || { cp -p "$copy/docker-compose.yml" "$file"; die "The image could not be downloaded, nothing was changed."; }
  log "stopping and copying the data"; docker compose -f "$file" stop --timeout 60 >/dev/null 2>&1
  for x in "${vol[@]}"; do docker run --rm --network none -v "$x":/v:ro -v "$copy":/b "$HELPER_IMAGE" sh -c "tar czf /b/$x.tar.gz -C /v . && chown $(id -u):$(id -g) /b/$x.tar.gz" ||
    { cp -p "$copy/docker-compose.yml" "$file"; docker compose -f "$file" start; die "The data could not be copied; the old version was started again."; }; done
  log "starting"; docker compose -f "$file" up -d 2>&1 | tail -3
  for i in $(seq 1 "${TRIES:-18}"); do sleep 10
    now=$(docker compose -f "$file" ps -aq | xargs -r docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}} {{.RestartCount}}')
    ((i >= 3)) || continue
    ! grep -qE '^(exited|restarting|dead)|unhealthy| [2-9][0-9]*$' <<<"$now" || break
    grep -qvE '^running (healthy|-) 0$' <<<"$now" || { failed=0; break; }; done
  if ((failed)); then
    log "it did not start properly:"; docker compose -f "$file" logs --tail 15 2>&1 | sed 's/^/   /'; log "GOING BACK"
    docker compose -f "$file" down --timeout 60 >/dev/null 2>&1; cp -p "$copy/docker-compose.yml" "$file"
    for x in "${!old[@]}"; do [ -z "${old[$x]}" ] || docker tag "${old[$x]}" "$x"; done
    for x in "${vol[@]}"; do docker run --rm --network none -v "$x":/v -v "$copy":/b:ro "$HELPER_IMAGE" sh -c "find /v -mindepth 1 -delete; tar xzf /b/$x.tar.gz -C /v"; done
    docker compose -f "$file" up -d 2>&1 | tail -3; echo "RESULT: went back, $s runs the old version with its old data (copy: $copy)"; return 1; fi
  docker compose -f "$file" ps --format '   {{.Name}} {{.Image}} {{.Status}}'; echo "RESULT: fine. The data from before is kept in $copy; delete it when you are happy."
}

install_self() {
  need_root install; bash -n "$SELF" || die "Syntax error, not installed."
  install -o root -g root -m 755 "$SELF" "$INSTALLED"; mkdir -p "$STATE/points" "$LOGS"; chmod 750 "$STATE" "$LOGS"; chmod 700 "$STATE/points"
  ok "installed: $INSTALLED"; line "weekly report: enable systemd/server-care-report.timer as your normal user"
}
main() {
  local command=${1:-report}; shift || true
  case $command in
    report) report "$@" ;; --notify) report --notify ;; check) check; exit "$PROBLEM" ;; status) status ;;
    update) update "$@" ;; rollback) rollback "$@" ;; stack) stack "$@" ;; install) install_self ;;
    --run-update) need_root; run_update ;; --run-rollback) need_root; run_rollback "$@" ;;
    -h|--help|help) usage ;; *) echo "Unknown command: $command"; usage; exit 2 ;;
  esac
}
# On one line: bash has read all of it before it starts, so the file may be replaced while a job is running.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; exit; fi
