#!/bin/sh
# Copy a runtime root to OUT with the startup fingerprint replaced by a constant digest.
# usage: scripts/bench/startup/stub-runtime.sh ROOT OUT
# ROOT holds package.json, runtime/dist and node_modules: the checkout, or the package's libexec/deck.
# OUT links ROOT's node_modules. Start it with `serve --runtime OUT/runtime/dist/main.js` to measure
# startup without the fingerprint. Rebuild ROOT, then rerun this, when the runtime changes.
set -e
[ $# -eq 2 ] || { echo "usage: $0 ROOT OUT" >&2; exit 2; }
ROOT=$(cd "$1" && pwd -P); OUT=$2
rm -rf "$OUT"; mkdir -p "$OUT/runtime"
cp "$ROOT/package.json" "$OUT/"
ln -s "$ROOT/node_modules" "$OUT/node_modules"
cp -R "$ROOT/runtime/dist" "$OUT/runtime/dist"
chmod -R u+w "$OUT/runtime"
DIGEST=abababababababababababababababababababababababababababababababab
sed -E "s/await startupImplementation\(\{[^}]*\}\)/{ code: \"$DIGEST\", recorded: false }/" "$ROOT/runtime/dist/main.js" > "$OUT/runtime/dist/main.js"
[ "$(grep -c "code: \"$DIGEST\"" "$OUT/runtime/dist/main.js")" = 1 ] || { echo "$0: no startupImplementation call to stub in main.js" >&2; exit 1; }
