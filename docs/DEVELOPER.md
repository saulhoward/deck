# Developer guide

Deck runs one Zig hub per state directory. The hub holds the writer lock and supervises one private TypeScript runtime, which embeds Pi (`pi-durable` and `pi-ai`). Pi owns conversations, input queues, generation, tool tasks, checkpoints and history. Zig owns transport, process supervision, native effects and the TUI. Clients reach the hub over loopback HTTP, and the hub reaches the runtime over private IPC. Rex owns terminals. Workers enrolled through Rex run file, shell and Rex effects on their own machine, and no worker holds a Pi runtime or transcript. [Architecture](reference/architecture.md#architecture-and-ownership) has the process diagram and the boundaries every change keeps.

The reference files describe implemented behavior unless a section is marked **target design**. Read the [README](../README.md) for the user workflow, the [Roadmap](ROADMAP.md) for planned work, and [History](HISTORY.md) for earlier changes and validation. Coding agents start at [CLAUDE.md](../CLAUDE.md).

## Reference files

| File | Covers |
| --- | --- |
| [Architecture](reference/architecture.md) | Terms, the process diagram, ownership boundaries, the target interactive and scheduled design, and change rules. |
| [Contracts and wire](reference/contracts.md) | The schema and generated bindings, transports, worker links, launcher authority, commands, IDs and failure policy, admission and drafts. |
| [Hub workflows](reference/hub.md) | Model selection, skills and instruction import, `deck hub`, briefs, agent names, message provenance, tasks, subagents and providers. |
| [Storage, receipts and recovery](reference/storage.md) | Native tool limits, receipts and cancellation, state layout, the implementation gate, and offline backup and restore. |
| [Workers, Rex and startup](reference/workers.md) | Automatic startup and enrollment, worker lifetime and live handoff, the offline worker transition, `deck agent --here` adoption, and Rex integration. |
| [TUI and read views](reference/tui.md) | History and samples, the TUI boundary, Vesper presentation, external editing and terminal status. |
| [Native MCP tools](reference/mcp.md) | Target design for hub-hosted MCP: ownership, profiles, grants and credentials, invocation and recovery, and the stdio contract. |
| [Build, packaging and tests](reference/build-and-test.md) | Pinned tools, local checks, opt-in Rex suites, contract regeneration, Nix package checks and cross-builds. |

## Source map

| Path | Responsibility |
| --- | --- |
| `src/main.zig`, `src/state.zig` | CLI, private state, writer lock, supervision, and administrative launch |
| `src/native.zig`, `src/runtime_paths.zig` | Explicit I/O/environment, process helpers, and runtime paths |
| `src/hub.zig` | Loopback HTTP connections, the pool of private command pipes, and reply validation |
| `src/remote*.zig`, `runtime/src/remote-contracts.ts` | Rex-enrolled worker links: loopback transport, registration pins and connection-generation fencing |
| `src/worker.zig`, `src/shell.zig` | Native effects, receipts, capacity, and cancellation |
| `src/mcp_*.zig`, `runtime/src/mcp-*.ts` | Native stdio supervision/profiles/receipts; strict schemas, central Pi tool adapters and hub-only grants |
| `src/rex*.zig` | Rex discovery, forwarding, enrollment, native worker transport, terminal creation/adoption and inspection |
| `src/agent_startup.zig`, `src/hub_session.zig`, `src/private_store.zig` | Managed selection, worker/session lifetime and private native recovery metadata |
| `src/agent_form*.zig`, `runtime/src/agent-{wizard,storage,control-main}*.ts` | Creation form, exact client startup stages and list/resume/recovery |
| `runtime/src/rex-routes.ts`, `startup-status.ts` | Dynamic pinned native routes and client-only canonical readiness observation |
| `src/tui*.zig` | TUI widget, Vesper theme/layout, Markdown cells, modal editor, bridge and terminal status |
| `runtime/src/deck.ts`, `runtime-open.ts`, `chat-doc.ts` | Pi adapter facade, store open, saved chat bindings, admission, and settings |
| `runtime/src/main.ts`, `ipc.ts`, `protocol.ts` | Runtime startup, command dispatch, and framing |
| `runtime/src/host-files.ts`, `runtime/src/remote-files.ts` | Saved-worker tool adapters/routing; no Node filesystem or cross-host fallback |
| `src/worker_main.zig`, `src/remote_worker.zig` | `deck-worker` CLI and Rex worker session: native effects and receipts, no Node, Pi or provider store |
| `src/worker_handoff.zig`, `src/worker_upgrade.zig`, `src/worker_client.zig`, `runtime/src/worker-handoff.ts`, `worker-upgrade*.ts` | Live worker handoff, checked offline worker upgrades, and dispatch through a worker's original client |
| `runtime/src/here-adoption.ts`, `attached-client.ts` | `--here` adoption of the current Rex terminal and current-terminal attachment over the worker launcher |
| `src/task_relay.zig`, `runtime/src/remote-clients.ts` | Bounded worker-link RPC; mutually exclusive task/launcher authority and correlated replies |
| `runtime/src/launcher-{contracts,hub}.ts` | Closed launcher requests/ACKs and hub-side approved-machine/ownerless-task guards |
| `runtime/src/launcher-{client,drafts}.ts` | Client-only Unix transport to the enrolled worker and exact private unacknowledged requests |
| `runtime/src/task-client.ts`, `task-target.ts` | Client-only Unix transport and exact explicit task-target validation |
| `runtime/src/hub-client.ts`, `drafts.ts` | Bounded HTTP and durable request drafts |
| `runtime/src/tui-bridge.ts`, `tui-session.ts`, `tui-workspace.ts` | Client-only adapter and bounded local git display observation |
| `runtime/src/task-tools.ts`, `task-control.ts`, `subagent.ts`, `task-groups.ts`, `message-causality.ts` | Model task inspection, independent tasks, owned delegation, and the message hop budget |
| `src/managed_child.zig`, `runtime/src/managed-child.ts` | Managed child links, problem-only briefs and creation receipts |
| `runtime/src/subagent-view.ts` | Read-only, parent-scoped subagent chat reads |
| `src/tool_inventory.zig`, `runtime/src/tool-inventory.ts` | Read-only selected-chat tool inventory |
| `src/user_resources.zig`, `runtime/src/skill-tools.ts`, `user-paths.ts` | Skills and personal `AGENTS.md` on the executing machine, at fixed user paths |
| `runtime/src/agent-names.ts` | Versioned name algorithms, central transactional sequence and permanent name reservations |
| `runtime/src/instruction-import.ts`, `instructions-view.ts` | Explicit import task and read-only provenance |
| `runtime/src/views.ts`, `progress.ts`, `agent-status.ts` | Bounded live projections from Pi records |
| `src/message_content.zig`, `runtime/src/message-content.ts`, `tui-content.ts`, `view-text.ts` | Chunked full-message export for the viewers, and sanitized, budgeted display text |
| `runtime/src/rex-*.ts` | Pi-owned Rex attempts, startup, inspection, and receipt repair |
| `runtime/src/providers.ts`, `credentials.ts`, `login*.ts` | Startup auth selection, private OAuth credentials, online/offline login |
| `runtime/src/auth-bootstrap*.ts` | Pre-lock 1Password reference validation and process handoff |
| `runtime/src/compatibility.ts`, `backup*.ts` | Implementation gate and offline backup/restore |
| `runtime/src/force-start*.ts` | `deck serve --force` discard under the writer lock |
| `runtime/src/command-policy.ts`, `client-access.ts` | Failure guidance by each command's failure class, and the client interaction policy |
| `contracts/wire.schema.json` | Authored source for Deck wire shapes |
| `scripts/generate-contracts.mjs` | Deterministic Zig/TypeScript contract generation |
| `scripts/check-shared-helpers.mjs`, `scripts/any-allowlist.json`, `scripts/check-doc-links.mjs` | One-owner helper rules, the runtime's `any` limits, and Markdown link and anchor checks |
| `src/generated/`, `runtime/src/generated/` | Generated contract bindings; never hand-edited |
| `runtime/src/command-semantics.ts`, `src/command_semantics.zig` | Per-command rules the command table cannot state: argument refinement, reply correlation and caller access |
| `src/views.zig`, `src/model_settings.zig`, `src/task_brief.zig`, `src/*_contracts.zig`, `runtime/src/*-contracts.ts`, `host-inventory.ts`, `responses.ts` | Semantic checks over generated shapes: byte bounds, reply correlation and cross-field rules |
| `src/*.test.json`, `src/*test*.zig`, `runtime/src/*.test.ts` | Shared fixtures, native tests, and runtime/fault tests |
| `scripts/tui-pty-test.py` | Real-PTY input, screen, status, and restoration checks |
| `flake.nix`, `nix/deck.nix`, `flake.lock`, `build.zig*`, `package*.json` | Toolchain, dependency, build, and package definitions |

Paths in the table are relative to the repository root. Internal adapter methods are not permission to bypass the running hub.
