# Storage, receipts and recovery

## Native effects

### Tools and limits

| Tool | Contract |
| --- | --- |
| `read {path}` | Regular UTF-8 file, at most 128 KiB; no binary/image or paging support |
| `write {path,content}` | Create/replace a regular UTF-8 file, at most 128 KiB; parent must exist |
| `edit {path,oldText,newText}` | One nonempty exact match; reject zero/multiple matches; result at most 128 KiB |
| `bash {command,timeout?}` | Nonempty NUL-free command; integer timeout 1–300 seconds, default 60 |

Cwd must be absolute. Paths and cwd are limited to 4,096 UTF-8 bytes with no NUL. Relative paths, absolute paths, `..`, and ordinary symlinks follow OS rules. These are not confinement checks. No production environment RPC or Pi hub-local filesystem fallback exists.

File work uses one native worker thread. Bash and Rex processes share bounded native process capacity; at most four process slots are available. There are 16 ordinary pending effect/result slots, two additional MCP result slots and up to four ephemeral progress-read slots, all sharing an aggregate cap of 20 outstanding requests. Keep cancellation independent of full command/result pipes.

### Receipts and cancellation

Pi saves tool intent before native dispatch. The worker verifies the saved machine and validates the operation before accepting it. Receipt files live at `worker/operations/<operation-id>.json` under state. Acceptance is synced before effects; the final result is then retained. Hash the exact original request bytes.

- Matching completed duplicates return the original result without execution.
- Changed bytes under the same ID conflict.
- Acceptance without a final result means `effect_uncertain`.
- Corrupt or contradictory receipts do not become success or absence. Do not rewrite them to repair execution.

Files and receipts cannot form one atomic transaction. Writes may be partial on failure, and a crash can occur after mutation but before result persistence. These rules do not provide exactly-once effects, power-loss guarantees, or protection from concurrent external edits. Keep the Pi store and native journal together; do not reset one while reusing the other.

Issued file operations drain rather than interrupt. File/bash tools use Pi's non-replay-safe policy, so recovery does not automatically repeat interrupted effects. Explicit duplicate native requests may retrieve retained results; that is not permission to issue a new mutation ID.

Bash runs `bash --noprofile --norc -c` with `/dev/null` stdin and a new POSIX process group. Output drains continuously into a 64 KiB combined tail. Nonzero exit is an error. Truncation and lossy UTF-8 are marked. There is no full-output artifact or strict cross-stream ordering guarantee.

The shell omits `OPENAI_API_KEY` and `BASH_ENV` from its inherited environment, but can still read user-accessible secrets. This is not credential isolation. Cancellation sends TERM to the group, then KILL after 250 ms if needed. Leader exit also cleans up ordinary background group members. New sessions, service-manager children, kernel stalls, and hard supervisor death are outside a complete cleanup guarantee.

Native schemas also bound Rex plans/queries to 16 KiB and receipt lookup to a 256 KiB query with at most 128 KiB of original request bytes. Validate operation-specific fields, exact reply identity, and payload kind. A decoding superset does not permit mixed-operation arguments.

## Recovery and backup

### State layout

The default hub root is `~/.local/share/deck/hubs/default` on both platforms. `--directory` overrides it. Identity and Pi state share this recovery domain. User-edited hub secret references live separately at `~/.config/deck/hubs/default/.env`. See [data layout and manual migration](../OPERATIONS.md#data-config-and-manual-migration); there is no legacy path lookup.

```text
config.json                    persistent machine identity
session.sqlite                 Pi conversations and Deck documents
writer.lock                    shared native/writer exclusion
auth.json                      optional private OAuth credentials
worker/operations/*.json       native acceptance/result receipts
```

Directories are private. `init` validates existing identities and refuses unsupported versions rather than resetting them. Lock filenames can remain after exit; only OS lock ownership decides whether another writer may start.

### Implementation gate

Before `Harness.open` can normalize or resume work, Deck checks `deck.implementation` under the writer lock. The SHA-256 covers production runtime/dependency contents, Node bytes/version/platform, native executable, entry script, auth mode, and native-tool mode. It excludes Deck tests, install paths, mtimes, credentials, and workspace files. Declared dependency traversal is bounded to 1,000 packages, 20,000 files, and 512 MiB.

Only the runtime computes the digest, once per start. A checkout hashes every byte, which takes about 450 ms. An installed package reads the digest from its build record instead:

- The Nix build runs the same fingerprint over the installed package. It writes the digest for each provider mode, and the realpaths of the root, Node, native binary and entry it covered, to `share/deck/implementation.json`. The build fails if any hashed directory is outside `/nix/store`.
- The package test fails the build when the record disagrees with the digest that the installed hub computes. The `package-record` check repeats the test on the registered store path, where the hub must read the record.
- At startup the runtime uses a recorded digest only when the root, Node, native binary, entry and record all resolve into `/nix/store`, and the record names exactly those paths. Every path component from the store entry down must also be read-only and owned by another user.
- Otherwise the runtime hashes. A single-user store, a hub run as root and a package that is still being built all hash. A missing or malformed record also hashes rather than refuses, because a hash is always a complete proof.
- The runtime prints `deck: implementation from the build record` or `deck: implementation hashed` when it starts.

The record relies on one Nix store invariant. A registered store path never changes. Root can break that invariant, and so can a process that mounts over `/nix/store`, for example in a user namespace. Either one can also edit a checkout, so the gate guards against accidental drift, not against the operator.

Matching identity may resume. Changed or unversioned implementations refuse if canonical unfinished tasks or queued/placed submissions exist anywhere in the store. Parked, background, and owned-child work count. Refusal does not open the Harness or consume restart retries. An idle store can adopt a new stamp. Unknown/malformed stamp formats refuse even when idle.

Keep the original immutable build GC-rooted, for example by linking its exact store path with `nix-store --add-root /path/to/retained-build --realise /nix/store/ORIGINAL-DECK-PACKAGE`. Record the state directory and original mode. Do not upgrade based on a selected-chat activity sample. If refused, use the original build to finish the work or explicitly abandon it with `deck serve --force`. There is no force-**resume** or general repair command.

On force-start the native supervisor holds the actual writer lock across offline Pi maintenance, registry publication and normal startup. `force-start-main` inherits that same descriptor, checks the database and hub/registry identity and recognized stamp, and never opens a Harness. One public Pi `Storage.commit` terminalizes the entire unfinished graph (including waiting/sleeping/background tasks), retires its task-scoped documents, settles queued/placed input and writes as unanswered, and clears the live run and inbox. A `completing` task keeps its already-decided outcome. Completed records, request IDs, placed entries and conversation history are not removed. No old task/abort handler, tool, or provider runs to perform the discard. The unmodified startup checks still run afterwards.

Only after that commit does native atomically publish active `rex-workers.json` handoffs as `free_old` (preparation released, original pins) or `free_new` (commit released, approved new pins). Neither representation grows the 64 KiB registry. These exact-plan receipts do not restore a route, admission or upgrade lock; they do not grant a new client, mark an offline worker ready, or clear a worker's own journal or OS lock. A delayed protocol-1 commit against a released preparation must acquire a **fresh** Pi/transport preparation before changing pins; a released committed plan can acknowledge pins already published. A new successful transition supersedes the released receipt. A crash between the Pi and registry commits leaves conservative worker locks, never discarded custody with the old work still runnable. Older builds may refuse registries with released receipts; keep a pre-discard offline backup.

The gate is not code attestation, a workspace snapshot, or protection from editing checkout code during execution. It opens Pi's storage adapter before checking; a future adapter could perform schema changes on open. Pi upgrades still need tested migration/downgrade policy and backups.

### Offline backup and restore

Both commands hold the shared writer lock and never open the Pi Harness, resume tasks, or replay effects. A live or surviving writer blocks them. Arrange a secure authenticated restart before stopping a hub whose key exists only in process memory.

Backup format 1 contains `manifest.json` and a `files/` tree. It includes config, a standalone SQLite snapshot, published native receipts, optional private `rex-workers.json` automatic registration pins (at most 64 KiB), and optional stored credentials. SQLite's backup API incorporates committed WAL without rewriting the source. The synced manifest records path, size, and SHA-256 and is published last by exclusive hard link.

Exclude locks, WAL/SHM sidecars, unpublished temporaries (including the native atomic-write `.32-hex.tmp` files), and known logs. The owned/private `client` directory is excluded without traversal: its drafts, startup records and detached-worker states are independent recovery domains. Refuse unknown state files instead of silently omitting possible authoritative data. Workspace files, runtime packages, client drafts, ambient/1Password credentials and reference mappings, and Rex objects are outside the backup.

Bounds are 10,000 included files, 512 MiB payload, and a 2 MiB manifest. Roots must be private and user-owned. Read paths must be allowed regular files/directories, not symlinks or devices. New files/directories use 0600/0700. Reject source/destination overlap and existing outputs. Trusted parents must already exist. Hard-link support is required.

Restore creates a new private destination, locks it, and writes `.restore-incomplete`. It validates paths, duplicates, versions, sizes, hashes, and database integrity before publishing config last and removing the marker. On failure, keep the partial directory offline and restore to another new destination. Do not run old `init` on partial restores; older binaries do not understand the marker.

Before serving a restored image:

1. Keep one recovery copy. Identities and bindings are unchanged; do not run divergent clones as separate hubs.
2. Use the required original implementation for unfinished work. Restore does not bypass the startup gate.
3. Reconcile effects performed after the backup. Rollback forgets later receipts and submissions but cannot undo files, processes, model calls, or charges.
4. Inspect client drafts separately before retry. They are outside the backup but still refer to the restored hub identity.
5. Restore provider access securely. Copied OAuth tokens may be stale; environment-only keys are not backed up.

Hashes detect corruption, not a malicious rewrite of both payload and manifest. Backups are not encrypted. SQLite quick-check is not full Pi semantic validation. This is same-machine offline recovery, not workspace relocation, online backup, exactly-once rollback, or a complete disaster-recovery policy.

Receipt, config, restore-marker and backup publication sync their parent directories before acknowledgement, and the writer exchange fails closed on an overall timeout. Neither has power-cut test evidence. Power-loss tests and a separate readiness signal are on the [Roadmap](../ROADMAP.md#later). The [startup and recovery review](../HISTORY.md#startup-and-recovery-review) records the targeted Linux fixes.
