#!/bin/bash
# Gives the app and its extension the same new version. Usage: set-version.sh 1.2.0
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "${1:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "usage: set-version.sh 1.2.0"; exit 2; }
IFS=. read -r a b c <<< "$1"
# Not with plutil, which would drop the comments.
sed -i '' -E -e "s#(<key>CFBundleShortVersionString</key><string>)[^<]+#\1$1#" -e "s#(<key>CFBundleVersion</key><string>)[^<]+#\1$((a * 10000 + b * 100 + c))#" Assets/Info.plist
[ "$(plutil -extract CFBundleShortVersionString raw Assets/Info.plist)" = "$1" ] || { echo "Info.plist didn't change as expected"; exit 1; }
sed -i '' -E "s/(\"version\": )\"[^\"]+\"/\1\"$1\"/" Extension/manifest.json Extension-Firefox/manifest.json
echo "Now $1. Commit, then: git tag v$1 && git push origin main v$1"
