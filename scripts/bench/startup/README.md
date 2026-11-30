# Startup benchmark

These scripts time how long `deck serve` takes to answer its first command, and how much of that is the implementation fingerprint. The runtime establishes its implementation once per start, before it opens the store. An installed package reads the digests its Nix build recorded. A checkout hashes every byte. See the [implementation gate](../../../docs/reference/storage.md#implementation-gate). [History](../../../docs/HISTORY.md#startup-implementation-record-2026-11-30) records the 2026-11-30 results.

The scripts start scratch hubs with their own state directories and port. They never contact the operator's hub.

## Scripts

| Script | What it measures |
| --- | --- |
| `startup.py ROUNDS NAME=BIN[,RUNTIME] ...` | Wall time from exec of `BIN serve --mock` until `status` answers. It alternates the variant order each round and records `uptime` and the reported `implementation` for every run. |
| `fp-alone.mjs ROOT NATIVE [MODE]` | In a fresh process, with the runtime's arguments, `startupImplementation` and then the full `fingerprintImplementation`. It prints wall time, user and system CPU, and the unbound digest of each, and whether startup read the build record. |
| `stub-runtime.sh ROOT OUT` | Copies a runtime root with the `startupImplementation` call replaced by a constant. Starting that copy gives the startup floor without any implementation check. |

`startup.py` reads these environment variables.

| Variable | Default | Meaning |
| --- | --- | --- |
| `STARTUP_DIR` | `$TMPDIR/deck-startup` | Scratch state directories, workspace, `runs.jsonl` and `serve.log` |
| `STARTUP_PORT` | `52990` | Port of the scratch hub |
| `STARTUP_MAX_LOAD` | `4` | Wait before each run until the 1-minute load average is below this |

Each variant gets its own state directory, so each start after the first is a warm restart of the build that stamped it. The first run of each variant also pays for a cold file cache when the build is new, and the summary prints it separately.

## Run it

Run these commands from the repository root, inside `nix develop`.

1. Build the installed package, a release native binary and the checkout's runtime:

	```sh
	export STARTUP_DIR=$(mktemp -d)
	PKG=$(nix build .#default --no-link --print-out-paths)
	npm run build
	zig build -Doptimize=ReleaseSafe --prefix "$STARTUP_DIR/release"
	```

2. Make the stub that gives the floor:

	```sh
	scripts/bench/startup/stub-runtime.sh "$PKG/libexec/deck" "$STARTUP_DIR/stub"
	```

3. Run at least 5 rounds. A package variant is its wrapper, `$PKG/bin/deck`, which sets `DECK_RUNTIME_ROOT` and `DECK_NODE`. A checkout variant runs from the repository root, so `runtime/dist` and Node on `PATH` are the checkout's.

	```sh
	python3 scripts/bench/startup/startup.py 7 \
	  package="$PKG/bin/deck" \
	  checkout="$STARTUP_DIR/release/bin/deck" \
	  floor="$PKG/bin/deck,$STARTUP_DIR/stub/runtime/dist/main.js"
	```

	To compare two builds of the checkout at once, copy one build's `package.json` and `runtime/dist` to a directory, link the checkout's `node_modules` beside them, and pass `NAME=BIN,COPY/runtime/dist/main.js`.

4. Time the fingerprint alone with the package's Node:

	```sh
	NODE=$(sed -n "s/^export DECK_NODE='\(.*\)'$/\1/p" "$PKG/bin/deck")
	"$NODE" scripts/bench/startup/fp-alone.mjs "$PKG/libexec/deck" "$PKG/bin/.deck-wrapped"
	```

## Check the numbers

- Every run must report `ok`, and every run of one variant must report the same `implementation`.
- `fp-alone.mjs` prints unbound digests, and its two digests must be equal. The hub reports `sha256(JSON.stringify({version: 1, code, nativeTools: true}))`, so bind a digest before you compare it with the hub.
- `serve.log` gets one `deck: implementation from the build record` or `deck: implementation hashed` line per start. An installed package that hashes is not installed in a multi-user store, or was started as root.
- A start minus the floor should be about the matching `fp-alone.mjs` time. If it is not, something else in startup changed between the variants.
- On a shared machine, compare the `uptime` columns of the variants. Interleaving gives both sides the same noise, but a run under heavy load is not a startup number.
