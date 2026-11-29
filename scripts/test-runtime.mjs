// Run after `npm run build`. New test files default to normal process isolation.
// Share one Node startup only among audited tests with no process-wide fixtures.
import { spawnSync } from "node:child_process";
import { readdirSync, readFileSync } from "node:fs";

const dist = "runtime/dist";
const shared = new Set([
  "admin-contracts", "command-policy", "contracts", "discovery-contracts", "history-contracts",
  "mutation-contracts", "native-contracts", "protocol", "responses", "subagent-contracts", "view-contracts",
].map(name => `${dist}/${name}.test.js`));
const files = [
  ...readdirSync(dist).filter(f => f.endsWith(".test.js")).map(f => `${dist}/${f}`),
  ...readdirSync("scripts").filter(f => f.endsWith(".test.mjs")).map(f => `scripts/${f}`),
].sort();
// Files that drive the PTY scripts dominate the forwarding fixtures. Keep them
// serial but independently schedulable by Nix/CI, without subdividing timed
// cases. Nix gives only the terminal shard those scripts, so classify by use.
const ptyDriver = /tui-pty-test\.py|tui_pty_screen/;
const terminal = new Set(files.filter(f => ptyDriver.test(readFileSync(f, "utf8"))));
const suite = process.argv[2] ?? "all";
if (!["all", "integration", "terminal"].includes(suite)) throw new Error(`Unknown suite: ${suite}`);
if (!process.env.DECK_TEST_BINARY && process.env.DECK_ALLOW_SKIPS !== "1") {
  console.error("DECK_TEST_BINARY is unset, so real-binary and PTY tests would skip. Run `zig build` and set DECK_TEST_BINARY=\"$PWD/zig-out/bin/deck\", or set DECK_ALLOW_SKIPS=1.");
  process.exit(2);
}
const jobs = process.env.DECK_TEST_CONCURRENCY ?? "1";
if (!/^[1-9]\d*$/.test(jobs)) throw new Error("DECK_TEST_CONCURRENCY must be a positive integer");

function run(label, flags, tests) {
  console.error(`Running ${label} (${tests.length} files)`);
  const start = performance.now();
  const result = spawnSync(process.execPath, ["--test", ...flags, ...tests], { stdio: "inherit" });
  console.error(`${label}: ${((performance.now() - start) / 1000).toFixed(1)}s`);
  if (result.error) throw result.error;
  if (result.status !== 0) process.exit(result.status ?? 1);
}
if (suite !== "terminal") {
  run("shared-process contracts", ["--test-isolation=none"], [...shared]);
  run("isolated tests", [`--test-concurrency=${jobs}`], files.filter(f => !shared.has(f) && !terminal.has(f)));
}
if (suite !== "integration") run("terminal tests", ["--test-concurrency=1"], [...terminal]);
