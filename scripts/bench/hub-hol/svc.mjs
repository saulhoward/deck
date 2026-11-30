// Split each request's latency into hub service and queue wait, assuming one FIFO server:
// service = end - max(start, previous end). Usage: node svc.mjs <tag-glob-prefix> (e.g. n6-none)
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { DATA } from "./lib.mjs";
const pat = process.argv[2]; const pct = (a, p) => { const s = [...a].sort((x, y) => x - y); return s[Math.min(s.length - 1, Math.floor(p / 100 * s.length))]; };
const out = {};
for (const d of readdirSync(DATA).filter((f) => f.startsWith("raw-") && f.endsWith(pat))) {
  const recs = readdirSync(join(DATA, d)).flatMap((f) => JSON.parse(readFileSync(join(DATA, d, f))).recs).filter((r) => r.kind !== "poll");
  const t0 = Math.min(...recs.map((r) => r.start)) + 5000; const rs = recs.filter((r) => r.start >= t0).sort((a, b) => a.end - b.end);
  let prev = -Infinity;
  for (const r of rs) { const svc = r.end - Math.max(r.start, prev); prev = r.end; ((out[r.kind] ??= { svc: [], wait: [], total: [] }).svc.push(svc)); out[r.kind].wait.push(r.ms - svc); out[r.kind].total.push(r.ms); }
}
for (const [k, v] of Object.entries(out)) console.log(k.padEnd(15), "n", v.svc.length, "service p50", pct(v.svc, 50).toFixed(1), "p95", pct(v.svc, 95).toFixed(1), "| wait p50", pct(v.wait, 50).toFixed(1), "p95", pct(v.wait, 95).toFixed(1), "| total p50", pct(v.total, 50).toFixed(1));
