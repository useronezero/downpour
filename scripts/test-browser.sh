#!/bin/bash
# Runs the browser tests in three parallel parts. Usage: test-browser.sh <Downpour.app> <fixtures> [browser binary]
cd "$(dirname "$0")/.."; T="${TEST_TMP:-$(mktemp -d)}"; B="${3:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"; pids=()
for n in 1 2 3; do node Tests/e2e/run.mjs "$1" "$2" "$B" $n/3 > "$T/e2e-$n.txt" 2>&1 & pids+=($!); done
status=0; for p in "${pids[@]}"; do wait "$p" || status=1; done
cat "$T"/e2e-{1,2,3}.txt; exit $status
