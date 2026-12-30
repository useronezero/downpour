#!/bin/bash
# Runs the browser tests in parts, three at a time if this Mac can take it. Usage: test-browser.sh <Downpour.app> <fixtures> [browser binary]
# The app has to be a debug build. AT_ONCE=1 runs one part after another. Without a window, Edge closes itself after 31 seconds, so it gets smaller parts.
cd "$(dirname "$0")/.."; T="${TEST_TMP:-$(mktemp -d)}"; B="${3:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
# The second try in test.sh is only for the tests that have failed, unless it was something else that did.
if [ -n "$AT_ONCE" ] && [ -s "$T/before.txt" ] && ! grep -q "^Error: " "$T/before.txt"; then
  status=0; names=(); known=yes
  while IFS= read -r name; do names+=("$name"); grep -qF "async '$name" Tests/e2e/run.mjs || known=no; done < <(sed -n 's/^  FAIL //p' "$T/before.txt" | sed 's/: .*//' | sort -u)
  if [ ${#names[@]} -gt 0 ] && [ $known = yes ]; then
    for name in "${names[@]}"; do node Tests/e2e/run.mjs "$1" "$2" "$B" "$name" || status=1; done
    exit $status
  fi
fi
PARTS=3; [[ "$B" = *Edge* ]] && PARTS=9
[ -n "$AT_ONCE" ] || { AT_ONCE=1; [ "$(sysctl -n hw.ncpu)" -ge 8 ] && AT_ONCE=3; }
status=0
for ((first = 1; first <= PARTS; first += AT_ONCE)); do
  pids=(); files=()
  for ((n = first; n < first + AT_ONCE; n++)); do files+=("$T/e2e-$n.txt"); node Tests/e2e/run.mjs "$1" "$2" "$B" $n/$PARTS > "$T/e2e-$n.txt" 2>&1 & pids+=($!); done
  for p in "${pids[@]}"; do wait "$p" || status=1; done
  cat "${files[@]}"
done
exit $status
