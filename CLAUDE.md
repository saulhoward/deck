# CLAUDE.md

Deck is a personal coding-agent tool with one user. A Zig hub supervises one private TypeScript runtime, which embeds Pi to store every conversation and call the model provider. Zig runs file and shell tools on the machine that holds each task's workspace, and Rex opens and keeps the task terminals.

Coding agents write all of Deck's code. Before you add a helper, check the [one-owner table](#one-place-for-each-invariant). A second copy of an invariant fails `npm run check`.

## Layout

Each subsystem's reference file holds its contracts and rules. [docs/DEVELOPER.md](docs/DEVELOPER.md) has the architecture paragraph and the full source map.

| Subsystem | Zig in `src/` | TypeScript in `runtime/src/` | Reference |
| --- | --- | --- | --- |
| Hub, CLI and state | `main.zig`, `state.zig`, `hub.zig`, `hub_session.zig` | `main.ts`, `ipc.ts`, `protocol.ts`, `deck.ts`, `runtime-open.ts`, `chat-doc.ts` | [architecture](docs/reference/architecture.md) |
| Wire contracts | `generated/contracts.zig`, `*_contracts.zig` | `generated/contracts.ts`, `*-contracts.ts` | [contracts](docs/reference/contracts.md) |
| Tasks, subagents and settings | `managed_child.zig`, `views.zig`, `model_settings.zig` | `task-*.ts`, `subagent*.ts`, `agent-names.ts`, `providers.ts` | [hub](docs/reference/hub.md) |
| Effects, storage and recovery | `native.zig`, `private_store.zig`, `worker.zig`, `shell.zig` | `backup*.ts`, `compatibility.ts`, `credentials.ts`, `force-start*.ts` | [storage](docs/reference/storage.md) |
| Workers and Rex | `worker*.zig`, `remote*.zig`, `rex*.zig`, `frame.zig`, `agent_startup.zig`, `task_relay.zig` | `rex-*.ts`, `worker-*.ts`, `here-adoption.ts`, `launcher-*.ts` | [workers](docs/reference/workers.md) |
| TUI and read views | `tui*.zig`, `agent_form*.zig` | `tui-*.ts`, `views.ts`, `view-text.ts` | [tui](docs/reference/tui.md) |
| MCP | `mcp_*.zig` | `mcp-*.ts` | [mcp](docs/reference/mcp.md) |
| Build and tests | `build.zig`, `*_test.zig`, `*.test.json` | `*.test.ts` | [build-and-test](docs/reference/build-and-test.md) |

`contracts/wire.schema.json` is the source for every wire shape. `scripts/` holds the contract generator, the test runner, the PTY driver and the checks. `nix/deck.nix` defines the package and every `nix flake check` derivation.

## Build and test

Run everything from the repository root inside the pinned shell. `nix develop` enters it, and `nix develop -c <command>` runs one command in it.

```sh
npm ci --ignore-scripts                 # first time, or after package-lock.json changes
zig build                               # zig-out/bin/deck and deck-worker
zig build test --summary all            # Zig tests, never cached
zig fmt --check build.zig src
npm run build                           # tsc into runtime/dist
npm run check                           # contracts:check, check:helpers, then tsc --noEmit
npm run check:helpers                   # one-owner rules, any limits and doc links
npm run contracts:generate              # after editing contracts/wire.schema.json
npm run contracts:check
DECK_TEST_BINARY="$PWD/zig-out/bin/deck" node scripts/test-runtime.mjs integration
DECK_TEST_BINARY="$PWD/zig-out/bin/deck" node scripts/test-runtime.mjs terminal
DECK_TEST_BINARY="$PWD/zig-out/bin/deck" node --test runtime/dist/writer-lock.test.js
node scripts/zig-import-cycles.mjs      # lists the import cycles in src and exits 1 if any
nix flake check --all-systems --no-build # evaluates every check on both systems
nix build .#checks.aarch64-darwin.helpers --no-link
nix flake check                         # the full gate that CI runs
```

`node scripts/test-runtime.mjs` runs `runtime/dist`, so run `npm run build` first, and `zig build` when Zig changed. Flakes read only tracked files, so `git add` a new file before a `nix` command needs it. Opt-in Rex suites and package checks are in [build-and-test](docs/reference/build-and-test.md).

## One place for each invariant

`scripts/check-shared-helpers.mjs` enforces the rules named below. Each rule lists the exact files allowed to match and why. Call the owner, and never add a file to an allowlist to land a copy.

| Invariant | Owner | Rule |
| --- | --- | --- |
| Pi ID bound, 2^53-1 | Generated `validPiId`. `ChatId` has `"format": "safe-integer"` in `contracts/wire.schema.json`. | `pi-id-bound` |
| Durable file writes | `Native.atomicWrite` in `src/native.zig`, with `Publish.create` for create-only | `atomic-write` |
| u32 big-endian frames | `src/frame.zig`, and `runtime/src/protocol.ts` in TypeScript | `frame` |
| Rex CLI calls | `rex_cli.argv` and `rex_cli.run` in `src/rex_cli.zig` | `rex-cli` |
| Inherited writer lock | `verifyWriterLock` in `runtime/src/writer-lock.ts` | `writer-lock` |
| Binaries in tests | `/bin/sh` and build inputs from `nix/deck.nix`, called from PATH | `host-binary` |
| `any` in `runtime/src` | Per-file limits in `scripts/any-allowlist.json`. Lower a limit when you remove a use. | `any` |
| Private files | `openFile`, `readPrivate` and `identity` in `src/private_store.zig`. `absolute` and `sha256Hex` in `src/native.zig`. | none yet |
| Wire shapes | Edit `contracts/wire.schema.json`, then run `npm run contracts:generate` | `contracts:check` |
| Pi harness access | `DeckRuntime` methods. The harness is private, and only tests read `testHarness`. | `test-harness` |
| Hub command names and their access, hub-ID and failure policy | The `commands` table in `contracts/wire.schema.json`, read through generated `commands` and `command_info`. A command's own rules go in `command-semantics.ts` and `command_semantics.zig`. | `command-list` |

Never hand-edit `src/generated/contracts.zig` or `runtime/src/generated/contracts.ts`. `.gitattributes` marks them generated. `node scripts/contract-churn.mjs` measures how far a schema edit spreads.

## PTY tests

`scripts/tui-pty-test.py` drives the real TUI in a PTY.

- Every capture that asserts a change waits for that state first, with `wait`, `wait_absent`, `wait_match` or `wait_change`, or `wait_output` to count raw redraws of an animation. A fixed sleep or a single read is a flaky test.
- The driver drains output while it writes and during checkpoints. It waits until the client has read its keys (FIONREAD on macOS), and it closes the master before it reaps a killed client.
- To reproduce macOS CI timing, run the suite under `taskpolicy -c background`.
- `scripts/test-runtime.mjs` puts any test file that uses the PTY driver in the terminal shard. It kills a suite after `DECK_TEST_WATCHDOG_SECONDS` (default 1200) and prints the process tree. It refuses to run without `DECK_TEST_BINARY` unless `DECK_ALLOW_SKIPS=1`.
- Nix runs tests in a sandbox that holds only `/bin/sh` and declared build inputs. Never exec `/usr/bin/env`, `/bin/cat` or another host path. Add the tool to `nix/deck.nix` and call it by name.

## Standing decisions

- Deck has one user.
- The client and the hub upgrade together, so add no compatibility shims.
- Rex is the only remote worker path, and workers host no MCP servers.
- Web and mobile clients come later, so keep the protocol client-neutral.
- The hub runs on x86_64 Linux. Agent machines are Apple Silicon Macs.

## Commits

- Write an imperative, sentence-case subject with no prefix, such as `Frame remote links and the worker through one module`.
- Start the body with the evidence: what was wrong, the measured effect, and what proves the change. Then say what changed.

## Reference

- [Architecture](docs/reference/architecture.md): terms, the process diagram and the boundaries every change keeps.
- [Contracts and wire](docs/reference/contracts.md), [hub workflows](docs/reference/hub.md) and [storage, receipts and recovery](docs/reference/storage.md).
- [Workers, Rex and startup](docs/reference/workers.md), [TUI and read views](docs/reference/tui.md) and [native MCP tools](docs/reference/mcp.md).
- [Build, packaging and tests](docs/reference/build-and-test.md).
- [Operations](docs/OPERATIONS.md), [Roadmap](docs/ROADMAP.md) and [History](docs/HISTORY.md).
