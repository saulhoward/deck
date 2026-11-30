#!/bin/sh
# Scratch hub: its own state dir, port and fake rex first on PATH. It never touches the operator's hub.
# HOL_DIR (default $TMPDIR/deck-hub-hol), HOL_PORT (default 52971), HOL_BIN (default zig-out/bin/deck),
# HOL_RUNTIME (default runtime/dist/main.js).
set -e
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$HERE/../../.." && pwd)
D=${HOL_DIR:-${TMPDIR:-/tmp}/deck-hub-hol}; P=${HOL_PORT:-52971}
BIN=${HOL_BIN:-$REPO/zig-out/bin/deck}; RUNTIME=${HOL_RUNTIME:-$REPO/runtime/dist/main.js}
mkdir -p "$D/data" "$D/ws" "$D/fakebin"
# The fake rex finds HOL_DIR from its own path, because the hub may not pass the environment on.
cp "$HERE/fakebin/rex" "$D/fakebin/rex"; chmod 755 "$D/fakebin/rex"
[ -e "$D/state/initialized" ] || { "$BIN" init --directory "$D/state"; touch "$D/state/initialized"; }
cd "$REPO"
exec env PATH="$D/fakebin:$PATH" "$BIN" serve --mock --port "$P" --directory "$D/state" --workspace "$D/ws" --runtime "$RUNTIME"
