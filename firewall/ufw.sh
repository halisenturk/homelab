#!/usr/bin/env bash
# Deny everything, then open as narrowly as possible. Run with sudo, keeping a second SSH session open.
# Usage: sudo HOME_LAN=<network>/24 ./ufw.sh
set -euo pipefail
: "${HOME_LAN:?home network required, e.g. 192.0.2.0/24}"

ufw default deny incoming
ufw default allow outgoing
ufw allow in on tailscale0 comment 'my devices, private network'
ufw allow from "$HOME_LAN" to any port 22 proto tcp comment 'SSH, emergency access from the home LAN'
ufw allow in on br-monitor from 172.31.0.0/24 to any port 9100 proto tcp comment 'Prometheus -> node-exporter'
ufw allow in on br-kuma from 172.30.0.0/24 comment 'Uptime Kuma -> host services'
ufw enable
ufw status verbose

# Seeing the rule proves nothing: test from another device, outside the private network.
# And remember: `systemctl is-active ufw` can say "active" while `ufw status` says "inactive".
