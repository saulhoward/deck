// Populate the scratch hub: 7 tasks, ~90 history entries per polled chat, one large-entry chat.
import { writeFileSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { join } from "node:path";
import { timed, sleep, DIR, DATA } from "./lib.mjs";
let st; for (let i = 0; i < 200; i++) { st = await timed("status", {}); if (st.ok) break; await sleep(100); }
if (!st.ok) throw new Error("hub not ready " + st.err);
const s = st.result; const hubId = s.hubId; const main = s.mainChatId; const machineId = s.machineId;
console.log("hub", hubId, "main", main, "machine", machineId);
const cwd = join(DIR, "ws");
const tasks = [];
for (let i = 0; i < 7; i++) {
  const r = await timed("create_task", { requestId: randomUUID(), title: `bench task ${i}`, machineId, cwd }, hubId);
  if (!r.ok) throw new Error("create_task " + r.err); tasks.push(r.result.chatId);
}
const para = "The quick brown fox jumps over the lazy dog while the build runs. ".repeat(24); // ~1.6 KB
async function fill(chat, n, text) {
  for (let i = 0; i < n; i++) {
    const r = await timed("admit", { chatId: chat, requestId: randomUUID(), text: `${i}: ${text}`, mode: "followUp" }, hubId);
    if (!r.ok) throw new Error("admit " + r.err);
  }
}
const polled = [main, ...tasks.slice(0, 5)];
for (const c of polled) await fill(c, 45, para);
const big = tasks[6];
await fill(big, 45, "x".repeat(19_000) + para);
// Wait for the mock provider to drain every queue.
for (;;) {
  let busy = 0;
  for (const c of [...polled, big]) { const a = await timed("activity", { chatId: c }, hubId); if (!a.ok || a.result.busy || a.result.queued > 0) busy++; }
  if (!busy) break; await sleep(500);
}
const h = await timed("history", { chatId: main, limit: 80 }, hubId);
console.log("main history entries", h.result.items.length, "bytes", JSON.stringify(h.result).length);
writeFileSync(join(DATA, "ids.json"), JSON.stringify({ hubId, main, machineId, tasks, polled, slow: tasks[5], big, entryId: String(h.result.items.at(-1)?.id) }, null, 1));
console.log("done", JSON.stringify({ polled, slow: tasks[5], big }));
