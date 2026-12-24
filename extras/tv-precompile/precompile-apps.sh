#!/usr/bin/env bash
# A slow Android TV: after every app update it recompiles the app while you are using it (laggy for days).
# This script asks the TV to compile ahead of time, only for apps that changed since last run.
# Usage:  TV=<address>:5555 APPS="com.example.one com.example.two" ./precompile-apps.sh
set -u
: "${TV:?TV address}" "${APPS:?list of app packages}"
STATE="${STATE:-$HOME/.local/state/tv-precompile}"
mkdir -p "$STATE"

tv() { timeout "${WAIT:-30}" adb -s "$TV" shell "$@" </dev/null 2>/dev/null | tr -d '\r'; }

timeout 10 adb connect "$TV" >/dev/null 2>&1
# TV switched off is not a failure: stop quietly
[ "$(tv echo ok)" = "ok" ] || { echo "TV unreachable, nothing to do"; exit 0; }

for app in $APPS; do
  version=$(tv dumpsys package "$app" | grep -m1 lastUpdateTime | tr -d ' ')
  [ -z "$version" ] && continue                                     # not installed
  [ "$(cat "$STATE/$app" 2>/dev/null)" = "$version" ] && continue   # nothing new
  if WAIT=900 tv cmd package compile -m speed -f "$app" | grep -q Success; then
    echo "$version" > "$STATE/$app"
    echo "$app: ready"
  else
    echo "$app: failed, will retry next time"
  fi
done
