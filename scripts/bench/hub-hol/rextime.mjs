// Time the hub's exact Rex CLI preamble against the scratch server. Usage: node rextime.mjs <name> <args...>
import { execFileSync } from "node:child_process";
const REX = process.env.HOL_REX ?? "rex";
const [name, ...args] = process.argv.slice(2);
const full = ["--autostart=false", "--timeout", "2s", "--server", process.env.SOCK, ...args];
const ms = [], rc = {}; let sample = "";
for (let i = 0; i < 33; i++) {
  const t = performance.now(); let c = 0;
  try { const out = execFileSync(REX, full, { env: { HOME: process.env.RH, PATH: process.env.PATH }, stdio: "pipe" }); if (!sample) sample = String(out).slice(0, 80).replace(/\s+/g, " "); }
  catch (e) { c = e.status; if (!sample) sample = String(e.stderr).slice(0, 120).replace(/\s+/g, " "); }
  if (i >= 3) { ms.push(performance.now() - t); rc[c] = (rc[c] ?? 0) + 1; }
}
ms.sort((a, b) => a - b);
console.log(name.padEnd(30), "p50", ms[15].toFixed(1), "p95", ms[28].toFixed(1), "max", ms[29].toFixed(1), "ms exit", JSON.stringify(rc), "|", sample);
