#!/bin/bash
# Puts the app in a disk image with a shortcut to Applications. Usage: make-dmg.sh <Downpour.app> <output.dmg>
set -euo pipefail
cd "$(dirname "$0")/.."
# macOS 27 calls these options deprecated on every run. Everything else it has to say is still shown.
hdi() { command hdiutil "$@" 2> >(grep -v deprecated >&2); }
APP="$1"; OUT="$2"; T="$(mktemp -d)"; MOUNT=""
cleanup() { [ -z "$MOUNT" ] || hdiutil detach "$MOUNT" -force >/dev/null 2>&1 || true; rm -rf "$T"; }
trap cleanup EXIT
SIZE=$(( $(du -sm "$APP" | cut -f1) + 20 ))
hdi create -size "${SIZE}m" -fs HFS+ -volname Downpour -layout SPUD "$T/draft.dmg" >/dev/null
# If another Downpour image is open, this one gets a number after its name. The picture is found either way.
MOUNT="$(hdi attach "$T/draft.dmg" -readwrite -noverify -noautoopen -nobrowse | sed -n 's/^.*\(\/Volumes\/.*\)$/\1/p' | tail -1)"
ditto "$APP" "$MOUNT/Downpour.app"
ln -s /Applications "$MOUNT/Applications"
swift scripts/dmg.swift "$MOUNT"
rm -rf "$MOUNT/.fseventsd" "$MOUNT/.Trashes"
sync
# macOS looks through every new disk, and doesn't let go of it before it is done with that. After a while, it has to: everything is written.
for n in $(seq 40); do hdiutil detach "$MOUNT" $([ "$n" -gt 20 ] && echo -force) >/dev/null 2>&1 && { MOUNT=""; break; }; sleep 1; done
[ -z "$MOUNT" ] || { echo "Couldn't close the draft image"; exit 1; }
rm -f "$OUT"
hdi convert "$T/draft.dmg" -format UDZO -imagekey zlib-level=9 -o "$OUT" >/dev/null
echo "Built $OUT ($(du -h "$OUT" | cut -f1 | tr -d ' '))"
