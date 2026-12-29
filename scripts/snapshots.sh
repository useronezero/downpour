#!/bin/bash
# Saves pictures of every window, filled with made-up downloads. Nothing shows on the screen.
# Usage: snapshots.sh <output folder> ["finder" for only that window, "keys" to have it used with keyboard and mouse, or "links" for link services and copied links]
set -euo pipefail
cd "$(dirname "$0")/.."; mkdir -p "$1"; OUT="$(cd "$1" && pwd)"; T="$(mktemp -d)"
trap 'kill $SERVER 2>/dev/null; rm -rf "$T"' EXIT; SERVER=
ENGINE=no scripts/build-app.sh debug "$T" 2>&1 | grep -E "error|Built"
for A in light dark; do
  node scripts/demo-server.mjs 8799 & SERVER=$!; sleep 0.4
  mkdir -p "$T/$A"; echo "{\"folder\":\"$T/$A/Downloads\",\"showMenuBarIcon\":false}" > "$T/$A/settings.json"
  DOWNPOUR_APPEARANCE=$A DOWNPOUR_ONLY="${2:-}" DOWNPOUR_HOME="$T/$A" DOWNPOUR_SNAPSHOTS="$OUT" DOWNPOUR_DEMO=http://127.0.0.1:8799 "$T/Downpour.app/Contents/MacOS/Downpour" 2>/dev/null
  kill $SERVER; wait $SERVER 2>/dev/null || true
  if [ "${2:-}" = keys ]; then exit; fi
done
ls "$OUT"
