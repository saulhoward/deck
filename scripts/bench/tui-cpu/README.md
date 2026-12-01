# TUI CPU benchmark

These scripts measure the CPU a real `deck agent --tui` client uses while it shows an idle chat and while it shows a busy one. A busy chat runs the TUI's animations, so the TUI redraws on every tick. The scripts also measure the helper, hub, runtime and proxy processes that the client keeps busy, the frames the client writes to its terminal and its poll period.

The scripts start a scratch hub with its own state directory, port and a fake `rex`, using the [hub head-of-line scripts](../hub-hol/README.md). They never contact the operator's hub or Rex. They run on macOS, because `cpu.py` reads Apple Silicon core counters and `samplesum.py` reads `sample` output.

## Settings

| Variable | Default | Meaning |
| --- | --- | --- |
| `TUI_CPU_DIR` | `$TMPDIR/deck-tui-cpu` | Scratch hub state in `hub/`, client state, proxy counters and all output |
| `TUI_CPU_PORT` | `52981` | Port of the scratch hub. The raw proxy listens on the next port and the busy proxy on the one after. |
| `TUI_CPU_HUB_BIN` | `zig-out/bin/deck` | The `deck` binary that serves the scratch hub |
| `TUI_CPU_RUNTIME` | `runtime/dist/main.js` | The runtime that the hub starts |
| `DECK_RUNTIME_ROOT` | the binary's prefix, else this repository | The runtime root that each TUI client starts its helper from. A prefix that holds `runtime/dist` next to `bin/` is its own root, so a base build runs its own helper. |
| `TUI_CPU_BINS` | `head=zig-out/bin/deck` | `name=path` pairs of TUI binaries that `matrix.sh` compares |
| `TUI_CPU_MODES` | `idle busy` | Modes that `matrix.sh` runs |
| `TUI_CPU_ROUNDS` | `5` | Rounds that `matrix.sh` runs |
| `TUI_CPU_CLIENTS` | `1` | TUI clients that each run starts. A count above 1 adds `.nCOUNT` to the run's name, so `analyze.py` keeps it apart. |
| `TUI_CPU_FIRST_ROUND` | `1` | Number of the first round. Set it past the last round to add runs to an earlier matrix, for example after `analyze.py` dropped runs for load. |
| `TUI_CPU_SECONDS` | `60` | Measured seconds per run, after `TUI_CPU_WARMUP` seconds (default 8) |
| `TUI_CPU_MAX_LOAD` | `4` | `matrix.sh` waits up to 2 minutes for a lower 1-minute load average before each run, and `analyze.py` drops runs above it |

`idle` connects the client through `proxy.mjs raw`, which relays bytes unchanged. `busy` connects it through `proxy.mjs busy`, which sets `busy` on every activity sample so the client animates as if an agent were working.

## Run the matrix

Run these commands from the repository root, inside `nix develop`.

1. Build the runtime and a release binary, as the package does. Build the base commit the same way into `$TUI_CPU_DIR/base`, for example from a second worktree. When the change touches the helper, give each prefix its own runtime root: copy `runtime/dist` and `package.json` into it and link `node_modules`.

	```sh
	export TUI_CPU_DIR=$(mktemp -d)
	npm run build
	zig build -Doptimize=ReleaseSafe --prefix "$TUI_CPU_DIR/new"
	mkdir -p "$TUI_CPU_DIR/new/runtime" && cp -R runtime/dist "$TUI_CPU_DIR/new/runtime/" && cp package.json "$TUI_CPU_DIR/new/"
	ln -s "$PWD/node_modules" "$TUI_CPU_DIR/new/node_modules"
	```

2. Start the scratch hub and both proxies in a second shell with the same `TUI_CPU_DIR`. The first start fills the hub with 7 tasks and about 90 history entries in the main chat, through `scripts/bench/hub-hol/setup.mjs`. Stop it with Ctrl-C when you finish.

	```sh
	TUI_CPU_HUB_BIN="$TUI_CPU_DIR/base/bin/deck" scripts/bench/tui-cpu/start.sh
	```

3. Run the matrix and print the summary. Five rounds of two binaries in two modes take about 25 minutes.

	```sh
	TUI_CPU_BINS="base=$TUI_CPU_DIR/base/bin/deck new=$TUI_CPU_DIR/new/bin/deck" scripts/bench/tui-cpu/matrix.sh
	python3 scripts/bench/tui-cpu/analyze.py
	```

Each run writes `$TUI_CPU_DIR/data/matrix/r<round>-<name>-<mode>.json`. `$TUI_CPU_DIR/data/matrix.log` has the load average after each run.

## Compare two hubs

The matrix runs every TUI against one hub. To compare hub builds, start one scratch hub and its proxies per build with `start.sh`, each with its own `TUI_CPU_DIR`, `TUI_CPU_PORT`, `TUI_CPU_HUB_BIN` and `TUI_CPU_RUNTIME`. `compare.sh` then runs each build's TUI against its own hub and alternates which build goes first:

```sh
TUI_CPU_SIDES="base=$BASE/bin/deck=$BASE_DIR=52981 new=$NEW/bin/deck=$NEW_DIR=52991" TUI_CPU_MODES=idle scripts/bench/tui-cpu/compare.sh
TUI_CPU_DIR=$BASE_DIR python3 scripts/bench/tui-cpu/analyze.py
TUI_CPU_DIR=$NEW_DIR python3 scripts/bench/tui-cpu/analyze.py
```

## Read the summary

`analyze.py` prints one block for each binary and mode. Each cell is the median across rounds, with the range in brackets. It keeps only runs below `TUI_CPU_MAX_LOAD`, with no proxy errors and no client that exited early.

| Line | Meaning |
| --- | --- |
| `runs` | Runs kept out of runs made, and the highest 1-minute load average among them |
| `cpu tui`, `helper`, `hub`, `runtime`, `proxy` | CPU time from `ps` as a percentage of one core |
| `Minstr/s` | Millions of instructions retired per second. It counts the work, whichever core ran it. |
| `P-core share` | Share of the CPU time spent on performance cores. Efficiency cores take two to three times as long for the same instructions, so a CPU percentage moves with this share. |
| `cpu total4` | The TUI, helper, hub and runtime together, without the proxy |
| `frames/s` | Frames the client wrote to its terminal per second. Vaxis starts each frame that changes a cell with a synchronized-update sequence. |
| `frame gap p50 ms` | The median time between those frames. While an animation runs it is the tick period. |
| `tty B/s` | Terminal bytes per second |
| `poll period ms` | Measured seconds divided by the client's `history` reads |
| `req/s` | Requests per second through the proxy |
| `connections` | TCP connections the proxy accepted during the measured seconds. A client that keeps its connection open counts 0 or 1. |
| `busy replies` | Replies, summed over the kept runs, in which the hub found no free runtime pipe and sent nothing |
| `http down B/s` | Reply bytes per second through the proxy, then requests and reply bytes per second for each command |

Compare a CPU percentage only with runs interleaved on the same machine. `Minstr/s` is steadier across load and core placement.

## Profile a run

`cpu.py` measures one run, and with `sample` as its last argument it also records a macOS `sample` profile of the TUI and the hub next to its JSON output. Do not report the CPU of a profiled run, because the profiler slows the process.

```sh
DECK_BIN="$TUI_CPU_DIR/new/bin/deck" python3 scripts/bench/tui-cpu/cpu.py "$TUI_CPU_DIR/busy.json" busy 1 30 5 sample
python3 scripts/bench/tui-cpu/samplesum.py "$TUI_CPU_DIR/busy.json.tui.sample.txt" tui.Model.draw tui_markdown Vaxis.render
```

`samplesum.py` prints the busy samples, excluding blocked time, under each function whose name contains a pattern.
