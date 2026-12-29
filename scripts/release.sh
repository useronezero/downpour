#!/bin/bash
# Makes everything a release needs, in one folder. Usage: release.sh [output folder]
# SOURCES=yes adds the source of yt-dlp, which has to be on the same page as the app. GitHub does that by itself.
# With SIGN_IDENTITY and NOTARY_PROFILE set (see docs/publishing.md), Apple checks it too, and macOS opens it
# without asking.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${1:-dist}"; mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
VERSION="$(plutil -extract CFBundleShortVersionString raw Assets/Info.plist)"
for m in Extension/manifest.json Extension-Firefox/manifest.json; do
  grep -q "\"version\": \"$VERSION\"" "$m" || { echo "$m has another version than the app ($VERSION). Run scripts/set-version.sh."; exit 1; }
done

scripts/build-app.sh release "$OUT"
if [ -n "${NOTARY_PROFILE:-}" ]; then
  ditto -c -k --keepParent "$OUT/Downpour.app" "$OUT/check.zip"
  xcrun notarytool submit "$OUT/check.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$OUT/Downpour.app"; rm "$OUT/check.zip"
fi
rm -f "$OUT/Downpour.zip"
ditto -c -k --sequesterRsrc --keepParent "$OUT/Downpour.app" "$OUT/Downpour.zip"
scripts/make-dmg.sh "$OUT/Downpour.app" "$OUT/Downpour.dmg"
if [ -n "${NOTARY_PROFILE:-}" ]; then
  codesign --sign "$SIGN_IDENTITY" --timestamp "$OUT/Downpour.dmg"
  xcrun notarytool submit "$OUT/Downpour.dmg" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$OUT/Downpour.dmg"
fi
cp "$OUT/Downpour.app/Contents/Resources/Downpour.xpi" "$OUT/Downpour-extension-Firefox.xpi"
# Not the one for Chrome: whoever loads it from a file of their own never gets a newer one. The app has it, and keeps it up to date.
FILES=(Downpour.dmg Downpour.zip Downpour-extension-Firefox.xpi)
rm -f "$OUT"/*-source.tar.gz
if [ "${SOURCES:-no}" = yes ]; then scripts/get-engine.sh --sources .build/engine; cp .build/engine/*-source.tar.gz "$OUT/"; FILES+=(yt-dlp-source.tar.gz mutagen-source.tar.gz); fi
(cd "$OUT" && shasum -a 256 "${FILES[@]}" > SHA256SUMS)
echo "Downpour $VERSION is in $OUT:"; cat "$OUT/SHA256SUMS"
