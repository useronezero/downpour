#!/bin/bash
# Runs the browser tests in parts, three at a time. Usage: test-browser.sh <Downpour.app> <fixtures> [browser binary]
# The app has to be a debug build. Without a window, Edge closes itself after 31 seconds, so it gets smaller parts.
cd "$(dirname "$0")/.."; T="${TEST_TMP:-$(mktemp -d)}"; B="${3:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
N=3; [[ "$B" = *Edge* ]] && N=9
status=0
for ((first = 1; first <= N; first += 3)); do
  pids=()
  for n in $first $((first + 1)) $((first + 2)); do node Tests/e2e/run.mjs "$1" "$2" "$B" $n/$N > "$T/e2e-$n.txt" 2>&1 & pids+=($!); done
  for p in "${pids[@]}"; do wait "$p" || status=1; done
  cat "$T/e2e-$first.txt" "$T/e2e-$((first + 1)).txt" "$T/e2e-$((first + 2)).txt"
done
exit $status
