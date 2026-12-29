#!/bin/bash
# Builds Downpour.app. Usage: build-app.sh [debug|release] [output folder]
# A release runs on Apple silicon and Intel. Set SIGN_IDENTITY to a "Developer ID Application" certificate
# to sign it properly; otherwise it is signed "ad hoc", which macOS asks people to confirm once.
# ENGINE=no leaves out yt-dlp, which most tests don't need.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"; OUT="${2:-dist}"; APP="$OUT/Downpour.app"; IDENTITY="${SIGN_IDENTITY:--}"

FLAGS=(-c "$CONFIG"); [ "$CONFIG" = release ] && FLAGS+=(--arch arm64 --arch x86_64)
swift build "${FLAGS[@]}" --product Downpour
swift build "${FLAGS[@]}" --product DownpourHost
swift build "${FLAGS[@]}" --product qjs
BIN="$(swift build "${FLAGS[@]}" --show-bin-path)"

rm -rf "$APP"
RES="$APP/Contents/Resources"
mkdir -p "$APP/Contents/MacOS" "$RES"
cp "$BIN/Downpour" "$APP/Contents/MacOS/Downpour"
cp "$BIN/DownpourHost" "$APP/Contents/MacOS/downpour-host"
cp "$BIN/qjs" "$APP/Contents/MacOS/qjs"
cp Assets/Info.plist "$APP/Contents/Info.plist"
cp Assets/AppIcon.icns Assets/MenuBar.png Assets/MenuBar@2x.png "$RES/"
cp -R Extension "$RES/Extension"
cp Assets/Engine/Acknowledgements.txt "$RES/"
if [ "${ENGINE:-yes}" != no ]; then
  scripts/get-engine.sh .build/engine
  mkdir "$RES/Engine"
  cp .build/engine/{yt-dlp.zip,versions.json} "$RES/Engine/"
  [ "$IDENTITY" = - ] || scripts/sign-engine.sh "$RES/Engine/yt-dlp.zip" "$IDENTITY"
fi

# Firefox takes its extension as one file. Mozilla has to sign it for regular Firefox (see docs/publishing.md);
# a signed one is used if it is there.
SIGNED="Extension-Firefox/signed/downpour.xpi"
if [ -f "$SIGNED" ]; then
  cp "$SIGNED" "$RES/Downpour.xpi"
  plutil -replace DownpourSignedAddOn -bool true "$APP/Contents/Info.plist"
else scripts/make-extension.sh firefox "$RES/Downpour.xpi"; fi

if [ "$CONFIG" = release ]; then strip -x "$APP/Contents/MacOS/"*; fi
SIGN=(codesign --force --sign "$IDENTITY")
if [ "$IDENTITY" != - ]; then SIGN+=(--options runtime --timestamp --entitlements Assets/Downpour.entitlements); fi
"${SIGN[@]}" --identifier io.github.useronezero.downpour.helper "$APP/Contents/MacOS/downpour-host"
"${SIGN[@]}" --identifier io.github.useronezero.downpour.qjs "$APP/Contents/MacOS/qjs"
"${SIGN[@]}" "$APP"
codesign --verify --strict --deep "$APP"
echo "Built $APP ($(du -sh "$APP" | cut -f1 | tr -d ' '), $(lipo -archs "$APP/Contents/MacOS/Downpour"))"
