# Contracts and wire

## Wire contracts

### Schema and semantics

`contracts/wire.schema.json` is the single source for Deck-owned shapes. The generator supports a bounded subset of JSON Schema Draft 2020-12: local nonrecursive references, objects, bounded arrays and integers, strings, constants, enums, nullable pairs, and object unions whose variants exclude each other by a required constant or by a required property the other variant forbids. Unsupported keywords or shapes fail generation. Identifier-only string enums become Zig enums; bounded literal string enums (including `AgentRune`) become validated `[]const u8` values, with the same closed-membership guards in both languages.

Generated types are not sufficient validation. Validate at client send, the hub's HTTP ingress, command dispatch, serialized egress, and client ingress. Add semantic checks for:

- Exact transport, hub, chat, request, and task identities.
- Ownership, saved host/cwd, and supported capabilities.
- Safe IDs, ordering, cursor position, and state/result consistency.
- UTF-8 byte limits and existing UTF-16 limits, in addition to schema code-point limits.
- Effect uncertainty, retained hashes, and permitted retry behavior.

Keep unknown-field policies explicit. Some Pi record projections accept extensions; the request envelope, request arguments, closed snapshots and ACKs reject them. Do not turn malformed data into a valid observation by coercing, trimming, or inventing defaults. External Rex JSON needs its own bounded adapter; Deck's schema is not the Rex API.

Generated typed codecs are views, not lossless archive codecs. They can omit extensions or normalize some optional values. Forward original validated bytes and retain original request hashes, receipts, and captures. Never re-encode stored data merely to make it fit a new type.

### Transport

Private IPC uses a four-byte unsigned big-endian length followed by UTF-8 JSON. Bodies are objects, from 1 byte to 1 MiB. Invalid UTF-8/JSON, incomplete frames, and incompatible envelopes close the connection. Stdout is protocol-only. Use generic diagnostics on stderr; do not log rejected payloads or private errors.

A request envelope has `version:1`, a transport `id`, `command`, and command arguments. It may carry the expected `hubId`. A reply has the same version and ID, boolean `ok`, and exactly one of `result` or `error`. An envelope success still requires command-specific result validation. Serialization failure can occur after a commit; `invalid_response` is not rollback evidence.

The HTTP endpoint is `POST /v1/command` on `127.0.0.1:52800`, with an optional port override. It requires exact `Host: 127.0.0.1:PORT` and rejects every Origin-bearing request. Headers are limited to 8 KiB and bodies to 1 MiB, and a body needs Content-Length. A connection stays open after a 200 if the client asks to keep it. Any other status, HTTP/1.0 without keep-alive, or `Connection: close` closes it. A connection carries one request at a time, never pipelined. Socket I/O timeouts are three seconds within a request, and an idle connection closes after 30 seconds. The hub sends no `Keep-Alive` header, so a client closes an idle connection first. The hub holds up to 64 connections and never evicts an idle one, because a client does not resend a POST that a closed socket lost. There is no browser or remote-authentication support.

The shared client rejects redirects and bounds streamed response bytes before JSON parsing, regardless of Content-Length. Its deadline is ten seconds. Detach aborts client HTTP, not Pi work. Private IPC permits 16 active commands per pipe. The native HTTP bridge runs one exchange per command pipe, eight at once. It answers `busy`, not sent, after 5 seconds without a free pipe, and HTTP 504, unconfirmed, 15 seconds after it starts writing a request that has no reply yet. Inference and native effects continue independently.

`hubId` prevents silent redirection after port reuse; it is not authentication. Restored copies retain the same identity. Status capability flags such as `rexOpen`, `managedChildren` and `hostInventory` report configuration or the selected chat's eligibility. A missing flag means not available here.

### Worker link transport

Automatic enrollment (see [Transport and worker lifetime](workers.md#transport-and-worker-lifetime)) gives each worker one hub-side link on an ephemeral loopback listener. The worker reaches it through its own Rex forward tunnel; Rex host access authenticates that tunnel, and both ends refuse a socket whose peer is not `127.0.0.1`. The data challenge/hello pins hub, machine, implementation, ordered capabilities, client/socket pair and connection generation. The control and client channels repeat that generation in their headers before requests flow. Its boot nonce and monotonic sequence produce fresh challenges. A live generation cannot be silently replaced; extra sockets are closed rather than adopted, and stale cleanup cannot affect a replacement. These slots are connection bookkeeping, not Pi task state or an execution queue. No channel accepts HTTP; task RPC is confined to the client channel and hub-side allocation scope. The hello fingerprint is a compatibility pin, not hardware attestation.

Each host owns independent inherited native request/result/control pipes and one serialized gate owner. TypeScript routes by the exact saved `machineId`, using evented `uv_pipe` sockets for both local and remote descriptors rather than occupying the filesystem threadpool. An idle local result pipe must not block startup hashing/storage or require peer EOF to close, even with `UV_THREADPOOL_SIZE=1`. No labels, client PATH, default host, or current terminal can retarget a binding. Unregistered/offline hosts return `offline` without sending this attempt; that does not disprove effects from an earlier attempt, including before a hub restart. Discovery, allocation, inspection and receipt lookup use the assigned host's native implementation. The hub selects the registered client path/socket; native allocation checks them against the worker's registration before invoking Rex. Allocation requires API 8+ and local Unix endpoints; coordinator forwarding requires API 14+.

The transport keeps at most 20 in-flight/result slots per host (16 effects plus four progress samples upstream), with 1 MiB frames; it never persists a second execution queue. Connect is bounded to four seconds, handshake frames to 4 KiB/five seconds, and each additional channel pairing to 20 seconds. Network frame reads/writes use absolute five-second deadlines, including partial progress. Control heartbeats run independently at one second with a five-second loss threshold. Cancellation uses its own bounded fixed-size records and retains a 16-ID cancellation ring across reconnection. Result backpressure cannot block control delivery. File/progress requests have a 30-second transport deadline; bash has its requested/default timeout plus five seconds. These deadlines establish uncertainty, **not rollback or file-effect drainage**.

Requests cross the network with their original bytes and IDs, preserving native hashes/receipt encodings. A lost, malformed, wrong-ID, or timed-out connection fences that generation; issued calls return `effect_uncertain`, pending transport bytes are dropped, and no effect is replayed. The worker cancels process groups and drains its existing native work before it reconnects; it reconnects sockets only. Reconnect does not make an old result healthy or complete. Explicit same-identity requests consult original receipts: completed matches return the retained result, changed bytes conflict, accepted-without-result stays uncertain, and corrupt receipts are not permission to execute. A general read-only receipt/reconciliation UI remains future work; there is no automatic reissue after reconnect.

Worker shutdown/connection loss does not prove that accepted file effects finished or were undone. Stop and settle all hub work and independently resolve remote uncertainty before upgrades. The hub's backup cannot capture a worker directory. Never delete a held lock or run divergent restored clones. Retain immutable builds; do not overwrite a running executable.

Tests drive real loopback sockets through Rex-mode links: exact-byte lost-result recovery, cancellation under result pressure, host isolation, implementation refusal, stale generations and the client channel. The removed static path had [Phase 0](../HISTORY.md#phase-0-two-machine-acceptance) two-machine acceptance with actual Tailscale peers; the Rex transport has not had its own two-machine run.

### Worker-link task clients

Every Rex registration pins `rexClient: {executable,socket}`. The worker derives the socket as `/tmp/deck-rex-<uid>-<machineId>/client.sock`, inside a private directory. The client is the installed Deck that started the worker.

`src/task_relay.zig` supplies an ephemeral, framed RPC channel, not another executor. It binds a third loopback socket to the same pinned registration and fresh link generation. The effects/control streams and capacity remain independent. The worker publishes a mode-0600 Unix socket only inside its private socket directory after successful pairing. It refuses existing non-socket paths, removes only its stale socket under the held worker lock, and closes/unlinks the endpoint on session loss. No inbound worker TCP listener or remote HTTP listener is added.

Each worker allows eight task-client sockets/outstanding correlations, one request per local connection, with 1 MiB framed limits and no execution retries. Framing/flush deadlines remain absolute five seconds; clients abandon an unanswered call after ten seconds, and a worker fences a still-unanswered relay after fifteen seconds. The native hub keeps accepted in-flight calls, including partial private-pipe forwarding, until the original hub reply arrives: a detached request may already have applied or may still be admitted. This is bounded volatile transport, not a second durable command queue. Reconnect never resends it. Replies retain original generation, correlation and scope; old replies are consumed/discarded, not routed to successor sockets. All private RPC descriptors are preflighted against local/native/control descriptors and inherited only by the hub runtime. Local pipe corruption fences that host; network loss fences that generation and preserves native uncertainty.

`runtime/src/remote-clients.ts` uses the existing runtime/dispatch, not loopback HTTP. The inherited route supplies the authoritative machine ID. A request must name the current managed ownerless task, coherent machine/cwd, hub, allocation, full Rex block, and approved client/socket from the retained allocation plan. Only status/history/startup are allowed before startup registration. Remaining reads, input, stop, import and idle-only model configuration require matching startup. Login, task creation/listing/switching, hub chat access, and Rex replacement are refused. Remote status omits global Pi inspection and opaque provider model parameters. Native and TS bridges continue to pin hub/task/client mode.

Authorization runs before dispatch, after dispatch before releasing results, and again inside serialized mutation admission. Async-local guards are removed around actual Pi-owned execution so they do not become inherited authority/lifetime restrictions on background work. `stop` still acknowledges a request, not drainage. Replacing an allocation or changing approved client paths invalidates old task scope. Already admitted work is not rolled back by detach or revocation.

`runtime/src/task-client.ts` is a client-only bounded Unix transport with no store, inference, retry, redirects or provider login. The TUI launch path requires explicit hub/task/allocation and native `REX_BLOCK` with `--worker-socket`; it registers startup before accepting input. A failed initial startup exits, not restarts. Existing live clients can resume fresh reads after worker reconnection; mutations/settings remain uncertain until explicit recovery. Only the existing draft store retains exact pending input on the client.

Hub `:task-at {"machineId":"32 hex ID","cwd":"/absolute/path","title":"Task"}` adds explicit creation targets to the existing draft/ACK/open sequence. It does not migrate existing chats or change title-only task defaults. JSON preserves paths/titles with spaces without shell parsing. The existing TUI command-line bound remains 256 UTF-8 bytes with command paste disabled; longer targets use the `:new` form. Both bridge validators reject mixed actions, noncanonical machine IDs, relative/NUL/oversized paths and oversized titles; task clients and read-only task inspectors cannot use it.

Ordinary tests cover stale reply fencing, role/scope refusal at admission, exact lost-ACK drafts and explicit deduplication. The opt-in `DECK_TEST_REX_FORWARD` suites drive a private Rex server, a real forward tunnel, automatic enrollment and launcher requests. The [two-machine record](../HISTORY.md#phase-0-two-machine-acceptance) covers the removed static path, not the Rex transport.

### Launcher authority

The client channel also carries a bootstrap authority. It is **not** a task allocation scope or general command API. `launcher` is the last ordered worker capability; every Rex registration carries it with its pinned client. Hub and worker independently check the registered capability; runtime routes carry a trusted native boolean. Removing it requires controlled re-enrollment, not an RPC or catalog change.

`TaskClientRequest` / `TaskRelayFrame` carry exactly one of `scope` (existing managed task authority) or `launcher: {hubId}`. Generated types describe the alternatives; semantic adapters enforce exclusivity. Native pending correlations include authority as well as request ID and link generation. Changed authority, stale generations, missing approval and oversized requests refuse; reconnect does not replay. Launcher request bodies are limited to 128 KiB within the existing 1 MiB frames, eight shared client slots, 10-second client deadline and 15-second relay fence. No new listener, execution queue, scheduler or transcript store is introduced.

The dedicated `launcherResponse` handler accepts closed `launch_list`, `launch_create`, `launch_open`, `launch_inspect`, `launch_adopt` and `launch_task` requests. The inherited route supplies the machine; the request cannot choose one. It checks the explicit hub, canonical Pi ownership, `ChatDoc.kind === "task"`, assigned machine and coherent saved `AgentDoc.cwd`. Main, owned/child, incoherent and other-host chats refuse. Mutation guards are rechecked at serialized admission/allocation. List scans 25 conversations and filters that page; an empty page can still have a next cursor. Titles are presentation only, never identity or creation arguments.

Creation uses the existing atomic `createTask` contract with a separate `launcher:<machineId>:<UUID>` namespace. Historical task hashes/receipts are unchanged. Exact brief fields—including omitted versus empty—and original cwd/title values are acknowledged and checked against retained creation metadata. Creation starts no generation or MCP grants; existing grants are never reset by opening. `launch_open` delegates to the existing best-effort Rex admission path, with the approved worker socket/client and normal startup handshake. Its legacy port field is not a new remote HTTP endpoint. The launcher cannot supply target overrides, change bindings, log in or configure tools. Explicit `launch_task` attachment wraps a separately validated, correlated task command and reply; its allowlist includes parent-scoped read-only `subagent_view`, status/history/activity/progress/instruction status, model settings, Rex observations, input, stop and instruction import. It cannot start/register/open a Rex allocation, create/list/switch tasks, access the hub chat, change tool grants, or choose a worker. Status is redacted like allocation-bound task status. Canonical ownerless-task/machine/cwd guards run at ingress, serialized mutation admission and response release. Existing live-upgrade admission fences still apply; nested framing preserves size limits and command-specific errors/adaptive history paging. Attachments are another explicitly invoked use of approved launcher authority, never fabricated allocation-bound authority. The worker daemon remains an opaque native relay.

On an enrolled worker, `deck agent` (`agent-control-main.js` and the creation form) is the launcher client. It does not open a Harness or load a provider. It reads the worker's private connection metadata and contacts its existing Unix endpoint. `REX_BLOCK`, cwd and labels grant nothing. Permission is for the enrolled OS machine, not a per-human ACL; native tools retain their OS-user authority.

Private drafts preserve the complete create/open request before dispatch. An exact validated creation ACK clears only that draft, then a separately saved open request may be sent. Creation recovery is explicit and never automatically opens. An invalid/lost open reply leaves its draft; retrying an open draft is refused. Inspection is read-only; discarding only removes local uncertainty. Subsequent explicit opening may create another terminal/supersede its old scope: this does not make Rex creation race-free or eliminate orphan risk. Storage is under `launcher-drafts/<SHA256([hubId,machineId])>` in the normal client-state root, not in Pi history or ordinary hub backups.

Coverage includes exact Unicode/empty briefs, changed-byte conflicts, grant preservation, owner/cwd refusal and admission-time rechecks, private configuration/drafts, lost ACKs/restart recovery and native scope/generation correlation. The opt-in `rex-enrollment` suite sends launcher requests through a real forward tunnel. The [real-machine record](../HISTORY.md#phase-4-remote-launcher) covers the launcher client that ran over the removed static path.

### Commands

The root `commands` table in `contracts/wire.schema.json` holds every hub command once. Each row has these columns:

| Column | Meaning |
| --- | --- |
| `args`, `result` | The argument and result definitions |
| `failure` | The failure class that picks the client's guidance below |
| `hub` | `required` means the request must carry the expected `hubId` |
| `task` | Whether a Rex task client may send it: `never`, `started` (after its startup was observed), or `any` |
| `attachment` | Whether a launcher attachment may send it |
| `subagent` | Whether `subagent_view` may read it for a child |
| `scope` | The argument naming the one chat a task or attachment may reach |

The generator derives `HubCommand` and `SubagentViewOperation` from the table and fails if either is written by hand. For TypeScript it emits `commands`, `CommandArgs`, `CommandResult`, `HubRequest` and `validHubRequest`. For Zig it emits `HubRequest`, `command_info`, `parseHubRequest` and `validCommandResult`. Rules the schema cannot state live in one module per language: `runtime/src/command-semantics.ts` (`refine`, `correlate` and `permitted`) and `src/command_semantics.zig` (`refine`). Both list every command, so a new row does not compile until its rules exist. `npm run check` fails on a handwritten list of command names anywhere else.

Every boundary parses a request once: the hub's HTTP ingress, the private IPC, the worker link and launcher attachments. Parsing checks and never copies, so durable request hashes see the caller's exact fields. Clients use one typed `call(send, command, args, hubId)` over HTTP, the worker socket or the launcher. It returns the command's result type after checking the reply on receipt.

Model settings and public Rex operations require an explicit expected hub ID. Startup registration has its own exact allocation/block checks. `serve --stdio --mock` exposes the framed bridge for development, without an HTTP listener. It is not line-oriented JSON.

### IDs and failure policy

Transport IDs are not durable request IDs. Pi conversation, submission, task, and ordinary native-operation IDs use canonical positive decimal strings within JavaScript's safe-integer range. History entry IDs remain numbers; cursors are strings. `after:"0"` is the history start sentinel.

Fresh native Rex inspect/resolve IDs use the high half of unsigned 64-bit values. Progress IDs are `progress:TARGET`. Cancellation uses eight-byte big-endian numeric records in approved namespaces. Reject zero, leading zeros, unsafe gaps, and overflow where the contract forbids them.

Failure guidance follows the command's failure class. It always preserves drafts and forbids automatic mutation retry:

| Failure | Next action |
| --- | --- |
| Local validation before send | Fix the request; only this path proves it was not sent |
| `read` | Retry the read; retain the cursor |
| `read_paged` with a remote `too_large` | Reduce the page at the same cursor, down to one entry |
| `saved` | Explicitly retry original bytes, or review a conflict or settings change |
| `terminal` | Inspect the attempt and terminal before a new explicit attempt |
| `login`, `login_answer` | Observe the existing interaction; do not replay an unconfirmed answer |
| `explicit` | Observe state; any new action must be explicit |
| A launcher error, outside the table | Inspect the outcome; do not infer rollback or non-execution |

Malformed, duplicate, unsolicited, miscorrelated, or lost native replies permanently fence the adapter: reject issued work as uncertain and refuse new calls. Late replies cannot restore success. There is no automatic reconnect/resend. A malformed private command reply, or one for another request, also stops the out-of-sync bridge. The hub forwards a well-formed reply byte for byte, and the client checks that it answers its request.

## Admission and drafts

Pi 1.4.0 has no public transaction-bound `submit(tx, draft)`. Deck first commits an immutable capture reservation, then submits with the same durable request ID. A reservation is not an ACK. An explicit retry repairs the gap or retrieves the existing Pi submission. Changed arguments conflict.

Version-3 captures use `semantics:"observed-at-reservation"`. They record model/thinking, agent and worker cwd, selected extensions/tools, instruction hash, native-tool mode and startup implementation identity, which also pins the Pi packages. A retry repairs only a reservation with the identical capture; anything else refuses as `settings_changed`. They do not freeze a prompt, provider behavior, tool code during execution, or workspace files.

An unadmitted reservation with changed observed settings returns `settings_changed`. Restore the original choices or explicitly discard the local draft and start a new request. Already admitted requests keep their original receipt, even after settings or authentication changes. Version-2 and older captures retain their original bytes and weaker checks.

Task creation commits its conversation and receipt together. Instruction import commits an administrative task and request receipt together. These differ from input's reservation/submit gap.

`DraftStore` saves input, task, and instruction requests before sending. It uses private temporary files, fsync, and exclusive hard-link publication. Existing IDs must have identical validated payloads. Save failure prevents initial send and retry. Only a validated command ACK plus successful local cleanup clears the active draft.

Default client state is `~/.local/share/deck/client` on macOS and Linux. `DECK_CLIENT_STATE_DIRECTORY` selects an absolute alternate root. Drafts use `drafts/<SHA-256 of hubId>/<request UUID>.json`, 0700 directories, and 0600 files. Records are bounded to 1 MiB; discovery permits at most 1,000 records.

Drafts are plaintext request data, not an execution queue. Reconnect never sends them. Multiple clients can retry the same identity but share local discard effects. Corrupt or insecure records fail closed; do not edit IDs to repair them. A legacy draft rejected by new validation stays byte-identical and unsent. A draft that never reached disk is lost if the client dies.
