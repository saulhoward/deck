# Architecture

## Terms

- **Canonical state:** the authoritative records in Pi, not a client display or sample.
- **Admission:** Pi has accepted a request. The work may still fail or remain unfinished.
- **Receipt:** retained evidence of admission, native acceptance, or a result. Check which kind it records.
- **Deck task:** a persistent work grouping and chat. It is not an individual Pi execution task.
- **Pi execution task:** a unit of execution, such as a generation or tool invocation, owned by Pi.
- **Execution machine:** the assigned host for workspace and native tools, not a separate model runtime.
- **Tool host:** the hub, running Deck's native MCP client and its approved server processes/connections. Not a TUI or an agent runtime. Workers do not host MCP servers.
- **Tool profile:** an explicitly approved, versioned selection of MCP servers, tool grants, execution configuration and local credential references. Attaching a terminal does not select or change it.
- **Ownerless task:** an independent task chat. Stopping its sender does not stop it.
- **Drain:** wait for already-issued work to settle after cancellation.
- **Fenced connection:** a failed connection that cannot accept more requests or apply late replies.
- **Atomic commit:** related changes become visible together in one storage transaction.

## Architecture and ownership

Current local implementation:

```text
Zig TUI -> client-only TypeScript helper --+
deck login -------------------------------+-> loopback HTTP -> Zig hub
                                                              |
                                                        private IPC
                                                              |
                                                   one TypeScript runtime
                                                   one Pi Harness/store
                                                              |
                                                     native effect pipes
                                                              |
                                                       Zig local worker
                                                       files, bash, Rex
```

Pi owns conversations, input queues, generation, tool tasks, checkpoints, and history. Zig owns transport, process supervision, native effects, and the TUI. Rex owns terminals. Rex-enrolled workers execute native effects and host task-scoped clients through their worker link. No worker owns a Pi runtime or transcript store.

Deck embeds `pi-durable` and `pi-ai`, not the full Pi coding-agent application. Its explicitly installed Pi Durable extension definitions are internal adapters, not a loader for user Pi plugins. The target integration surface is native MCP, not compatibility with Pi CLI extensions, hooks, commands, custom UI or provider plugins. Neither an existing Pi session nor `.pi` configuration grants Deck tools or credentials.

Keep these boundaries:

1. Use one Pi writer per state directory. Never open a second Harness against a running hub's store.
2. Send all chat input through the hub. Clients do not run inference or replicate transcripts.
3. Use Pi documents and transactions for Deck metadata. Do not add a task scheduler, execution queue, or task-completion state machine.
4. Run effects only on the saved machine and cwd. An unavailable assignment must not fall back to the hub or another host.
5. Keep detach, stop, process exit, and history deletion separate. A stop reply acknowledges a request, not completed drainage.
6. Preserve request identities and retained bytes. An unknown outcome is not permission to repeat an effect.
7. Treat tool access as trusted-user access, not a sandbox or multi-user permission system.

`serve` initializes fresh/default state while continuously holding the actual nonblocking exclusive writer lock, then passes its descriptor to the Node writer. Existing identity is retained; existing store contents without identity refuse. Fresh client-only state is allowed. Explicit `init` remains available, but is not required. A surviving child keeps the lock after supervisor death. Shell and Rex children must not inherit it.

Unexpected writer exit or failed Harness closure stops the hub with a nonzero exit. There is no automatic respawn. The hub serves each HTTP connection on its own thread and relays its requests to the writer over eight private command pipes: stdin and stdout, then seven inherited pairs. A pipe carries one exchange at a time, so a slow command, such as a Rex read that waits on `rex`, holds only its own client. A request that finds no free pipe within 5 seconds gets a correlated `busy` error and is never sent. Two deadlines start at an exchange's first request byte. At 15 seconds the client gets HTTP 504, outcome unconfirmed, and the hub still reads and drops the late reply before it reuses the pipe. At 60 seconds, which covers startup time after dispatch, the hub stops. A malformed or misdirected reply, or EOF or a write error on any pipe, also stops it. Every exchange in flight then closes its client without a response; a lost ACK is uncertain, not a reason to resend. Order across connections is undefined: the writer serializes admission and configuration changes itself, and the remaining races meet compare-and-swap checks or receipts. The [concurrent hub record](../HISTORY.md#concurrent-hub-record-2026-11-30) has the measurements. The listener alone is not a readiness signal, and an idle writer is not probed. Private-channel closure cancels owned shell groups and drains issued file work where possible.

### Target interactive and scheduled architecture

**Target design, partly implemented.** Local and assigned-host managed Rex task clients and verified native workers have isolated tests. A separate [two-machine Darwin arm64 acceptance run](../HISTORY.md#phase-0-two-machine-acceptance) passed with actual Tailscale peers, mock providers and a private Rex API 10 server, on the static worker path that has since been removed. Phase 1 adds creation briefs, grouped inspection, registered-host selection and bounded task-to-hub messaging. Native stdio MCP and task grants have source/installed coverage on the hub. Worker-hosted MCP had separate [two-machine acceptance](../HISTORY.md#mcp-two-machine-acceptance) before it was removed with the static worker path. Automatic remote bootstrap is implemented with separate API-14 isolated evidence; scheduled jobs and subagent terminals below remain planned.

Every chat uses the hub. One hub-owned Pi runtime stores conversations and runs interactive agents, scheduled jobs, and their children. Background execution uses Pi tasks in that runtime, not a new process or store for each job. Registered host connections carry native effects to the assigned execution machine. Model credentials stay at the hub.

| Work | Pi execution and history | Workspace and tools | Rex presentation |
| --- | --- | --- | --- |
| Interactive task | Hub | Assigned execution machine; explicitly granted hub MCP profiles | One named session on that machine, with the task's TUI |
| Interactive task's subagent | Hub-owned child conversation | Inherited binding and tool grants, never broader authority | Named TUI terminal inside the parent task's session |
| Scheduled job | Hub background execution; stable job task/chat | Assigned registered host and captured tool-profile references | None |
| Scheduled job's child agent | Hub-owned child execution | Inherited binding and grants | None |

For interactive work:

- The hub TUI lists saved tasks and their children, creates tasks, and switches read-only inspection. A task has a stable ID, title/name, problem statement, description, one primary conversation and optional owned children. These are metadata, not a second task-completion lifecycle. Connectivity, terminal presence, queued work and activity are separate observations; offline tasks remain visible.
- Creation saves the task brief without starting generation. The brief reaches model context through an explicit recorded input/configuration path, never a hidden prompt edit. Human input and agent-origin messages share that task's primary conversation, with distinct provenance.
- Hub and primary task agents coordinate through durable tools. `hub_message` is explicit follow-up input, with recorded reply correlation and an eight-hop causal limit. Admission acknowledgements and status samples never forward themselves as model input. TUI task locks do not remove the agent's explicitly granted coordination tools.
- `deck hub` opens the control client; `deck serve` remains a foreground service managed externally. On an enrolled worker, `deck agent` requests creation/opening through that worker's launcher authority. It neither weakens allocation-bound task RPC nor reinterprets existing inspector launches or grants general hub access.
- Opening a task in Rex routes through its assigned host and verified Rex server. It does not move the workspace or select an unrelated execution host.
- Task and child terminals run Deck TUI clients of existing hub conversations. They do not run another Pi engine. Labels aid navigation; full IDs establish identity.
- Closing a session does not delete its Deck task or Pi conversation. Explicit reopen restores access to the same chat without replaying input or starting another generation.
- Rex-owned processes can stop when their terminal is destroyed. This does not prove their effects were undone or that the agent completed.
- A child terminal does not change Pi ownership. Direct child input still needs defined input/lifetime rules; a new view alone grants no authority. Keep current foreground delegation while the primary-task/MCP workflow is built. Independent child model selection is not implied by model controls in primary task TUIs.

For scheduled work:

- Reuse the job's persistent Deck task and Pi conversation across runs. Individual Pi execution tasks and run admission IDs remain distinct.
- Each run has its own durable admission identity and captured file settings. A retry of that run reuses its original identity and captured contents; it does not reread newer files as the same run.
- Capture the specified configuration/instruction files through the assigned host. This is not a whole-worktree snapshot. Define capture timing, precedence, and failure rules before claiming a run is fully captured.
- Jobs and their children open no Rex sessions or terminals. Scheduling, recovery, and history inspection must not create terminal objects.
- Use Pi durable scheduling and ownership. Do not add a second queue, transcript store, or job-execution engine.

Remote task clients use the verified worker link and allocation-scoped hub dispatch. Rex connectivity alone does not authenticate a separate HTTP connection. An offline host keeps its assignment; neither interactive nor scheduled effects fall back to the hub. Current version-3 admission observations are not the required per-run file capture. Jobs are listed under [Later](../ROADMAP.md#later) in the roadmap.

## Change rules

- Add schema changes first, then generated outputs, semantic guards, and shared positive/negative fixtures.
- Test the actual serialized boundary and post-commit failure, not only in-memory types.
- Test save failure, lost ACK, stale identity, cancellation before/after acceptance, and unchanged retry bytes where relevant.
- Keep retained records compatible. Do not normalize old hashes, IDs, captures, receipts, or draft formats as a side effect.
- Use Pi public APIs. Keep owned-child authority and saved-host routing explicit.
- Use scratch state, fake providers, and isolated Rex servers. Do not alter live credentials, restart a live hub, or widen deadlines to make tests pass.
- Treat building and deployment as separate actions. Code/native/dependency changes can change the implementation fingerprint.
- Keep installation and first run in the README, operator procedures in [Operations](../OPERATIONS.md), current engineering rules here, future work in the Roadmap, and previous evidence in History. Use short sentences, active voice, and one meaning per term. Preserve legal notices verbatim.
