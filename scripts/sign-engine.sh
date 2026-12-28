#!/bin/bash
# Signs the programs inside the video engine. Apple's check of a properly signed app also looks into the archives
# in it. Usage: sign-engine.sh <folder with yt-dlp.zip and qjs-*> <identity>
set -euo pipefail
cd "$(dirname "$0")/.."
DIR="$1"; T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
SIGN=(codesign --force --sign "$2" --options runtime --entitlements Assets/Engine/Engine.entitlements); [ "$2" = - ] || SIGN+=(--timestamp)
"${SIGN[@]}" "$DIR"/qjs-*
ditto -x -k "$DIR/yt-dlp.zip" "$T"
# From the inside out: libraries first, then the framework they are in, then the program itself.
find "$T" -type f \( -name '*.so' -o -name '*.dylib' \) -print0 | xargs -0 "${SIGN[@]}" 2>&1 | grep -v "replacing existing signature" || true
# This framework isn't complete enough for codesign to see it as one, so its library is signed by itself.
LIB="$(find "$T/_internal/Python.framework/Versions" -type f -name Python | head -1)"
cp "$LIB" "$T/library"; "${SIGN[@]}" --identifier org.python.python "$T/library"
find "$T/_internal/Python.framework" -type f -name Python -exec cp "$T/library" {} \;; rm "$T/library"
"${SIGN[@]}" "$T/yt-dlp_macos"
rm "$DIR/yt-dlp.zip"
ditto -c -k "$T" "$DIR/yt-dlp.zip"
