#!/bin/bash
# Saves pictures of every window, filled with made-up downloads. Nothing shows on the screen.
# Usage: snapshots.sh <output folder> [only a part: "main" or "finder" for only that window, "links" for link services and copied links, "browser" for
# connecting one, "card" for the window of a single download, "add" for adding and choosing links and the panel in the menu bar. Or what is used with
# real keys and clicks: "list" for the main window, "keys" for that with results, "cardkeys" for that of a single download, "hands" for adding links,
# "delete" for deleting, "fields" for the settings, "away" for files on a disk that doesn't answer, "leave" for quitting while a question is open]
# Several parts can run at the same time, if each has a port of its own and all use the same debug build: APP=<Downpour.app> PORT=8790 snapshots.sh ...
set -euo pipefail
cd "$(dirname "$0")/.."; mkdir -p "$1"; OUT="$(cd "$1" && pwd)"; T="$(mktemp -d)"
trap 'set +e; kill $(jobs -p) 2>/dev/null; rm -rf "$T"' EXIT
if [ -n "${APP:-}" ]; then cp -Rc "$APP" "$T/"; else ENGINE=no scripts/build-app.sh debug "$T" 2>&1 | grep -E "error|Built"; fi
take() { # light or dark, and a port of its own
  local A=$1 PORT=$2
  node scripts/demo-server.mjs "$PORT" & local SERVER=$!; sleep 0.4
  # Without an engine of its own, the app would fetch one from GitHub, which are 50 MB each time.
  mkdir -p "$T/$A"; echo "{\"folder\":\"$T/$A/Downloads\",\"showMenuBarIcon\":false,\"updatesEngine\":false}" > "$T/$A/settings.json"
  # Half of the data limit has been used up, a moment ago. The date counts from 2001.
  if [ "$PART" = fields ]; then
    echo "{\"folder\":\"$T/$A/Downloads\",\"showMenuBarIcon\":false,\"updatesEngine\":false,\"limitOn\":true,\"quota\":{\"isOn\":true,\"bytes\":10000000000,\"hours\":24}}" > "$T/$A/settings.json"
    echo "{\"began\":$(($(date +%s) - 978307200)),\"used\":5000000000}" > "$T/$A/data-use.json"
  fi
  DOWNPOUR_APPEARANCE=$A DOWNPOUR_ONLY="$PART" DOWNPOUR_PASTEBOARD="downpour-pictures-$$-$A" DOWNPOUR_HOME="$T/$A" DOWNPOUR_SNAPSHOTS="$OUT" DOWNPOUR_DEMO=http://127.0.0.1:$PORT "$T/Downpour.app/Contents/MacOS/Downpour" 2>/dev/null
  kill $SERVER; wait $SERVER 2>/dev/null || true; rm -rf "${T:?}/$A"
}
PART="${2:-}"; PORT=${PORT:-8799}; take light "$PORT" & LIGHT=$!
if [[ "$PART" != *keys && ! "$PART" =~ ^(list|delete|hands|fields|away|leave)$ ]]; then take dark $((PORT - 1)); fi
wait $LIGHT
ls "$OUT"
