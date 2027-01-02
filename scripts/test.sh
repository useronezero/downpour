#!/bin/bash
# Runs every test, a few suites side by side. Needs node, and ffmpeg for the video tests. The browser tests
# run in every browser that is installed, with throwaway profiles. BROWSERS=no leaves them out.
cd "$(dirname "$0")/.."; T="$(mktemp -d)"; export TEST_TMP="$T"
# A second, small disk, for moving files between disks and filling one up.
DISK="$T/disk"; mkdir "$DISK" "$T/apfs" "$T/exfat"
hdiutil create -quiet -size 60m -fs HFS+ -volname "Downpour tests" "$T/disk.dmg" 2>/dev/null && hdiutil attach -quiet "$T/disk.dmg" -nobrowse -mountpoint "$DISK" 2>/dev/null && export DOWNPOUR_TEST_VOLUME="$DISK"
# And one of the kind that Macs have inside, which can leave gaps in files.
hdiutil create -quiet -size 60m -fs APFS -volname "Downpour tests" "$T/apfs.dmg" 2>/dev/null && hdiutil attach -quiet "$T/apfs.dmg" -nobrowse -mountpoint "$T/apfs" 2>/dev/null
# And a USB stick.
hdiutil create -quiet -size 60m -fs ExFAT -volname "DOWNPOUR" "$T/exfat.dmg" 2>/dev/null && hdiutil attach -quiet "$T/exfat.dmg" -nobrowse -mountpoint "$T/exfat" 2>/dev/null
trap 'set +e; for d in "$DISK" "$T/apfs" "$T/exfat"; do hdiutil detach -quiet -force "$d" 2>/dev/null; done; chmod -R -N "$T" 2>/dev/null; chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT
swift build --build-tests 2>&1 | grep -E "error:|Build complete" || exit 1
Tests/media/make-fixtures.sh "$T/video" || exit 1
ENGINE=no scripts/build-app.sh debug "$T" 2>&1 | grep Built || exit 1
status=0
# Starts the given suites together, waits for all of them, and shows what went wrong. With so much going on, some things take
# longer than any test wants to wait. So what fails gets a second try on its own, which doesn't help what is really broken. In long suites,
# that is for those tests only that have failed (before.txt).
together() {
  local names=() commands=() pids=() failed=() i
  while [ $# -gt 0 ]; do names+=("$1"); commands+=("$2"); bash -c "$2" > "$T/${#names[@]}.txt" 2>&1 & pids+=($!); shift 2; done
  for i in "${!pids[@]}"; do if wait "${pids[$i]}"; then echo "ok    ${names[$i]}"; else failed+=("$i"); fi; done
  for i in ${failed[@]+"${failed[@]}"}; do
    problems "$i" > "$T/first.txt"; cp "$T/$((i + 1)).txt" "$T/before.txt"
    if AT_ONCE=1 bash -c "${commands[$i]}" > "$T/$((i + 1)).txt" 2>&1; then echo "ok    ${names[$i]}, on its own. Before that:"; cat "$T/first.txt"; else status=1; echo "FAIL  ${names[$i]}"; problems "$i"; fi
  done
}
problems() { grep -E "FAIL|error:|not ok|✖|Error:" "$T/$(($1 + 1)).txt" | head -8; }
export T
units() {
  local again=; [ -n "$AT_ONCE" ] && ! grep -qE "unexpected signal|Fatal error" "$T/before.txt" && again=$(grep -oE 'error: -\[DownpourCoreTests\.[A-Za-z0-9]+ [A-Za-z0-9]+\]' "$T/before.txt" | sed 's/.*\[//; s/\]//' | tr ' ' / | sort -u | paste -sd, -)
  if [ -n "$again" ]; then xcrun xctest -XCTest "$again" .build/debug/DownpourCoreTests.xctest; else swift test --skip-build --parallel; fi
}
export -f units
together "unit tests" units
together "full disks of the other kind" 'DOWNPOUR_TEST_VOLUME="$T/apfs" xcrun xctest -XCTest DownpourCoreTests.PartFileTests,DownpourCoreTests.CenterTests/testAnotherDiskAndAFullOne,DownpourCoreTests.CenterTests/testWhatHasArrivedIsReallyOnTheDisk,DownpourCoreTests.StreamTests/testNoRoomForASecondCopy .build/debug/DownpourCoreTests.xctest' \
  "a USB stick" 'DOWNPOUR_TEST_VOLUME="$T/exfat" xcrun xctest -XCTest DownpourCoreTests.PartFileTests/testItKnowsWhereItIs,DownpourCoreTests.CenterTests/testWhatHasArrivedIsReallyOnTheDisk .build/debug/DownpourCoreTests.xctest'
together "engine, part 1" 'node Tests/engine/run.mjs 1/2' "engine, part 2" 'node Tests/engine/run.mjs 2/2' "extension rules" 'node --test Tests/extension-*.test.mjs'
together "engine with URLSession only, part 1" 'OWN=no node Tests/engine/run.mjs 1/2' "engine with URLSession only, part 2" 'OWN=no node Tests/engine/run.mjs 2/2'
together "connections in a storm" 'Tests/engine/storm.sh'
together "installing in the Terminal" 'node Tests/app/install.mjs'
together "video" 'node Tests/media/run.mjs "$T/video"' "video behind pages" 'node Tests/media/page.mjs "$T/video"'
together "results window" 'node Tests/app/find.mjs "$T/Downpour.app"' "results window with the real search" 'FINDER=real node Tests/app/find.mjs "$T/Downpour.app"' \
  "updates, part 1" 'node Tests/app/run.mjs "$T/Downpour.app" 1/2' "updates, part 2" 'node Tests/app/run.mjs "$T/Downpour.app" 2/2'
[ "${BROWSERS:-yes}" = no ] && exit $status
for b in "Google Chrome" "Firefox Developer Edition"; do
  binary="/Applications/$b.app/Contents/MacOS/$([[ $b = Firefox* ]] && echo firefox || echo "$b")"
  if [ -x "$binary" ]; then export binary; together "$b" 'scripts/test-browser.sh "$T/Downpour.app" "$T/video" "$binary"'; together "$b, looking through pages" 'node Tests/e2e/dig.mjs "$binary"' "$b, connecting" 'node Tests/e2e/connect.mjs "$T/Downpour.app" "$binary"'; else echo "--    $b isn't installed"; fi
done
exit $status
