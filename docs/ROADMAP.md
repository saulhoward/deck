# Roadmap

Deck is in a stabilization pass. Each wave lands on its own branch and ends with green CI on Linux and macOS. [History](HISTORY.md) holds the evidence for shipped work. The [developer guide](DEVELOPER.md) describes the current contracts.

## Now: stabilization waves

### Wave 1: green CI (done)

CI passes on `ubuntu-latest` and `macos-latest`. The PTY test driver waits for the asserted screen state instead of capturing at fixed points. A 30-minute job limit stops a leaked test process from holding the runner.

### Wave 2: deletions (done on the `wave-2-deletions` branch)

Wave 2 deletes code that served only removed paths or older peers. The hub and its clients upgrade together, so they no longer need shims for an older peer.

- Four unused worker serve wrappers, and the `aarch64-linux` flake system.
- The plain `--no-tui` client, `--message`, `--login` and the `deck rex` CLI.
- The static Tailscale worker path, with `deck serve --workers`, `--tailscale`, `deck-worker init`, `deck-worker identity`, `deck-worker run`, `deck remote-check` and `deck agent --launch-from`. Worker-hosted MCP went with it. Rex enrollment is the only remote worker path, and MCP servers run only on the hub.
- Compatibility code for older peers. This covers the constant capability flags, `create_task_brief` (now part of `create_task`), the flat `entry.text` copy, Pi tool replay readers for older receipts, legacy admission captures, the startup name backfill and the startup branch for workers without live handoff.
- The standalone worker Nix package. `deck-worker` ships in the default package.

### Wave 3: consolidate (done on the `wave-3-consolidate` branch)

Wave 3 gives each repeated invariant one owner. `npm run check` and the `helpers` Nix check fail a new copy of six of them.

- Stable names in the generated contracts, so that a schema edit stops renumbering thousands of lines.
- The safe `PiId` bound, expressed in the schema.
- One writer-lock check, one `atomicWrite` and one framing module.
- Generic file helpers moved out of `src/mcp_profiles.zig`.
- No import cycle through the Rex modules.
- A short `CLAUDE.md` with a module map, and `DEVELOPER.md` split into reference files.
- CI checks that refuse a re-implemented shared helper.
- A per-file limit on `any` types in `runtime/src`, in place of a TypeScript linter that would add npm dependencies.
- `.gitattributes` entries that mark generated files.

### Wave 4: model the domain (done on the `wave-4-domain` branch)

Wave 4 moves repeated checks into tables and types.

- A schema command registry. The `commands` table in `contracts/wire.schema.json` sets each command's arguments, result, access and failure policy. `runtime/src/ipc.ts` dispatches through a typed handler record, clients call through `call<K>`, and the Zig hub parses each request once at HTTP ingress. The registry is the client-neutral API for later web and mobile clients.
- A TUI view enum, one shared pager and one command table. A late picker reply can no longer hide another view, which fixes the bug where `:tasks` and `:tools` overlap.
- Part of the history-paging union. The five fields of a Ctrl-N gesture are now one optional struct. Older reads, newer reads, queued returns and draw barriers stay separate, because they are meant to coexist and do not reduce to one union.
- `src/tui.zig` split into text, sidebar and dialog modules. `runtime/src/deck.ts` split into the runtime facade, Rex terminals, views and store open, and the Pi harness is private to `DeckRuntime`.
- A measurement of the hub's serialization: [hub head-of-line measurement](HISTORY.md#hub-head-of-line-measurement-2026-11-30). Per-agent ordering moved to Later, and the [concurrent hub](#concurrent-hub-done-on-the-concurrent-hub-branch) then replaced the serialization.

### Wave 5: measured performance (done on the `wave-5-perf` branch)

Wave 5 measured each item before it changed it. The [TUI polling record](HISTORY.md#tui-polling-record-2026-11-30) has the numbers and the wave summary.

- The TUI pipe read loop (done, no measurable gain). The TUI now reads each reply through the shared frame reader.
- Layout work on every frame (done). The TUI lays out each history message once and reuses its rows. A busy TUI went from 16.9% to 3.3% of a core, and an idle one from 2.1% to 0.6%.
- The startup fingerprint (done). Only the runtime hashed its implementation, once per start: about 13,300 files and 152 MB, or about 72% of a warm `deck serve`. An installed package now reads a digest that its Nix build recorded and checked, and a checkout still hashes every byte: [startup implementation record](HISTORY.md#startup-implementation-record-2026-11-30).
- Polling and redundant JSON round trips (done). A poll reads only the history entries after the newest one it holds, an unchanged snapshot crosses the helper pipe as a small `unchanged` reply, and `model_settings` follows the 2-second `status` cadence. An idle TUI's hub traffic fell from 250 KB/s to 1.6 KB/s. The helper still encodes a changed snapshot twice and the TUI still parses it twice. An idle TUI no longer does either, so they stay.

### Concurrent hub (done on the `concurrent-hub` branch)

The [concurrent hub record](HISTORY.md#concurrent-hub-record-2026-11-30) has the numbers.

- Concurrent connections (done). The hub serves each connection on its own thread over a pool of eight runtime pipes, one exchange per pipe, with every fence of the serialized hub kept. Beside back-to-back 2-second Rex reads, a TUI poll takes 18 ms at the median instead of 5.8 seconds. The hub needed no per-agent ordering: each connection stays sequential, and the runtime already serializes admission and configuration changes.
- Kept-alive connections (done). An idle TUI's helper keeps one connection instead of opening 136 a minute, and does 14% less work.

## Later

- **Idle TUI helper CPU.** An idle TUI's helper, hub and runtime take 2.03% of a core, against a target well under 1%: [concurrent hub record](HISTORY.md#concurrent-hub-record-2026-11-30). The helper takes 1.42% of it. Its busy time now goes mostly to fetch's own work for each request and to projecting its held history page again on every poll. A prototype that kept each entry's projection cut the helper's instructions by 23%: [TUI polling record](HISTORY.md#tui-polling-record-2026-11-30).
- **Coded TUI notices.** The TUI helper still builds display strings, such as `TuiChat.rexState` and the tools text in `tui-content.ts` and `tui-session.ts`. Send codes, and let the Zig TUI choose the words.
- **A closed `CommandError.code`.** The code is any lowercase identifier. Close it to `KnownCommandErrorCode` in `contracts/wire.schema.json`.
- **A faster "Rex title and program status" PTY test.** Under background QoS it runs in 20 to 22 seconds against its 25-second timeout. Find where the time goes before a slow CI runner fails it.
- **Real-network startup acceptance (Phase 4a).** Automatic startup and Rex forwarding have isolated API-14 tests only. Run the normal remote flow over API-14 HTTPS on two machines. Cover same-host detection, wrong-account refusal, detach and reconnect, cancellation and lost ACKs. Include a live worker handoff between two different full Nix releases.
- **Power-loss durability tests.** Receipt, config, restore-marker and backup publication already sync their directories. Add injected failures at each write, sync, rename and activation step, and a VM power-cut test. Make newly created state-root ancestors durable too.
- **A separate readiness signal.** The writer exchange fails closed on one overall timeout. Cold startup and a command that arrives before readiness share that budget. Add a correlated starting, ready, draining or failed signal, with separate startup and request budgets.
- **Streamable HTTP MCP and one real service (Phase 5).** Build a bounded native HTTP client with TLS, sessions and host-local credentials. Add OAuth only when the chosen service needs it. Keep the current grant and receipt rules, and never resend a lost write.
- **MCP on Rex workers.** Worker-hosted MCP was removed with the static worker path. A Rex-enrolled worker needs its own profile approval and grant routing first.
- **Scheduled jobs.** Pi-owned durable schedules, with a stable job chat, a unique identity for each run, and configuration and file contents captured per run. Jobs never allocate Rex terminals.
- **More providers**, and live provider acceptance for OAuth refresh, entitlement and revoked grants. Automated tests stay offline.
- **Web and mobile clients**, built on the wave 4 command registry.
- **The three remaining Zig import cycles.** `node scripts/zig-import-cycles.mjs` reports hub, tui_bridge and their tests (7 files), the message viewer (3 files), and the worker and remote link group (9 files).

## Shipped

- Phase 0, the two-machine baseline: [acceptance record](HISTORY.md#phase-0-two-machine-acceptance), 2026-11-12. It ran on the static worker path, which wave 2 removed.
- Phase 1, the hub workflow with `deck hub`, task briefs, grouped inspection, host selection and `hub_message`: [Phase 1](HISTORY.md#phase-1-hub-workflow-and-coordination).
- Phases 2 and 3, native stdio MCP and tool profiles: [validation](HISTORY.md#mcp-validation) and [two-machine run](HISTORY.md#mcp-two-machine-acceptance). Wave 2 removed the worker-hosted half.
- Phase 4, the remote create and open launcher: [Phase 4](HISTORY.md#phase-4-remote-launcher). Wave 2 removed `--launch-from`. On a Rex worker, `deck agent` lists, creates and opens tasks.
- Phase 4a, automatic startup and Rex forwarding: [isolated validation](HISTORY.md#automatic-startup-validation). The real-network gate is under [Later](#later).
- Live worker handoff and checked offline worker upgrades: [startup and recovery review](HISTORY.md#startup-and-recovery-review).
- Managed children, built on 2026-11-20 and 2026-11-21 as Pi ownerless conversations. They are the old roadmap's "interactive children" item: [managed children](managed-children.md).
- Message selection, with the Neovim and Leaf viewers: [Vesper presentation](reference/tui.md#vesper-presentation).
- `deck agent --here`, which creates or resumes a task in the current terminal: [form, adoption and recovery](reference/workers.md#form-adoption-and-recovery).
- `deck serve --force`, which discards all unfinished work before startup: [implementation gate](reference/storage.md#implementation-gate).

## Out of scope

- Pi coding-agent extension compatibility. No plugin loader, hook or UI emulation, Pi session on a worker, provider-plugin import or automatic `.pi` discovery.
- Automatic replay of input, MCP effects or Rex creation, and hidden retry of a mutation. Detach is not stop, a stop ACK is not drainage, and loss is not rollback.
- Agent loops or transcript replicas on workers. One hub owns agents, model calls and canonical history.
- Cross-host failover, and fallback from an unavailable remote hub or worker to a local one.
- Automatic terminal cleanup. Rex creation stays best-effort.
- Source triage, managed worktrees, browser and mobile automation, embeddings and learning.
