# Deck

Deck is a personal coding-agent tool. A Zig hub owns one TypeScript runtime, which uses Pi to store every conversation and to call the model provider. Zig runs file and shell tools on the machine that holds each task's workspace. Rex opens and keeps the task terminals.

Deck is a prototype. Tools run with your OS user's permissions, and the workspace is not a sandbox.

## Documentation

- [CLAUDE.md](CLAUDE.md): where coding agents start, with the layout, the commands and the one-owner rules.
- [Operations](docs/OPERATIONS.md): state paths and migration, remote task startup, MCP setup, stop, upgrade, backup and worker upgrades.
- [Developer guide](docs/DEVELOPER.md): architecture, contracts, storage, builds and tests.
- [Roadmap](docs/ROADMAP.md): the stabilization waves and later work.
- [History](docs/HISTORY.md): past changes, design decisions and test evidence.
- [Managed children](docs/managed-children.md): how persistent child agents are created, messaged and opened.
- [Subagent navigation](docs/subagent-navigation.md): the read-only `:subagent` protocol.
- [Tool inventory](docs/tool-inventory.md): what the sidebar and `:tools` report.

## Install with Nix

Deck supports Apple Silicon macOS and x86-64 Linux. You need a recent Nix with the `nix-command` and `flakes` features enabled.

```sh
nix profile add github:saulhoward/deck
deck --help
```

The package installs `deck` and `deck-worker`, with Deck's private Node runtime and Bash. You need no checkout and no global Node. There is no binary cache for Deck, so the first install compiles it and runs its build checks.

Installation does not start a hub, create state, configure model credentials or install Rex. Task startup through Rex needs Rex API 14 or newer, installed separately.

On a machine with about 2 GiB of RAM, add `--max-jobs 1` to the install or upgrade command. Without it, Nix can compile Zig and TypeScript at the same time and run out of memory. A build log that ends in `Killed` (exit 137) means you need this limit.

`github:saulhoward/deck` follows the `master` branch, which is not a release channel. To pin a reviewed revision, install `github:saulhoward/deck/<full-commit-sha>`. Intel macOS is not supported, because the pinned Nixpkgs dropped `x86_64-darwin`.

### Upgrade

Drain the hub before you replace it. Follow [stop, upgrade, and back up](docs/OPERATIONS.md#stop-upgrade-and-back-up), then update the profile:

```sh
nix profile upgrade --refresh deck
```

Upgrading the profile does not restart services or migrate state. Keep the previous build until its unfinished work is resolved. A worker moves to the new client through a [live worker upgrade](docs/OPERATIONS.md#upgrade-an-automatic-worker).

## Run on one machine

1. Start the hub in the foreground. Fresh state initializes under the writer lock, so you do not need `deck init`.
   ```sh
   deck serve --workspace /absolute/path/to/project
   ```
2. Open the hub's TUI. `deck hub` launches or reuses the hub's managed Rex session, then returns to the shell. `deck hub --here` attaches in the current terminal instead.
3. From the project directory, run `deck agent`. It opens the task form: a required **Problem** and an optional **Description**. **Create & open** saves the task and turns the form into the task's TUI in the same terminal. The chat stays empty until you send a message.
4. Return to a task with `deck agent --list` and `deck agent --resume NAME`. Add `--here` to attach in the current terminal.
5. Detach with `:q`. The hub keeps working. Use `:stop` to stop work.

Without `--here`, `deck hub` and `deck agent` need a running Rex on this machine.

`serve` does not install a service. To run it unattended, point your launchd or systemd unit at the same foreground command, with absolute paths and an explicit environment. The hub listens on `127.0.0.1:52800`. Never remove `writer.lock` to get past a refusal.

Deck keeps state in these places on each machine:

| Path | Contents |
| --- | --- |
| `~/.local/share/deck/hubs/default/` | The hub's identity, Pi database, credentials and receipts |
| `~/.local/share/deck/client/` | Client drafts, startup records, managed hub sessions and automatic workers |
| `~/.config/deck/hubs/default/.env` | Optional 1Password references for `serve` |
| `~/.config/deck/skills/` | Skills for agents on this machine |

`--directory` selects a different hub state directory. To move state from older default paths, follow [manual migration](docs/OPERATIONS.md#data-config-and-manual-migration).

### Try it with the mock provider

The mock provider makes no model calls. It returns fixed answers and does not drive tools.

```sh
DEMO="$(mktemp -d /tmp/deck-demo.XXXXXX)"
mkdir "$DEMO/work"
deck serve --mock --port 52801 --directory "$DEMO/state" --workspace "$DEMO/work"
# In another terminal:
deck hub --here --port 52801
```

The hub also uses the next port, 52802, for worker enrollment. Pick another pair if either port is taken. `--here` lets the demo run without Rex.

## Add a remote worker

A task's worker, terminal and workspace stay on the machine where you run `deck agent`. To use a hub on another machine, select the hub's Rex host:

```sh
cd /absolute/project
deck agent --hub https://your-hub-rex.example
# Or select it for every command in this shell:
export DECK_HUB_REX_HOST=https://your-hub-rex.example
deck agent
deck agent --local             # ignore DECK_HUB_REX_HOST
```

Both machines need Rex API 14 or newer, and the hub machine needs a running `deck serve`. The first contact registers a detached `deck-worker` on this machine. It connects to the hub through a Rex-forwarded loopback tunnel. The worker holds receipts and connection metadata, not a Pi database or provider credentials. An unavailable remote hub never falls back to a local hub.

Use the same connection options with `--list`, `--resume`, `--drafts`, `--recover` and `--discard`. [Automatic task startup](docs/OPERATIONS.md#automatic-task-startup) covers `--here` inside Rex, allocation conflicts and recovery. If you still have a worker from the removed Tailscale path, follow [retire a static Tailscale worker](docs/OPERATIONS.md#retire-a-static-tailscale-worker).

## Connect a provider

`deck serve` picks authentication once, at startup. It uses `OPENAI_API_KEY` from the environment first, otherwise saved ChatGPT OAuth. API keys can incur charges. The startup message and the hub's `status` command name the selected method. A failed request never switches the method, and a running hub keeps its method until you restart it.

### 1Password references

Install `op` and enable its desktop-app integration, or sign in from the terminal. Create a private `~/.config/deck/hubs/default/.env` (directory `0700`, file `0600`) that holds a reference, not a key:

```dotenv
OPENAI_API_KEY="op://deck/local-openai-key/credential"
```

Before it opens state, `deck serve` validates the file and runs the hub under `op run`. The file allows blank lines, comments and this one mapping. It allows no plaintext values, shell expansion or extra variables. If `op` is missing or resolution fails, startup stops and does not fall back to OAuth. Clients, workers, `--mock` and login never read the file.

A headless Linux or Rex terminal can need `op signin` first. An unattended service needs a 1Password service account or Connect, not a GUI prompt. Deck runs `op run --no-masking`, so tool output is not secret-redacted.

### ChatGPT OAuth

Use OAuth when there is no environment key and no 1Password mapping:

```sh
deck init                       # only needed for login before the first serve
deck login openai
deck serve --workspace /absolute/path/to/project
```

`deck login openai` works while the hub is stopped. It takes the state writer lock and saves private `auth.json` credentials. When a hub is running, login checks that hub's identity and hands the login to it. Use the same `--directory`, and the hub's `--port` when it is running. To move a hub from an API key to OAuth, remove the key and its 1Password mapping, drain work, then restart the hub.

Automated tests use a fake `op` and fake OAuth providers. Live 1Password, ChatGPT login and token refresh are not covered by tests.

### Model and thinking settings

`serve --model ID` sets the model only when the hub chat is first created. Without it, the OpenAI default is `gpt-6-sol`. Saved chats keep their settings across restarts. New tasks inherit the hub chat's current model and thinking level. In the TUI, `:model` changes the selected chat's model, and Shift-Tab cycles its thinking level. Both need an idle chat with no queued or running work.

## Use the TUI

The TUI starts in Insert mode. Press Esc for Normal mode, where `:` opens the command line and Tab completes commands. `:help` or F1 shows every key.

| Action | Keys or command |
| --- | --- |
| Send or steer input | Enter, `Ctrl-S` or `:send` |
| Add a line | Shift-Enter, or `Ctrl-J` in Insert mode |
| Edit the prompt in `$EDITOR` | `v` in Normal mode, with no message selected |
| Select a message | `Ctrl-P` in Normal mode, or click it. `Ctrl-P` and `Ctrl-N` move the selection. |
| View the selected message | `v` opens `nvim`, `l` opens Leaf |
| Scroll and read older history | `j`, `k`, arrows, Page Up, Page Down or the mouse wheel. Scrolling to the top loads older messages. |
| Jump to older or live history | `:older` loads an older page. `:latest` returns to live. |
| Select text with the mouse | Your terminal's selection override, usually Shift-drag. `:mouse-toggle` switches wheel reporting off and on. |
| Leader shortcuts in Normal mode | Space, then `t` tasks, `m` models or `n` new task |
| Tool inventory and loaded skills | `:tools` |
| Toggle the sidebar | `:sidebar-toggle` |
| Inspect tasks from the hub | `:tasks`, `:select ID`, then `:hub` to return |
| Open the selected task in Rex | `:rex open`. `:rex` shows its terminal status. |
| Create a task from the hub | `:task TITLE`, or `:new` for a JSON brief and `:hosts` for a registered host |
| Create a managed child | `:new-child PROBLEM` |
| Read a subagent's chat | `:subagent NAME`, then `:parent` to return |
| Read the task brief | `:brief` |
| Load `~/.codex/AGENTS.md` into this chat | `:agentsmd` |
| Change the model | `:model` |
| Resolve a saved request | `:retry` or `:discard` |
| Stop work | `:stop` |
| Detach | `:q` or `Ctrl-C`. `:q!` drops unsaved prompt text. |

The hub inspects tasks read-only. To send input to a task, open it in Rex or attach with `deck agent --resume NAME --here` on its machine.

The message viewers run in another terminal in the client's Rex session. They need Rex and `nvim` or [Leaf](https://github.com/RivoLink/leaf) on the client's `PATH`. Deck exports the full message to a private file, refuses messages over 16 MiB, and removes the file after the viewer exits. A crash or an unconfirmed launch can leave the file behind. Deck then prints its directory and does not retry the launch. Editing the exported file does not change history.

When you send during an in-flight read, the prompt shows **SEND QUEUED** and sends once when the read returns. Esc cancels the wait and keeps the text. The sidebar's activity and output previews are samples, not the retained history. The [developer guide](docs/reference/tui.md#tui-boundary) describes the TUI in full.

## Tasks and agents

Each task has one primary chat, a saved machine and working directory, and its own model settings. Each agent has a stored name, such as `wintermute`, and a rune. Subagents take their parent's initials and a sequence number, such as `WM001`.

Agents coordinate through these tools:

- `task_list`, `task_history` and `task_activity` read other chats.
- `task_create` creates an independent task without starting generation. It uses the caller's machine and directory. Only the hub can choose a registered host.
- `task_message` sends to another independent task, and `hub_message` reports to the hub. Both return admission, not an answer. An eight-hop budget stops message loops.
- `subagent` runs a Pi-owned child and waits for its answer. Stopping the parent stops the child.

A managed child is a persistent agent that you control. `:new-child PROBLEM` creates one under the current agent. From an agent's TUI, the child opens in the parent's Rex session. It inherits the parent's machine, directory, model and tool grants. The child reports with `parent_message`, and stopping the parent does not stop it. See [managed children](docs/managed-children.md).

### Skills and personal instructions

Install a skill as `~/.config/deck/skills/<name>/SKILL.md`:

```markdown
---
name: release-notes
description: Write release notes from a reviewed list of changes.
---
Group the supplied changes by user-visible behavior. Use refs/style.md for examples.
```

The model calls `loadSkill` to list and load skills on its assigned machine, and `loadHubSkill` for the hub. A name has 1 to 64 lowercase letters, digits and hyphens, and matches its directory. Files are UTF-8 text of at most 32 KiB. Loading a skill runs nothing and grants no access. [On-demand skills](docs/reference/hub.md#on-demand-skills) lists the full rules.

`:agentsmd` reads `~/.codex/AGENTS.md` on the assigned machine into the current chat. The hub's `import_instructions` command replaces a chat's stored instructions with the workspace's `AGENTS.md`. Deck reads neither file automatically.

## Recover an unconfirmed request

Input, task creation and instruction import save a private draft before they send. A lost reply can mean the hub already accepted the request.

1. Reconnect to the same hub and chat.
2. To send the original request again with its original ID, use `:retry`.
3. To forget the local draft, use `:discard`. It does not undo admission or cancel effects.

Deck never retries a mutation automatically. A workspace instruction-import draft can only be discarded.

## Limits and trust

- The hub API listens on loopback and trusts every local OS user. Worker links run over Rex-authenticated tunnels, and Rex identifies machines, not users.
- File and shell tools can reach paths outside the workspace and contact external services. File tools handle regular UTF-8 files up to 128 KiB. Bash has a 60-second default timeout, a 300-second maximum and a 64 KiB output tail.
- Chats, receipts, instructions, credentials, drafts and backups can hold sensitive plaintext. Display sanitization is not secret redaction.
- Detach is not stop, and a stop acknowledgement is not completed cancellation.
- Rex terminal creation is best-effort. A lost reply can leave a duplicate terminal that you close by hand.

No license has been selected for Deck. Third-party notices are in [`licenses/`](licenses/) and ship with the package.
