#!/bin/sh
# Isolated scratch Rex server (temp HOME, temp state, no restore, own socket); time the exact CLI
# calls the hub makes (rex_cli.zig preamble). Never contacts the operator's Rex.
# HOL_REX is the rex executable (default: rex on PATH). Output goes under HOL_DIR.
HERE=$(cd "$(dirname "$0")" && pwd)
REX=${HOL_REX:-$(command -v rex)}; export HOL_REX="$REX"
R=${HOL_DIR:-${TMPDIR:-/tmp}/deck-hub-hol}/rex; rm -rf "$R"; mkdir -p "$R/home" "$R/state"; chmod 700 "$R"
SOCK="unix://$R/rex.sock"
HOME=$R/home XDG_CONFIG_HOME=$R/home/.config "$REX" server run --listen "$SOCK" --state-dir "$R/state" --restore=false --config /dev/null > "$R/server.log" 2>&1 &
SP=$!
for i in $(seq 1 50); do [ -S "$R/rex.sock" ] && break; sleep 0.1; done
export RH=$R/home SOCK
node "$HERE/rextime.mjs" "server status --json" server status --json
node "$HERE/rextime.mjs" "session.view (absent)" api call session.view '{"session_id":"session:00000000-0000-0000-0000-000000000000"}'
node "$HERE/rextime.mjs" "session.list_blocks (absent)" api call session.list_blocks '{"session_id":"session:00000000-0000-0000-0000-000000000000"}'
kill -TERM $SP; wait $SP 2>/dev/null
echo "server log:"; tail -3 "$R/server.log"
