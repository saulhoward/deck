// Same single-client commands, but with a fixed idle gap between requests (TUI-like),
// to separate wake-up cost from service cost. Usage: node gap.mjs <gapMs> <reps>
import { timed, ids, pct, sleep, uptime } from "./lib.mjs";
const I = ids(); const [gap, reps] = [Number(process.argv[2]), Number(process.argv[3] ?? 40)];
const tui = { includeActivity: true, includeAgentStatus: true, includeSubagents: true, includeChildren: true, includeProgress: true };
const cases = { model_settings: () => timed("model_settings", { chatId: I.main }, I.hubId), history: () => timed("history", { chatId: I.main, limit: 80, ...tui }, I.hubId), list_hosts: () => timed("list_hosts", {}, I.hubId) };
const u0 = uptime(); const res = {};
for (const [k, fn] of Object.entries(cases)) { for (let i = 0; i < 5; i++) await fn(); const ms = []; let e = 0; for (let i = 0; i < reps; i++) { await sleep(gap); const r = await fn(); ms.push(r.ms); e += r.ok ? 0 : 1; } res[k] = `p50 ${pct(ms, 50).toFixed(1)} p95 ${pct(ms, 95).toFixed(1)} err ${e}`; }
console.log(JSON.stringify({ gap, u0: u0.split(/load averages?: /)[1], u1: uptime().split(/load averages?: /)[1], res }));
