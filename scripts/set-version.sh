#!/bin/bash
# Gives the app and its extension the same new version. Usage: set-version.sh 1.2.0
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "${1:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "usage: set-version.sh 1.2.0"; exit 2; }
plutil -replace CFBundleShortVersionString -string "$1" Assets/Info.plist
IFS=. read -r a b c <<< "$1"; plutil -replace CFBundleVersion -string "$((a * 10000 + b * 100 + c))" Assets/Info.plist
sed -i '' -E "s/(\"version\": )\"[^\"]+\"/\1\"$1\"/" Extension/manifest.json Extension-Firefox/manifest.json
echo "Now $1. Commit, then: git tag v$1 && git push origin main v$1"
