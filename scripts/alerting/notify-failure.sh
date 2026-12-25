#!/usr/bin/env bash
# notify-failure.sh: when a systemd user service FAILS, send a Telegram message.
# Why: a nightly job failed every night for two weeks and nobody noticed. Uptime Kuma checks "is the service up?",
#      not "did the scheduled job succeed?".
# How: in the job's [Unit] section:  OnFailure=notify-failure@%n.service  → systemd calls this with the unit name.
# Test by hand: notify-failure.sh test
# Another script can send its own sentence: notify-failure.sh <name> "<text>"   (server-care.sh does)
set -euo pipefail
SVC="${1:?unit name required}"
CONF="$HOME/homelab/stacks/monitoring/.env"     # same bot as Grafana alerts, no second copy of the token
get() { grep -oP "^$1=\K.*" "$CONF" | tr -d "\"'"; }
TOKEN=$(get TELEGRAM_BOT_TOKEN); CHAT=$(get TELEGRAM_CHAT_ID)
RESULT=$(systemctl --user show "$SVC" -p Result --value 2>/dev/null || true)
TEXT="${2:-🔴 homelab: $SVC failed (${RESULT:-unknown}, $(date '+%d/%m %H:%M')).
Log: journalctl --user -u $SVC -n 30}"
# The URL (with the token) goes through stdin, so the token never shows up in `ps`. Retries if the network is down.
printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TOKEN" |
  curl -fsS -m 20 --retry 6 --retry-delay 20 --retry-all-errors -K - \
    --data-urlencode "chat_id=$CHAT" --data-urlencode "text=$TEXT" >/dev/null
echo "notified: $SVC"
