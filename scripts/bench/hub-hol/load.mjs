// Run N poller processes (+ optional slow client process) and aggregate.
// Usage: node load.mjs N slow seconds tag     slow = none | rex | big
import { spawn, execSync } from "node:child_process";
import { readFileSync, writeFileSync, mkdirSync, realpathSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { ids, pct, uptime, load1, sleep, DIR, DATA, PORT } from "./lib.mjs";
const [N, slow, seconds, tag] = [Number(process.argv[2]), process.argv[3], Number(process.argv[4] ?? 30), process.argv[5] ?? "x"];
const I = ids(); const warm = 5000; const runMs = warm + seconds * 1000;
const dir = join(DATA, `raw-${tag}`); mkdirSync(dir, { recursive: true });
// CPU time of the scratch hub (serve on PORT) and its runtime (main.js on the scratch state dir,
// as given or with symlinks resolved).
const states = [join(DIR, "state"), realpathSync(join(DIR, "state"))];
const procs = () => execSync("ps -axo pid=,time=,command=").toString().trim().split("\n")
  .map((l) => { const [pid, t, ...c] = l.trim().split(/\s+/); const [m, s] = t.split(":"); return { pid, cpu: Number(m) * 60 + Number(s), command: c.join(" ") }; })
  .filter((p) => p.command.includes(` serve --mock --port ${PORT} `) || states.some((state) => p.command.includes(`main.js ${state}`)))
  .map((p) => ({ ...p, cmd: p.command.includes(" serve ") ? "hub" : "runtime" }));
const u0 = uptime();
const kids = [];
const run = (role, id, chat) => { const p = spawn("node", [fileURLToPath(new URL("./client.mjs", import.meta.url)), role, String(id), chat, String(runMs), `${dir}/${id}.json`], { stdio: "inherit" }); kids.push(new Promise((r) => p.on("exit", r))); };
I.polled.slice(0, N).forEach((c, i) => run("poller", i, c));
if (slow !== "none") run(slow, "slow", slow === "rex" ? I.slow : I.big);
const t0 = Date.now() + warm; await sleep(warm);
const p0 = procs(); await sleep(seconds * 1000); const p1 = procs(); const t1 = Date.now();
await Promise.all(kids);
const u1 = uptime();
const files = [...I.polled.slice(0, N).map((_, i) => i), ...(slow !== "none" ? ["slow"] : [])].map((id) => JSON.parse(readFileSync(`${dir}/${id}.json`, "utf8")));
// Keep requests that started inside the measured window.
const recs = files.flatMap((f) => f.recs).filter((r) => r.start >= t0 && r.start < t1);
const wall = t1 - t0;
const reqs = recs.filter((r) => r.kind !== "poll").sort((a, b) => a.start - b.start);
let busy = 0, curS = 0, curE = 0, overlapped = 0, maxEnd = -1;
for (const r of reqs) {
  if (r.start < maxEnd) overlapped++; maxEnd = Math.max(maxEnd, r.end);
  if (r.start > curE) { busy += curE - curS; curS = r.start; curE = r.end; } else curE = Math.max(curE, r.end);
}
busy += curE - curS;
const kinds = {}; for (const r of recs) (kinds[r.kind] ??= []).push(r);
const summary = Object.fromEntries(Object.entries(kinds).map(([k, rs]) => { const ms = rs.map((r) => r.ms); return [k, { n: rs.length, errors: rs.filter((r) => !r.ok).length, p50: pct(ms, 50), p95: pct(ms, 95), p99: pct(ms, 99), max: Math.max(...ms), firstErr: rs.find((r) => !r.ok)?.err }]; }));
const cpu = Object.fromEntries(p1.map((p) => [p.cmd, (p.cpu - (p0.find((q) => q.pid === p.pid)?.cpu ?? 0)) / (wall / 1000)]));
const out = { N, slow, sleep: slow === "rex" ? readFileSync(join(DIR, "fake-sleep"), "utf8").trim() : null, tag, wallMs: wall, uptimeBefore: u0, uptimeAfter: u1, load: [load1(u0), load1(u1)],
  busyShare: busy / wall, overlappedShare: overlapped / reqs.length, reqPerSec: reqs.length / (wall / 1000), cpuShare: cpu, clientCpuMs: files.map((f) => Math.round(f.cpuMs)), summary };
writeFileSync(join(DATA, `load-${tag}.json`), JSON.stringify(out, null, 1));
console.log(JSON.stringify({ ...out, summary: Object.fromEntries(Object.entries(summary).map(([k, v]) => [k, `n=${v.n} err=${v.errors} p50=${v.p50.toFixed(1)} p95=${v.p95.toFixed(1)} p99=${v.p99.toFixed(1)} max=${v.max.toFixed(0)}`])) }));
