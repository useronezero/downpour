#!/bin/bash
# Installs the newest Downpour from GitHub, or updates the one you have.
#   curl -fsSL https://raw.githubusercontent.com/useronezero/downpour/main/scripts/get.sh | bash
set -euo pipefail

# Somebody else who is logged in on this Mac can go on with theirs.
is_open() { pgrep -xq -U "$(id -u)" Downpour; }

# Everything is in a function, so that nothing runs if this file only arrives halfway.
main() {
  local files="https://github.com/useronezero/downpour/releases/latest/download" target=/Applications work
  [ "$(uname)" = Darwin ] || { echo "Downpour only runs on a Mac."; exit 1; }
  [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || { echo "Downpour needs macOS 14 or newer."; exit 1; }
  work="$(mktemp -d)"
  # shellcheck disable=SC2064  # filled in now, because the name is gone by the time it runs
  trap "rm -rf '$work'" EXIT

  echo "Downloading Downpour"
  curl -fL --progress-bar "$files/Downpour.zip" -o "$work/Downpour.zip"
  curl -fsSL "$files/SHA256SUMS" -o "$work/SHA256SUMS"
  (cd "$work" && grep ' Downpour.zip$' SHA256SUMS | shasum -a 256 -c - >/dev/null) || { echo "The download is damaged. Please try again."; exit 1; }
  ditto -x -k "$work/Downpour.zip" "$work/new"
  codesign --verify --strict --deep "$work/new/Downpour.app"

  [ -w "$target" ] || { target="$HOME/Applications"; mkdir -p "$target"; }
  if is_open; then
    echo "Closing the running copy. Downloads continue when it opens again."
    osascript -e 'tell application id "io.github.useronezero.downpour" to quit' >/dev/null 2>&1 || true
    for _ in $(seq 1 40); do is_open || break; sleep 0.25; done
    # It asks before a download is lost, and somebody may have said no.
    if is_open; then echo "Downpour is still open, so nothing has changed. Quit it, and then run this again."; exit 1; fi
  fi
  # First next to the old one. If there isn't enough room, nothing has been lost.
  rm -rf "$target/.Downpour.new.app"
  ditto "$work/new/Downpour.app" "$target/.Downpour.new.app" || { rm -rf "$target/.Downpour.new.app"; echo "There isn't enough room in $target."; exit 1; }
  rm -rf "$target/Downpour.app"
  mv "$target/.Downpour.new.app" "$target/Downpour.app"
  open "$target/Downpour.app"
  echo "Installed in $target. Downpour shows you how to connect your browser."
}
main "$@"
