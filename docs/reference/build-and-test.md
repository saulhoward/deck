# Build, packaging and tests

## Build and test

### Pinned tools

Use `nix develop path:.`, not an unrelated system compiler. On memory-constrained development machines, use `zig build -Dserial=true` to compile the two executables sequentially; `-j1` alone does not prevent their asynchronous compile steps from overlapping on the pinned toolchain.

| Dependency | Pin |
| --- | --- |
| Zig | 0.17.1, from `pkgs.zig_0_17` |
| Node | 24 |
| Chord, pi-ai, Pi Durable | 1.4.0 |
| TypeScript | 5.9.3 |
| libvaxis/vxfw | `74b7d916c8879e5379f428ea8c4d43d1a1bb061b` |
| uucode | `1fb73433bba5d93366c57f23ff2e9d7939746500` |

`flake.lock`, `package-lock.json`, and `build.zig.zon` contain the exact source and package pins. Vaxis owns terminal negotiation, raw mode, input, rendering, and restoration. Do not build a second terminal stack.

The dev shell and package seed Zig's cache from hash-pinned, unpacked Nix sources. This avoids the observed Zig 0.17.1 archive-root cache mismatch. `zig-pkg/` is generated cache, not vendored source. Python and pyte are test dependencies only. Preserve the notices in `licenses/` verbatim.

The PTY driver projects only completed Vaxis synchronized-output updates (DEC mode 2026); pyte itself does not defer a partial redraw. A PTY read or a matching text fragment is not a frame boundary. Keep raw bytes for protocol/restoration checks, and exercise fragmented reads—including split SET/RESET sequences—without sleeps, wider deadlines or weaker cell comparisons. `scripts/tui_pty_screen_test.py` covers the projection via the normal `scripts/*.test.mjs` run.

### Local checks

Run from the repository root:

```sh
nix develop path:. -c npm ci --ignore-scripts
nix develop path:. -c sh -c '
  zig fmt --check build.zig build.zig.zon src &&
  zig build &&
  zig build test --summary all &&
  npm run contracts:check &&
  DECK_TEST_BINARY="$PWD/zig-out/bin/deck" npm test
'
git diff --check
```

`npm run check` verifies generated contracts without rewriting them, then checks TypeScript. `npm test` does one strict compile and runs the offline suites. `node scripts/test-runtime.mjs [integration|terminal]` reruns emitted tests without compiling. A short allowlist of audited contract files shares one Node process; new files get process isolation by default. Files that reference the PTY driver run in the serial terminal shard automatically. Other isolated files also default to serial; set `DECK_TEST_CONCURRENCY=2` only on runners with headroom for subprocesses and fixed response deadlines. `DECK_TEST_BINARY` enables real Zig supervisor and native-effect tests. `scripts/test-runtime.mjs` refuses to run without it unless `DECK_ALLOW_SKIPS=1`, because those tests would otherwise skip. Native test execution is uncached: socket/process tests and opt-in Rex checks depend on the live environment, so an earlier ordinary run cannot substitute for an enabled integration run.

New-flow integration is opt-in and uses a separately supplied API-14-or-newer Rex binary, private Unix servers and disposable state:

```sh
DECK_TEST_REX_FORWARD=/absolute/test/rex \
DECK_TEST_BINARY="$PWD/zig-out/bin/deck" \
  nix develop path:. -c node --test --test-concurrency=1 \
    runtime/dist/agent-startup.test.js runtime/dist/rex-enrollment.test.js
DECK_TEST_REX_FORWARD=/absolute/test/rex nix develop path:. -c zig build test
```

`DECK_TEST_REX` separately enables the older allocation/managed-hub contract suite. Neither opt-in upgrades an operator Rex installation. Private Unix “remote-selected” tests are not actual HTTPS/two-machine acceptance. The enrollment fixture injects only a disposable faux provider to exercise native bash cancellation; production deadlines and transport code are unchanged.

After editing the schema, regenerate and review both outputs:

```sh
nix develop path:. -c npm run contracts:generate
nix develop path:. -c npm run contracts:check
```

Do not hand-edit `src/generated/contracts.zig` or `runtime/src/generated/contracts.ts`.

### Package checks

The public installation entry point is `nix profile add github:saulhoward/deck`. Nix selects `packages.<system>.default`; no extra fragment, registry entry or separate installer is needed. The default output is the full `deck`/`deck-worker` package for `aarch64-darwin` and `x86_64-linux`. The pinned Nixpkgs has dropped `x86_64-darwin`, so that system is not advertised; a successful native Zig cross-build is not evidence that the full Nix closure evaluates there. The lockfile and source allowlist make GitHub builds independent of untracked checkout files. Do not require a development shell at runtime.

CI evaluates all advertised systems with `nix flake check --all-systems --no-build`, builds/checks the runner's native system, and installs the checked-out default package into a disposable `--profile`, checks both executables, and runs `package.test.js` through that profile's `bin/deck`. This complements the derivation's package smoke test: it exercises profile symlinks and wrappers, a temporary HOME/cwd, lazy SDK assets, native tools, history and backup/restore without provider calls or global Node on PATH. It does not modify the runner's default profile or start an operator service. For a published-source acceptance check, repeat the profile install with `github:saulhoward/deck` instead of `.`; use `--refresh` when checking a newly pushed default-branch revision.

```sh
nix flake check path:.
nix build path:.
nix develop path:. -c sh -c '
  npm run build &&
  DECK_TEST_BINARY="$PWD/result/bin/deck" \
  DECK_PACKAGE_BINARY="$PWD/result/bin/deck" \
    node --test --test-concurrency=4 runtime/dist/tui.test.js \
      runtime/dist/tui-tasks.test.js runtime/dist/tui-startup.test.js \
      runtime/dist/remote-files.test.js \
      runtime/dist/hub-identity.test.js runtime/dist/task-relay.test.js \
      runtime/dist/package.test.js
'
```

`nix build .` builds the ReleaseSafe binaries and strict compiled runtime and runs the installed-package smoke. **Use `nix flake check` for the complete gate**: generated contracts, native tests, runtime integration, terminal suite, the package, and `package-record`, which checks the installed package's [implementation record](storage.md#implementation-gate). On a 2 GiB machine use `--max-jobs 1` to serialize derivations as well as Zig compiler processes. On larger runners Nix can schedule the terminal and integration checks independently. `-L` shows Zig's build summary and elapsed times for each Node suite. Changing a PTY script no longer invalidates the native or TypeScript builds. Emitted tests are in the separate `.#default.tests` output for CI; production has neither fixtures nor TypeScript. Injected-provider fixtures can use explicit implementation identities, while checkout startup and compatibility tests still hash actual code and dependencies.

The package installs the Zig executable, compiled runtime, complete locked production npm packages, private Node, and Bash. Complete packages preserve lazy SDK imports and assets. It excludes development dependencies and compiled Deck tests. The wrapper sets `DECK_RUNTIME_ROOT` and `DECK_NODE`. Checkout binaries instead use `runtime/dist` relative to cwd and Node on PATH. `serve --runtime PATH` is an explicit development override.

Keep the source filesets and the `fetchNpmDeps` hash in `nix/deck.nix` current. When intentionally changing the npm lockfile, update the fixed hash and repeat recovery tests. Never replace a fixed hash with unrestricted downloads.

For an installed Rex check, supply an explicit executable:

```sh
nix develop path:. -c sh -c '
  npm run build &&
  DECK_TEST_BINARY="$PWD/result/bin/deck" \
  DECK_TEST_REX="/absolute/path/to/rex" \
    node --test runtime/dist/rex-contract.test.js
'
```

That suite creates an isolated server with private scratch state, an empty config, no restore, no tailnet listener, and no provider credentials. Do not point tests at a user's Rex server. Normal tests do not connect to it.

For compilation checks on other targets:

```sh
nix develop path:. -c sh -c '
  for target in x86_64-linux-gnu aarch64-linux-gnu x86_64-macos; do
    zig build -Dtarget="$target" --prefix "/tmp/deck-cross-$target" || exit 1
  done
'
```

Cross-builds do not prove runtime or terminal support. CI runs Nix and development checks on its available Ubuntu and macOS runners. Use scratch state and fake providers for automated tests. Keep test evidence separate from live integration claims.
