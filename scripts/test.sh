#!/bin/bash
# Runs every test, several suites side by side. Needs node, and ffmpeg for the video tests. The browser tests
# run in every browser that is installed, with throwaway profiles.
cd "$(dirname "$0")/.."; T="$(mktemp -d)"; export TEST_TMP="$T"
trap 'chmod -R -N "$T" 2>/dev/null; chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT
swift build --build-tests 2>&1 | grep -E "error:|Build complete" || exit 1
Tests/media/make-fixtures.sh "$T/video" || exit 1
scripts/build-app.sh debug "$T" 2>&1 | grep Built || exit 1
status=0
# Starts the given suites together, waits for all of them, and shows what went wrong.
together() {
  local names=() pids=() i
  while [ $# -gt 0 ]; do names+=("$1"); bash -c "$2" > "$T/${#names[@]}.txt" 2>&1 & pids+=($!); shift 2; done
  for i in "${!pids[@]}"; do
    if wait "${pids[$i]}"; then echo "ok    ${names[$i]}"; else status=1; echo "FAIL  ${names[$i]}"; grep -E "FAIL|error:|not ok|Error:" "$T/$((i + 1)).txt" | head -8; fi
  done
}
export T
together "unit tests" 'swift test --skip-build --parallel' \
  "engine, part 1" 'node Tests/engine/run.mjs 1/2' "engine, part 2" 'node Tests/engine/run.mjs 2/2' \
  "video" 'node Tests/media/run.mjs "$T/video"' "extension rules" 'node --test Tests/extension-rules.test.mjs' "updates" 'node Tests/app/run.mjs "$T/Downpour.app"'
for b in "Google Chrome" "Firefox Developer Edition"; do
  binary="/Applications/$b.app/Contents/MacOS/$([[ $b = Firefox* ]] && echo firefox || echo "$b")"
  if [ -x "$binary" ]; then export binary; together "$b" 'scripts/test-browser.sh "$T/Downpour.app" "$T/video" "$binary"'; else echo "--    $b isn't installed"; fi
done
exit $status
