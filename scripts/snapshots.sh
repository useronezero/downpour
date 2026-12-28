#!/bin/bash
# Saves pictures of every window, filled with made-up downloads. Nothing shows on the screen.
# Usage: snapshots.sh <output folder> [finder, for only that window]
set -euo pipefail
cd "$(dirname "$0")/.."; mkdir -p "$1"; OUT="$(cd "$1" && pwd)"; T="$(mktemp -d)"
scripts/build-app.sh debug "$T" 2>&1 | grep -E "error|Built"
mkdir -p "$T/home"; echo "{\"folder\":\"$T/Downloads\",\"showMenuBarIcon\":false}" > "$T/home/settings.json"
node scripts/demo-server.mjs 8799 & SERVER=$!; trap 'kill $SERVER; rm -rf "$T"' EXIT; sleep 0.4
DOWNPOUR_ONLY="${2:-}" DOWNPOUR_HOME="$T/home" DOWNPOUR_SNAPSHOTS="$OUT" DOWNPOUR_DEMO=http://127.0.0.1:8799 "$T/Downpour.app/Contents/MacOS/Downpour" 2>/dev/null
ls "$OUT"
