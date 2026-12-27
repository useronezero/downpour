#!/bin/bash
# Packs the browser extension into one file. Usage: make-extension.sh <chrome|firefox|store> <output file>
# "store" is for uploading to the Chrome Web Store, which gives the extension an ID of its own.
set -euo pipefail
cd "$(dirname "$0")/.."
KIND="$1"; mkdir -p "$(dirname "$2")"; FILE="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cp -R Extension/. "$T/"
if [ "$KIND" = firefox ]; then cp Extension-Firefox/manifest.json Extension-Firefox/background.html "$T/"; fi
if [ "$KIND" = store ]; then sed -i '' '/^  "key": /d' "$T/manifest.json"; fi
rm -f "$FILE"
# Fixed dates and order, so that the same source always gives the same file.
find "$T" -exec touch -t 202601010000 {} +
(cd "$T" && find . -type f ! -name '.*' | LC_ALL=C sort | zip -q -X "$FILE" -@)
