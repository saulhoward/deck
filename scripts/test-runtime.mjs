// Run after `npm run build`. New test files default to normal process isolation.
// Share one Node startup only among audited tests with no process-wide fixtures.
import { spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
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

// A test process that never exits otherwise holds Nix and CI until their own
// limits with no clue why. Show what is still running and where, then fail.
const watchdog = Number(process.env.DECK_TEST_WATCHDOG_SECONDS ?? "1200");
if (!Number.isSafeInteger(watchdog) || watchdog < 1) throw new Error("DECK_TEST_WATCHDOG_SECONDS must be a positive integer");

function report(label, root) {
  console.error(`${label} exceeded ${watchdog}s. Processes still running under it:`);
  const rows = spawnSync("ps", ["-A", "-o", "pid=,ppid=,stat=,etime=,command="], { encoding: "utf8" }).stdout.split("\n")
    .map(line => line.trim().match(/^(\d+)\s+(\d+)\s+(.*)$/)).filter(Boolean).map(([, pid, ppid, rest]) => ({ pid: Number(pid), ppid: Number(ppid), rest }));
  const tree = [], parents = [root];
  while (parents.length) { const parent = parents.pop(); for (const row of rows) if (row.ppid === parent) { tree.push(row); parents.push(row.pid); } }
  for (const { pid, ppid, rest } of tree) console.error(`  ${pid} ${ppid} ${rest}`);
  for (const { pid, rest } of tree) if (/python|\/deck /.test(rest)) {
    if (process.platform === "darwin") spawnSync("/usr/bin/sample", [String(pid), "1"], { stdio: ["ignore", 2, 2] });
    else try { console.error(`  ${pid} wchan: ${readFileSync(`/proc/${pid}/wchan`, "utf8")}`); } catch {}
  }
}
async function run(label, flags, tests) {
  console.error(`Running ${label} (${tests.length} files)`);
  const start = performance.now();
  // Own process group: the watchdog can map the tree, then kill all of it.
  const child = spawn(process.execPath, ["--test", ...flags, ...tests], { stdio: "inherit", detached: true });
  const timer = setTimeout(() => { report(label, child.pid); process.kill(-child.pid, "SIGKILL"); }, watchdog * 1000);
  const [status] = await once(child, "exit");
  clearTimeout(timer);
  console.error(`${label}: ${((performance.now() - start) / 1000).toFixed(1)}s`);
  if (status !== 0) process.exit(status ?? 1);
}
if (suite !== "terminal") {
  await run("shared-process contracts", ["--test-isolation=none"], [...shared]);
  await run("isolated tests", [`--test-concurrency=${jobs}`], files.filter(f => !shared.has(f) && !terminal.has(f)));
}
if (suite !== "integration") await run("terminal tests", ["--test-concurrency=1"], [...terminal]);
