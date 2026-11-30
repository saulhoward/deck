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

### Wave 4: model the domain

- A schema command registry. It becomes the client-neutral API for later web and mobile clients.
- A TUI view enum and one shared pager. This fixes the bug where `:tasks` and `:tools` overlap.
- One union type for history paging.
- Per-agent ordering in place of the hub's global serialization. Measure the cost of the current serialization first.
- `src/tui.zig` and `runtime/src/deck.ts` split into smaller modules.

### Wave 5: measured performance

Measure each item before you change it.

- The TUI pipe read loop.
- Redundant JSON round trips.
- Layout work on every frame.
- Head-of-line blocking in the hub.
- The startup fingerprint. Every new process hashes about 12,700 dependency files (about 80 MB). One option is a verified build-time manifest for immutable Nix payloads, with byte validation kept for mutable checkouts. Do not replace the code identity with version strings or an unvalidated cache.

## Later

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
