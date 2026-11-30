# Hub head-of-line benchmark

These scripts measure how long TUI-style polls wait behind other commands on one hub. The Zig hub relays one HTTP exchange at a time to the runtime, so a slow command delays every request queued behind it. [History](../../../docs/HISTORY.md#hub-head-of-line-measurement-2026-11-30) records the 2026-11-30 results and the decision they support.

The scripts start a scratch hub with its own state directory, port and a fake `rex`. They never contact the operator's hub or Rex.

## Settings

Every script reads these environment variables.

| Variable | Default | Meaning |
| --- | --- | --- |
| `HOL_DIR` | `$TMPDIR/deck-hub-hol` | Scratch state, workspace, fake `rex` and all output |
| `HOL_PORT` | `52971` | Port of the scratch hub |
| `HOL_BIN` | `zig-out/bin/deck` | The `deck` binary under test |
| `HOL_RUNTIME` | `runtime/dist/main.js` | The runtime that the hub starts |
| `HOL_CONFIGS` | all 15 configurations | Configurations that `matrix.sh` runs |
| `HOL_ROUNDS` | `5` | Rounds that `matrix.sh` runs |
| `HOL_SECONDS` | `25` | Measured seconds per run, after a 5-second warm-up |
| `HOL_REX` | `rex` on `PATH` | The real Rex executable for `realrex.sh` |

A configuration is `N:none`, `N:big` or `N:rex:SECONDS`. `N` is the number of poller clients, from 1 to 6. The second field names the slow client that runs beside them:

- `none` runs no slow client.
- `rex` sends back-to-back `rex_open` to one task. The fake `rex` sleeps `SECONDS` and then fails, so each open spends that long in Rex target discovery.
- `big` reads back-to-back 40-entry history pages of about 790 KB from a chat of 19 KB entries.

## Run the matrix

Run these commands from the repository root, inside `nix develop`.

1. Build the runtime and a release binary, as the package does:

	```sh
	export HOL_DIR=$(mktemp -d)
	npm run build
	zig build -Doptimize=ReleaseSafe --prefix "$HOL_DIR/release"
	export HOL_BIN="$HOL_DIR/release/bin/deck"
	```

2. Start the scratch hub in a second shell with the same `HOL_DIR` and `HOL_BIN`. Stop it with Ctrl-C when you finish.

	```sh
	scripts/bench/hub-hol/start-hub.sh
	```

3. Create 7 tasks and about 90 history entries in each polled chat. The script waits until the mock provider has answered every input.

	```sh
	node scripts/bench/hub-hol/setup.mjs
	```

4. Run the matrix and print the summary table. The full matrix takes about 40 minutes.

	```sh
	scripts/bench/hub-hol/matrix.sh
	node scripts/bench/hub-hol/analyze.mjs
	```

	To run a smaller matrix, set `HOL_CONFIGS="1:none 3:none 1:rex:0.5 3:rex:0.5" HOL_ROUNDS=1`.

Each run writes `$HOL_DIR/data/load-<tag>.json` and its raw client records to `$HOL_DIR/data/raw-<tag>/`. `$HOL_DIR/data/matrix.log` has the load average after each run.

## Read the summary

`analyze.mjs` prints one row for each configuration. Each cell is the median across rounds, with the range in brackets. It drops a run whose 1-minute load average rose above 4.

| Column | Meaning |
| --- | --- |
| `runs` | Runs kept out of runs made |
| `load max` | Highest 1-minute load average in the kept runs |
| `poll p50 ms`, `poll p95`, `poll p99` | One TUI poll: `model_settings`, then the latest 80 history entries with activity and progress, and `status` every 2 seconds |
| `hist p50` | The history request in a poll |
| `model_settings p50` | The `model_settings` request in a poll |
| `slow cmd p50` | The slow client's request: `rex_open` or the large history page |
| `errors` | Failed requests. A fake-Rex `rex_open` fails by design. |
| `busy %` | Share of wall time with at least one request in flight |
| `overlapped %` | Share of requests that started while another was in flight |
| `req/s` | Requests per second from all clients |
| `cpu hub/runtime %` | CPU time of the Zig hub and the Node runtime, as a share of one core |

## Other measurements

- `node scripts/bench/hub-hol/cmdtime.mjs [reps]` times each hub command from one client against the idle hub.
- `node scripts/bench/hub-hol/gap.mjs <gapMs> [reps]` repeats three commands with an idle gap between requests. It separates the cost of waking an idle hub from the service time.
- `node scripts/bench/hub-hol/svc.mjs <tag suffix>` splits each request's latency into service time and queue wait, as if the hub were one FIFO server. For example, `n6-none` reads every `raw-r*-n6-none` directory.
- `scripts/bench/hub-hol/realrex.sh` starts an isolated Rex server under `$HOL_DIR/rex` and times the exact Rex CLI calls the hub makes. It needs a real `rex`.
