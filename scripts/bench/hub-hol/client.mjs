// One client process, like one TUI: node client.mjs <role> <id> <chatId> <runMs> <outFile>
// role poller: tui-session.ts poll (status every 2 s, model_settings, history latest 80 + activity + progress, 500 ms gap).
// role rex: back-to-back rex_open on a task (first open resolves the target through `rex server status`).
// role big: back-to-back history page of 40 large entries (~790 KB).
import { randomUUID } from "node:crypto";
import { writeFileSync } from "node:fs";
import { timed, ids, sleep, PORT } from "./lib.mjs";
const [role, id, chatId, runMs, outFile] = process.argv.slice(2);
const I = ids(); const abs = (t) => performance.timeOrigin + t;
const tui = { includeActivity: true, includeAgentStatus: true, includeSubagents: true, includeChildren: true, includeProgress: true };
const recs = []; const until = Date.now() + Number(runMs);
const rec = (kind, r) => recs.push({ client: id, kind, start: abs(r.start), end: abs(r.end), ms: r.ms, ok: r.ok, err: r.err });
if (role === "poller") {
  await sleep(Math.random() * 500); let lastStatus = -1e9;
  while (Date.now() < until) {
    const t0 = performance.now(); let ok = true;
    if (t0 - lastStatus >= 2000) { lastStatus = t0; const r = await timed("status", { chatId }, I.hubId); rec("status", r); ok &&= r.ok; }
    const m = await timed("model_settings", { chatId }, I.hubId); rec("model_settings", m); ok &&= m.ok;
    const h = await timed("history", { chatId, limit: 80, ...tui }, I.hubId); rec("history", h); ok &&= h.ok;
    const t1 = performance.now(); rec("poll", { start: t0, end: t1, ms: t1 - t0, ok });
    await sleep(500);
  }
} else {
  while (Date.now() < until) {
    if (role === "rex") rec("rex_open", await timed("rex_open", { chatId, requestId: randomUUID(), port: PORT }, I.hubId));
    else rec("history_big", await timed("history", { chatId, limit: 40, ...tui }, I.hubId));
  }
}
writeFileSync(outFile, JSON.stringify({ recs, cpuMs: (process.cpuUsage().user + process.cpuUsage().system) / 1000 }));
