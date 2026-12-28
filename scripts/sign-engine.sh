#!/bin/bash
# Signs the programs inside yt-dlp.zip. Apple's check of a properly signed app also looks into the archives in it.
# Usage: sign-engine.sh <yt-dlp.zip> <identity>
set -euo pipefail
cd "$(dirname "$0")/.."
ZIP="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"; T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
SIGN=(codesign --force --sign "$2" --options runtime --entitlements Assets/Engine/Engine.entitlements); [ "$2" = - ] || SIGN+=(--timestamp)
sign() { local said; said="$("${SIGN[@]}" "$@" 2>&1)" || { echo "$said"; exit 1; }; }
ditto -x -k "$ZIP" "$T/in"
# From the inside out: libraries first, then the program itself.
while IFS= read -r -d '' f; do sign "$f"; done < <(find "$T/in" -type f \( -name '*.so' -o -name '*.dylib' \) -print0)
# This framework isn't complete enough for codesign to see it as one, so its library is signed by itself.
FRAME="$T/in/_internal/Python.framework"
cp "$(find "$FRAME/Versions" -type f -name Python | head -1)" "$T/library"
sign --identifier org.python.python "$T/library"
find "$FRAME" -type f -name Python -exec cp "$T/library" {} \;
sign "$T/in/yt-dlp_macos"
"$T/in/yt-dlp_macos" --version >/dev/null
rm "$ZIP"; ditto -c -k "$T/in" "$ZIP"
