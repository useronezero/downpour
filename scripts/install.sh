#!/bin/bash
# Builds Downpour from this source and puts it in your Applications folder. Run it again after changes.
set -euo pipefail
cd "$(dirname "$0")/.."
APP=dist/Downpour.app
# The signature comes last. Without it, the build was cut short, and parts of the app are missing.
if [ ! -d "$APP" ] || [ -n "$(find Sources Extension Extension-Firefox Assets Package.swift -newer "$APP/Contents/Info.plist" -print -quit)" ] || ! codesign --verify --strict --deep "$APP" 2>/dev/null; then
  xcrun --find swift >/dev/null 2>&1 || { echo "Apple's developer tools are needed. Install them with: xcode-select --install"; exit 1; }
  echo "Building Downpour. This takes a minute or two the first time."
  scripts/build-app.sh release dist 2>&1 | grep -E "error|Built" || { echo "The build failed. Run scripts/build-app.sh to see why."; exit 1; }
fi

TARGET=/Applications; [ -w "$TARGET" ] || { TARGET="$HOME/Applications"; mkdir -p "$TARGET"; }
# Somebody else who is logged in on this Mac can go on with theirs.
is_open() { pgrep -xq -U "$(id -u)" Downpour; }
if is_open; then
  echo "Closing the running copy. Downloads continue when it opens again."
  osascript -e 'tell application id "io.github.useronezero.downpour" to quit' >/dev/null 2>&1 || true
  for _ in $(seq 1 40); do is_open || break; sleep 0.25; done
  # It asks before a download is lost, and somebody may have said no.
  if is_open; then echo "Downpour is still open, so nothing has changed. Quit it, and then run this again."; exit 1; fi
fi
# First next to the old one. If there isn't enough room, nothing has been lost.
rm -rf "$TARGET/.Downpour.new.app"
ditto "$APP" "$TARGET/.Downpour.new.app" || { rm -rf "$TARGET/.Downpour.new.app"; echo "There isn't enough room in $TARGET."; exit 1; }
rm -rf "$TARGET/Downpour.app"
mv "$TARGET/.Downpour.new.app" "$TARGET/Downpour.app"
echo "Installed in $TARGET"
open "$TARGET/Downpour.app"
