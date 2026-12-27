#!/bin/bash
# Builds Downpour from this source and puts it in your Applications folder. Run it again after changes.
set -euo pipefail
cd "$(dirname "$0")/.."
APP=dist/Downpour.app
if [ ! -d "$APP" ] || [ -n "$(find Sources Extension Extension-Firefox Assets Package.swift -newer "$APP/Contents/Info.plist" -print -quit)" ]; then
  xcrun --find swift >/dev/null 2>&1 || { echo "Apple's developer tools are needed. Install them with: xcode-select --install"; exit 1; }
  echo "Building Downpour. This takes a minute or two the first time."
  scripts/build-app.sh release dist 2>&1 | grep -E "error|Built" || { echo "The build failed. Run scripts/build-app.sh to see why."; exit 1; }
fi

TARGET=/Applications; [ -w "$TARGET" ] || { TARGET="$HOME/Applications"; mkdir -p "$TARGET"; }
if pgrep -xq Downpour; then
  echo "Closing the running copy. Downloads continue when it opens again."
  osascript -e 'tell application id "io.github.useronezero.downpour" to quit' >/dev/null 2>&1 || true
  for _ in $(seq 1 40); do pgrep -xq Downpour || break; sleep 0.25; done
fi
rm -rf "$TARGET/Downpour.app"
cp -R "$APP" "$TARGET/"
echo "Installed in $TARGET"
open "$TARGET/Downpour.app"
