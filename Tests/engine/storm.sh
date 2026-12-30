#!/bin/bash
# Many connections of our own at once, with a server that does anything at any time. ROUNDS=700 for a longer storm.
cd "$(dirname "$0")/../.."; PORTS="$(mktemp)"; SERVER=
trap 'set +e; kill $SERVER 2>/dev/null; rm -f "$PORTS"' EXIT
NORESET=1 node Tests/engine/storm-server.mjs "$PORTS" & SERVER=$!
for _ in $(seq 100); do [ -s "$PORTS" ] && break; sleep 0.1; done
DOWNPOUR_TRUST_LOCALHOST=1 STORM_PORTS="$PORTS" ROUNDS="${ROUNDS:-100}" GUESTS="${GUESTS:-12}" xcrun xctest -XCTest DownpourCoreTests.StormTests .build/debug/DownpourCoreTests.xctest
