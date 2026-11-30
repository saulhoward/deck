// Single-client service time of each hub command against the idle mock hub.
// Usage: node cmdtime.mjs [reps] > "$HOL_DIR/data/cmdtime.json"
import { randomUUID } from "node:crypto";
import { writeFileSync } from "node:fs";
import { timed, ids, pct, uptime, sleep } from "./lib.mjs";
const I = ids(); const reps = Number(process.argv[2] ?? 40);
const tui = { includeActivity: true, includeAgentStatus: true, includeSubagents: true, includeChildren: true, includeProgress: true };
// The TUI's adaptive page loop (tui-session.ts history()): halve on reduce_page.
async function adaptive(chatId) {
  const start = performance.now(); let limit = 80, calls = 0;
  for (;;) { calls++; const r = await timed("history", { chatId, limit, ...tui }, I.hubId);
    if (r.ok || limit === 1 || !/exceeds/.test(r.err ?? "")) return { ...r, ms: performance.now() - start, limit, calls, bytes: r.ok ? JSON.stringify(r.result).length : 0 };
    limit = Math.max(1, Math.floor(limit / 2)); }
}
const cases = {
  "status (hub, main)": () => timed("status", {}, I.hubId),
  "status (task)": () => timed("status", { chatId: I.polled[1] }, I.hubId),
  "model_settings": () => timed("model_settings", { chatId: I.main }, I.hubId),
  "history latest 80 +activity+progress": () => timed("history", { chatId: I.main, limit: 80, ...tui }, I.hubId),
  "history big-entry chat (adaptive)": () => adaptive(I.big),
  "activity": () => timed("activity", { chatId: I.main, includeAgentStatus: true, includeSubagents: true, includeChildren: true }, I.hubId),
  "progress": () => timed("progress", { chatId: I.main }, I.hubId),
  "list_chats 25 +observations": () => timed("list_chats", { limit: 25, includeObservations: true }, I.hubId),
  "list_hosts": () => timed("list_hosts", {}, I.hubId),
  "message_content": () => timed("message_content", { chatId: I.main, entryId: I.entryId, offset: 0 }, I.hubId),
  "rex_status": () => timed("rex_status", { chatId: I.slow }, I.hubId),
  "rex_inspect (unbound)": () => timed("rex_inspect", { chatId: I.slow }, I.hubId),
  "admit (followUp)": () => timed("admit", { chatId: I.slow, requestId: randomUUID(), text: "bench admit", mode: "followUp" }, I.hubId),
};
const out = { uptimeBefore: uptime(), reps, results: {} };
for (const [name, fn] of Object.entries(cases)) {
  for (let i = 0; i < 5; i++) await fn(); // warm-up
  const ms = [], errs = []; let extra;
  for (let i = 0; i < reps; i++) { const r = await fn(); ms.push(r.ms); if (!r.ok) errs.push(r.err); extra = { limit: r.limit, calls: r.calls, bytes: r.bytes ?? (r.ok ? JSON.stringify(r.result).length : 0) }; }
  out.results[name] = { p50: pct(ms, 50), p95: pct(ms, 95), max: Math.max(...ms), errors: errs.length, firstError: errs[0], ...extra };
}
out.uptimeAfter = uptime();
console.log(JSON.stringify(out, null, 1));
