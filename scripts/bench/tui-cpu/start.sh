#!/bin/sh
# Start the scratch hub and both counting proxies, then fill the hub once. Ctrl-C stops all three.
# TUI_CPU_DIR (default $TMPDIR/deck-tui-cpu), TUI_CPU_PORT (default 52981, proxies on +1 and +2),
# TUI_CPU_HUB_BIN (default zig-out/bin/deck), TUI_CPU_RUNTIME (default runtime/dist/main.js).
set -e
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$HERE/../../.." && pwd)
D=${TUI_CPU_DIR:-${TMPDIR:-/tmp}/deck-tui-cpu}; P=${TUI_CPU_PORT:-52981}
mkdir -p "$D/data"
# The hub-hol scripts own the scratch hub and its data, under $D/hub.
export HOL_DIR="$D/hub" HOL_PORT="$P"
export HOL_BIN="${TUI_CPU_HUB_BIN:-$REPO/zig-out/bin/deck}" HOL_RUNTIME="${TUI_CPU_RUNTIME:-$REPO/runtime/dist/main.js}"
"$REPO/scripts/bench/hub-hol/start-hub.sh" > "$D/hub.log" 2>&1 &
hub=$!
node "$HERE/proxy.mjs" $((P + 1)) "$P" raw "$D/proxy-raw.json" &
echo $! > "$D/proxy-raw.pid"
node "$HERE/proxy.mjs" $((P + 2)) "$P" busy "$D/proxy-busy.json" &
echo $! > "$D/proxy-busy.pid"
trap 'kill "$hub" "$(cat "$D/proxy-raw.pid")" "$(cat "$D/proxy-busy.pid")" 2>/dev/null; rm -f "$D"/proxy-*.pid' EXIT INT TERM
# setup.mjs waits for the hub, then creates the tasks and history. It runs once per TUI_CPU_DIR.
[ -e "$D/hub/data/ids.json" ] || node "$REPO/scripts/bench/hub-hol/setup.mjs"
echo "ready: hub $P, raw proxy $((P + 1)), busy proxy $((P + 2))"
wait "$hub"
