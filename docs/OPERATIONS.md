# Operations

These procedures cover a running Deck: state paths, remote task startup, MCP setup, upgrades and backups. The [README](../README.md) covers installation and first run. The [developer guide](reference/storage.md#recovery-and-backup) has the implementation details.

## Data, config, and manual migration

Deck uses the same defaults on Linux and macOS, on **each machine**:

| Path | What belongs there |
| --- | --- |
| `~/.local/share/deck/hubs/default/` | The hub's machine identity (`config.json`), Pi database, credentials, registrations and local operation receipts. Agents have separate chat IDs in this one store, not a database per agent. |
| `~/.local/share/deck/client/` | Client-side drafts, startup records, managed hub sessions and automatic workers. Drafts/worker records are scoped by their hub and/or machine identity. |
| `~/.config/deck/hubs/default/.env` | Optional private 1Password references for `serve`; never loaded by a task worker. |
| `~/.config/deck/skills/` | One library for this OS user, shared by agents **on this machine**. No cross-machine sync. |

For managed clients, `--directory DIR` uses `DIR/client`; without it, `DECK_CLIENT_STATE_DIRECTORY` can point to an absolute client root. Hub state still accepts `--directory DIR`. Neither override relocates the user's skills. MCP profile/catalog paths remain explicit too: keep hub profiles in a private directory under `~/.config/deck/` and pass their paths as before. Machine identity files and receipts are operational data, not editable profile templates.

**Existing installation? Migrate before starting the new build.** Deck does not search old paths, move files, rewrite pins, or import skills automatically. If the new hub directory is empty, `deck serve` can initialize a *different* hub.

1. With the original build, [stop and drain work](#stop-upgrade-and-back-up), resolve saved requests and detach clients. Identify the old hub directory (`$XDG_STATE_HOME/deck` or `~/.local/state/deck` on Linux; `~/Library/Application Support/deck` on macOS), or your explicit `--directory`.
2. Back up the stopped hub: `deck backup --directory "$old" --output "$backup"`, using your actual paths and a **new**, private backup destination. Add `--include-credentials` if you need stored OAuth credentials. Create the parent `~/.local/share/deck/hubs/` and run `deck restore --from "$backup" --directory "$HOME/.local/share/deck/hubs/default"` into a **nonexistent** destination. Verify the original machine/hub IDs before admitting work; never serve both copies. Alternatively keep passing `--directory "$old"`.
3. Client data is **not** in that backup. If you have managed Rex forms, sessions or worker records, keep the **whole original client root**, including drafts, in place: these records can pin absolute draft roots, executables and sockets. Keep the original `--directory`, or omit it and set `DECK_CLIENT_STATE_DIRECTORY` to the absolute original client root until the allocations/registrations are retired. Otherwise, with clients stopped and no destination collision, move the private `drafts` and `launcher-drafts` directories intact from the old client root to `~/.local/share/deck/client/`. Do not edit pins, run two copies of a worker, or drop receipts to make an upgrade succeed.
4. On the hub, move an existing `~/.config/deck/.env` to `~/.config/deck/hubs/default/.env` **before** real `serve`. Use private directories (0700) and a private file (0600); don't overwrite another hub's references. Move/copy any skills you choose to install into the shared skills directory on the machine where they should be used.

## Automatic task startup

Install Deck and run a compatible Rex CLI/server on the invoking machine. A remote coordinator also needs Rex API 14+ and a running `deck serve`. Rex revision N supports APIs 0 through N, so Deck uses minimum-version checks: API 8+ for terminal allocation/inspection and API 14+ for automatic startup/forwarding, including API 16. Required response fields and identity checks still apply. Deck does not install/upgrade Rex or start the hub for you.

```sh
# Coordinator (real runs require configured model authentication):
deck serve
deck hub                       # launch/reuse the hub's Rex TUI; exit the launcher
deck hub --here                # alternatively, use this terminal

# Execution machine, from the project directory:
cd /absolute/project
deck agent                    # local hub by default
deck agent --here             # creation form and new task in this terminal
# Or explicitly select an authenticated Rex host for the coordinator:
deck agent --hub https://your-hub-rex.example
# Equivalent persistent selection:
export DECK_HUB_REX_HOST=https://your-hub-rex.example
deck agent
deck agent --local             # ignore DECK_HUB_REX_HOST
```

Selection is `--hub` → `DECK_HUB_REX_HOST` → local. Only authenticated host/account equality permits recognizing a remote spelling as this same host; an unavailable/different remote **never falls back** to a local hub. Rex host access authenticates the forwarding boundary, not knowledge of a URL. There is no direct remote HTTP/Tailscale-socket fallback.

The worker, task terminal and cwd stay on the **invoking machine**. Remote startup registers and reuses a compatible detached native worker automatically. It has receipts and private connection metadata, not inference, a provider store or a Pi database. Closing the launcher/TUI does not stop the worker or task. After a client update, `deck agent --hub ...` can negotiate a **live worker upgrade using the installed local package**. When both hub and worker support handoff protocol 1, it pauses admission only for that worker, checks all its canonical work, drains native jobs without cancelling them, and replaces the daemon while retaining its actual writer lock. The hub and other workers stay running. It downloads nothing and never treats the hub's executable hash as a Mac/Linux compatibility test. Busy work, unclaimed forms, unsupported peers or unsafe packages defer the upgrade rather than forcing replacement. See [worker upgrades](#upgrade-an-automatic-worker).

Identity conflicts, unconfirmed session creation, missing/changed packages and unsupported wrappers still refuse. Automatic enrollment has eight pinned worker slots; it is not automatic worker migration/retirement. Automatic enrollment advertises files/bash/Rex/launcher, not MCP: workers do not host MCP servers.

The form shows the cwd and requires a nonblank **Problem** (2,048 UTF-8 bytes maximum). **Description** is optional (8,192 bytes); omitted and explicitly empty are distinct. Enter moves between fields/buttons; Shift-Enter or Insert-mode Ctrl-J inserts a newline. Ctrl-E toggles description presence. Choose **Create & open** (**Create & attach here** with `--here`), or press Ctrl-S, to create the task and open its chat. Paste is literal. Problem and description are saved exactly as the task brief; the display title is derived separately. Neither field is sent as a user message or saved as an input draft.

Without `--here`, after durable creation acknowledgement, Deck verifies/adopts this exact Rex block and process, transitions into the task TUI **in the same terminal**, verifies allocation startup, and opens an **empty chat**. The agent waits until you explicitly send a message. Creation and allocation receipts do not imply input admission or generation.

```sh
# Use the same connection options for all of these:
deck agent --list
deck agent --resume wintermute
deck agent --resume wintermute --here  # use this terminal; keep the saved workspace
deck agent --drafts
deck agent --recover STARTUP_UUID --confirm
deck agent --discard REQUEST_UUID --confirm
```

For a new or existing remote task in the current terminal:

```sh
deck agent --hub https://YOUR-HUB --here                    # create, then attach
deck agent --hub https://YOUR-HUB --resume wintermute --here
```

`--here` requires an interactive terminal. Without `--resume`, it opens the creation form here, saves a new task only when you confirm, then opens its empty task TUI in the same process. The brief is not submitted as input. With `--resume NAME`, it resolves the name on the selected worker and loads existing history. The saved task workspace is unchanged, even when you resume from another directory.

- **Inside Rex:** Deck verifies the full session/block IDs, local server and host identity, and the actual foreground Deck process/terminal. It registers **that block and client** as this task's allocation—without opening, moving or replacing any terminal. `:new-child PROBLEM` can then open a separate child allocation in the same session, preserving the parent's prompt and selection.
- **macOS login terminals:** the exact Rex root may be the system `/usr/bin/login` running with effective/saved UID 0 and your real UID. Deck verifies it from kernel evidence; the Deck client, foreground process and intermediate ancestors must still belong to you. This is not permission to adopt arbitrary privileged processes.
- **Outside Rex:** it remains allocation-free. Local use needs no Rex installation; remote selection still needs Rex for authenticated worker transport. Missing one Rex identity, malformed IDs or an unverifiable current terminal is a refusal, not an outside-Rex fallback.
- **Force an attachment:** If a prior Rex allocation prevents registration, use `deck agent --resume NAME --here --force` with the same hub options. This opens a fresh client for the saved task without registering the current block or closing the old client. Text you never sent stays in the old terminal; saved drafts, history and running work are not discarded or replayed.
- **Conflicts and uncertainty:** registration refuses any previous allocation attempt for this task and any retained claim on the block, including legacy allocations. It never silently takes over or replaces an allocation. A lost registration ACK is not retried automatically; `--drafts` identifies the retained registration, and `--recover ID --confirm` reads its status without re-adopting. Inspect/reconcile uncertain allocations before an explicit open. Discard removes local recovery intent only, not the allocation or its block reservation.

Update the hub, invoking client and native worker together using the normal drained upgrade procedure before using Rex registration. Remote traffic uses the selected worker's private relay, never a local-hub fallback. Existing worker executable pins stay unchanged; `--here` uses the installed renderer, and unsupported/offline peers refuse rather than silently opening elsewhere. Detach never stops agent work. Ordinary creation/resume without `--here` retains managed Rex behavior. Cancelling an untouched form creates no task. Uncertain **creation** still retains its original draft for explicit **Retry**, creation recovery, or discard—registration recovery never repeats creation.

Startup refusals include `deck: native startup reason: CODE` to distinguish the underlying failure without printing credentials or response bodies. The macOS login-root fix requires the updated native client and worker; it does not repair an unavailable worker relay or change existing pins.

Names resolve to authoritative IDs among this worker's independent tasks. Resume reuses a running client or opens after definite exit; it creates no task and replays no initial input. Unconfirmed allocation/opening refuses instead of blindly creating another terminal. Recovery retrieves the original creation and its saved brief without opening a terminal or submitting input. If the original form remains open, choose **Retry** there; otherwise resume the task and send a message when ready. Discard only removes local recovery intent/drafts; it does not cancel/delete a task, stop a worker or kill a possible Rex session. Inspect ambiguous terminal creation before discarding its fence.

`--directory STATE` selects local client/worker storage; without it, `DECK_CLIENT_STATE_DIRECTORY` can override the default client root. `--port` selects the coordinator's loopback port (default 52800), not a public listener. Advanced `--rex ABSOLUTE_PATH` / `--server unix:///absolute/socket` select the invoking machine's Rex. Direct `deck agent --tui` and `--task` retain their separate behavior.

## Open a task in Rex

Start Rex yourself. In the hub TUI, select an independent task with `:select CHAT_ID`, then use `:rex open`.

First open finds `rex` on the assigned execution host's PATH and discovers its running local Unix server. It does not use the client's PATH or autostart Rex. Later opens reuse the saved target; they do not migrate it.

Open and reopen have the same behavior. A running client is reused. An exited or missing client gets a new window. A missing session gets a new session. A failed inspection is not proof that an object is missing. Opening does not focus the Rex GUI.

**Rex creation is best-effort.** A lost reply or concurrent request can leave duplicate or orphaned terminals. Inspect the attempt and Rex before explicitly trying again. Cleanup is manual. No automatic retry submits model input or repeats a native operation.

Rex allocation supports independent task chats, not main or owned children. Before enabling input, the client verifies its hub, chat, initial history, and allocation-bound native terminal ID. A failed or lost startup reply disables the client; it does not trigger a retry or submit input. A direct `deck agent --tui --task CHAT_ID` launch inspects read-only.

From the TUI, use `:rex` for allocation status and `i` for a fresh presence sample. These are separate from agent activity. Use `o` or `:rex open` for an explicit open/reopen. Reads do not create terminals. The panel does not poll continuously; `s` and `i` refresh it.

## Native stdio MCP

Deck exposes explicitly approved MCP tools through the existing hub-owned Pi runtime. Zig supervises one isolated stdio server process per invocation/probe, on the hub. Workers do not host MCP servers. **No tools are granted by default.** Ordinary independent tasks start without grants; captured and managed children inherit the parent's selection. Configuration/grant controls are currently an advanced **trusted-local hub API workflow**, not a TUI picker or model tool. Task-scoped clients cannot use them.

The supported protocol is **MCP 2025-06-18**, with a strict bounded JSON Schema subset and text/structured tool results. No Pi coding-agent plugins, automatic `.pi` discovery, package installation, HTTP transport or OAuth are provided. Server programs and any Node/Python dependencies are separately installed.

### Configure and review a host

Use a private, owner-only regular file (for example, mode `0600`); do not use a symlink. This illustrative profile needs **real host IDs, paths, hashes and server schemas** before use:

```json
{
  "version": 1,
  "machineId": "<32-hex host machine ID>",
  "profiles": [{
    "id": "workspace",
    "executable": "/absolute/installed/server",
    "sha256": "<64-hex SHA-256 of executable bytes>",
    "argv": ["--stdio"],
    "cwd": "$TASK",
    "files": [],
    "env": [],
    "tools": [{
      "name": "read",
      "description": "Approved workspace read tool",
      "inputSchema": "{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}"
    }]
  }]
}
```

Copy the exact approved input/output schemas into JSON **strings**; include `outputSchema` when the server declares it. Discovery must match them structurally and cannot add tools. Pin script/dependency files with `files: [{"path":"/absolute/file","sha256":"<hash>"}]`. Use immutable installed paths: digest checks are not race-free protection against someone replacing paths during launch, and cwd is not a sandbox.

The environment starts empty. Add only explicitly required entries, either `{"name":"SERVICE_TOKEN","file":"/private/token","sha256":"<hash>"}` or a literal `{"name":"LANG","value":"C.UTF-8"}`. Secret files must be private, UTF-8, NUL-free and at most 4 KiB; their **exact bytes**, including a trailing newline, are passed through. No shell/secret-command expansion occurs. Loader/injection variables, `DECK_*`, `PI_*` and `OPENAI_API_KEY` are refused. Keep secrets out of public descriptions/schemas. A server has your OS-user authority and can return its supplied secret as tool data; MCP is **not a secret-removal boundary**.

```sh
# Export does not launch the server. Probe initializes/lists only: no tools/call.
# Startup itself may have effects, even during a probe.
umask 077
deck mcp export --config /private/host-profiles.json > /private/catalog.json
deck mcp probe --config /private/host-profiles.json --profile workspace --workspace /absolute/work

# Controlled startup only; do not replace a live hub implicitly.
deck serve --directory /private/hub-state \
  --mcp /private/host-profiles.json --mcp-catalog /private/catalog.json
```

`$TASK` means the saved task cwd on the hub. An absolute profile cwd is fixed and never adopts the caller's cwd. A task on the hub can receive both kinds; a task on a worker can receive only **fixed-cwd hub services**.

Combine reviewed exports into one hub catalog (`{"version":1,"profiles":[...]}`), preserving exported profile rows unchanged. The catalog is private and at most 256 KiB. The hub refuses a catalog profile for any other machine. Its profiles also need `--mcp`. These flags do not enroll or reconnect workers.

### Grant a conversation explicit profiles

Use the existing loopback `POST /v1/command` API. First read `status` to verify the intended `hubId` and chat ID. All three MCP commands require that explicit hub identity:

```json
{"version":1,"id":"catalog-1","hubId":"<hub ID>","command":"mcp_catalog","args":{}}
```

```json
{"version":1,"id":"grants-1","hubId":"<hub ID>","command":"tool_profiles","args":{"chatId":"<chat ID>"}}
```

```json
{"version":1,"id":"grant-1","hubId":"<hub ID>","command":"set_tool_profiles","args":{"chatId":"<chat ID>","expectedRevision":0,"profiles":[{"machineId":"<host ID>","profileId":"workspace","revision":"<exported revision>"}]}}
```

Send each JSON object as a separate request, for example `curl --fail-with-body -sS -H 'Content-Type: application/json' --data-binary @request.json http://127.0.0.1:52800/v1/command`. Check the response's `ok` and exact result, not just HTTP status. Use the **observed** grant revision, not an assumed zero. At most eight profiles / 64 MCP tools may be granted to a conversation. Only independent idle/drained chats can change grants. An empty profile array revokes the selection. After an uncertain grant ACK, observe `tool_profiles` before deciding on a new change; never automatically resend the mutation.

Configuration/catalog changes require a controlled drained restart and explicit review/regrant of changed revisions. Schema drift or `tools/list_changed` creates a persistent revision fence; do not delete it to force a retry. Review the server/configuration, update its schemas/pins (or the optional `approval` label for an explicitly reviewed new revision), export again, and select that revision. Missing/withdrawn revisions expose no replacement tools. Reconnect and TUI detach/reopen do not refresh grants or change credentials.

Native acceptance is retained **before launch**. An identical invocation recovers its original result, or reports accepted-without-result as uncertain; it is never repeated to fill a missing result. Changed request bytes conflict. Tool errors and JSON-RPC errors are distinct, and neither proves rollback. Results are untrusted data retained in hub history. Backups include local MCP receipts/stale fences but **not** external profile/catalog files, server dependencies or host-local secret files. See the [implementation contract](reference/mcp.md#stdio-implementation-contract-phases-23).

## Stop, upgrade, and back up

**Detach is not stop. A stop acknowledgement is not completed cancellation.** File operations already issued must finish. Shell cancellation cannot undo files or network effects, and deliberately escaped processes can survive.

Before an upgrade:

1. Keep the previous immutable build and a secure way to restore provider access.
2. Finish or explicitly stop work across **all** chats, including queued, parked, background, and owned-child work. Inspect global status, not only the selected-chat indicator.
3. Wait for outstanding work to settle. Stop the hub and wait for the actual writer lock to be released.
4. Back up the offline state. Start the new build and reopen clients.

Changed code cannot **resume** unfinished work. To keep it, use the original build and mode to drain it. Never delete `writer.lock` or edit stored identities: a surviving Pi child can still hold the lock after the supervisor exits.

```sh
deck backup --directory /path/to/state --output /path/to/new-backup
deck restore --from /path/to/new-backup --directory /path/to/new-state
```

Destination paths must not exist; their parents must exist. These commands do not stop or resume work. Backup includes Pi state, config, published native receipts and the hub's automatic-worker registration pins (`rex-workers.json`). It excludes the workspace, runtime, client drafts/startup metadata, detached/remote worker state and Rex objects. Keep worker configuration/receipts and client recovery files separately; the hub archive cannot replace them. Stored credentials are excluded unless you add `--include-credentials`; environment-only keys are never copied.

Restore keeps identities and workspace bindings. Do not run source and restored copies as separate hubs. An old backup can forget later effects without undoing them. Reconcile that difference before serving or retrying drafts. See [recovery and backup details](reference/storage.md#recovery-and-backup).

### Start without draining: `deck serve --force`

If you want to **lose all unfinished work**, stop the old hub, wait for its writer lock to be released, and take an offline backup. Then run `deck serve --force` once, with your usual `--directory` and provider options. The hub state directory must be owner-only (normally `0700`). You do not need the original build or an online worker. Do **not** leave `--force` in a service restart command: it discards work even when the build matches.

- All chats are included, even owned children, background tasks, parked runs and queued writes. Tasks become terminal; queued/placed submissions become unanswered. Queued input and live generation/tool previews are discarded. Chat history, already-placed input, request IDs, bindings, credentials and native receipts stay intact. Nothing is resubmitted.
- The hub releases its saved worker-upgrade admission and routing locks. It keeps the current approved worker pins and enough evidence to recognize a delayed upgrade reply. No worker contact or drain is needed for the **start**. This does not steal an OS lock, stop a worker, erase a client draft or undo a shell, file, MCP or Rex effect. An already-issued operation may still be running. Check the assigned machine before issuing replacement work.
- Discard happens **before** ordinary startup. If a later step fails (for example, missing credentials or an occupied port), the discard is still committed. Fix the startup error and normally retry **without** `--force`. If worker-lock publication itself failed, keep the hub stopped and retry the explicit force-start before admitting new work.

## Upgrade an automatic worker

### Normal live upgrade

Install the desired Deck package locally, then run your usual `deck agent --hub ...` command. No separate upgrade command is needed when both services support handoff protocol 1. The hub approves compatible local replacement, not an arbitrary download. There is no general release-version comparison; a known predecessor client cannot automatically roll the worker back.

Finish or explicitly discard unclaimed task-creation forms first. `--drafts`, `--discard`, `--recover`, and `--resume` remain available through the verified pinned client; `--list` can use that client after a definite upgrade deferral. An unconfirmed transition is never bypassed. If the worker has unfinished tasks or queued/placed input, upgrade is deferred without cancelling that work. Once prepared, the daemon owns the durable transition even if the foreground CLI disconnects: native jobs must finish before its process is replaced. Machine identity, transport session, receipts (including uncertain results), task bindings and existing terminal allocations stay intact. Existing terminals keep their original UI/package; new terminals use the replacement. Keep predecessor packages available (at most eight distinct predecessor paths).

If contact reports **upgrade unconfirmed**, retry with the same installed package. Do not delete `live-handoff.json`, remove locks, reset pins or resubmit effects. A failed maintenance IPC channel stays fenced until the same hub build is restarted through normal operator recovery. This does not upgrade the hub or Rex, migrate receipt formats, or authorize unattended package installation. Real macOS/HTTPS two-machine acceptance of live handoff remains outstanding.

### Offline transition

`deck worker upgrade` provides a **checked offline transition**, not the live protocol above. It supports automatic files/bash/Rex/launcher workers. Use it for explicitly offline administration. It refuses unresolved live handoffs.

1. Finish or cancel unsubmitted task-creation forms, drain **all hub work**, stop the hub and affected worker through their actual service/process owners, and back up both recovery domains. This transition does not migrate unclaimed form/bootstrap intents. Do not signal a PID merely because it appears in connection metadata. Keep both services stopped throughout the following steps; the commands acquire the actual local writer lock but do not remotely stop or lease either service.
2. On the worker, use the **new Deck package** to prepare a private plan:
   ```sh
   deck worker upgrade prepare --directory /absolute/worker-state \
     --output /private/transfer/plan.json
   ```
   This is the existing `client/workers/<scope-hash>` directory containing `config.json`, `rex-connection.json` and `operations`, **not** the hub state or the client root. Nothing is initialized or reset. The replacement executable must be canonical and not group/other-writable.
3. Copy the plan through your trusted channel to the hub. With the new Deck package installed there, approve it while the hub is offline:
   ```sh
   deck worker upgrade approve --directory /absolute/hub-state \
     --from /private/transfer/plan.json --output /private/transfer/approval.json --confirm
   ```
   Approval checks canonical hub identity and **all** pending tasks/submissions through a disposable SQLite snapshot. It does not open a Harness, migrate the original Pi store, or resume anything. It commits the exact new registration before publishing the approval.
4. Copy the approval back and apply using the **same replacement package** that prepared the plan:
   ```sh
   deck worker upgrade apply --directory /absolute/worker-state \
     --from /private/transfer/approval.json --confirm
   ```
   Apply rechecks identity, original connection metadata and exact receipt inventory. Only the implementation/client pins change; machine ID, hub/account/port, transport session, socket and receipts remain. Accepted-without-result receipts stay uncertain.
5. After successful apply, restart the hub with the upgraded package, then run your usual `deck agent --hub ... --list` on the worker (or restart its service with the approved client). New task forms use the new client. Existing allocated terminals retain their original scope and UI; keep their original packages available.

Transfer directories must already exist, be canonical and owner-only (`0700`); artifacts are private (`0600`) and must remain outside service state. They contain private connection metadata, not a remote attestation or permission to skip an operator's review. No package downloads, Rex installation, process kills, automatic rollback, receipt edits or effect replay occur.

After a lost acknowledgement or partial failure, keep services stopped and retry the **same plan/approval**. Hub approval and worker apply are individually durable/idempotent, not a distributed atomic transaction. Do not delete metadata to “start over.” Changes since preparation, an uncertain session, unfinished hub work, unsupported formats or more than eight distinct predecessor client paths refuse. Old hub binaries may reject the new registration metadata: restart the upgraded hub, not an uncoordinated rollback. The offline artifacts remain separate from the live protocol; neither path silently rolls back a partially committed transition.

## Retire a static Tailscale worker

`deck serve --workers`, `deck-worker init|identity|run` and `deck agent --launch-from` are gone; Rex enrollment through `deck agent --hub ...` is the only remote worker path. First check the old worker directory's `operations/` for receipts with a null result (accepted, outcome uncertain) and reconcile those effects by hand. Then delete that directory (`worker.json`, `writer.lock`, `operations/`, `client.sock`) and the hub's private `registry.json`. Nothing reads them now.
