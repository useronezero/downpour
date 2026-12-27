#!/bin/bash
# Runs every test, several suites side by side. Needs node, and ffmpeg for the video tests.
cd "$(dirname "$0")/.."; T="$(mktemp -d)"; export TEST_TMP="$T"; trap 'rm -rf "$T"' EXIT
swift build --build-tests 2>&1 | grep -E "error:|Build complete" || exit 1
Tests/media/make-fixtures.sh "$T/video" || exit 1
scripts/build-app.sh debug "$T" | grep Built
names=(); pids=()
run() { names+=("$1"); shift; "$@" > "$T/${#names[@]}.txt" 2>&1 & pids+=($!); }
run "unit tests" swift test --skip-build --parallel
run "engine, part 1" node Tests/engine/run.mjs 1/2
run "engine, part 2" node Tests/engine/run.mjs 2/2
run "video" node Tests/media/run.mjs "$T/video"
run "extension rules" node --test Tests/extension-rules.test.mjs
status=0
for i in "${!pids[@]}"; do if wait "${pids[$i]}"; then echo "ok    ${names[$i]}"; else status=1; echo "FAIL  ${names[$i]}"; grep -E "FAIL|error:|not ok" "$T/$((i + 1)).txt" | head -5; fi; done
if scripts/test-browser.sh "$T/Downpour.app" "$T/video" > "$T/browser.txt" 2>&1; then echo "ok    browser"; else status=1; echo "FAIL  browser"; grep FAIL "$T/browser.txt"; fi
exit $status
