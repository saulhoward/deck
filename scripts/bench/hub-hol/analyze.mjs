// Aggregate data/load-r*-*.json: per configuration, median and range across rounds.
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { DATA } from "./lib.mjs";
const files = readdirSync(DATA).filter((f) => /^load-r\d-/.test(f));
const by = {};
for (const f of files) { const j = JSON.parse(readFileSync(join(DATA, f))); const key = `${j.slow}${j.sleep ? " " + j.sleep + "s" : ""} N=${j.N}`; (by[key] ??= []).push(j); }
const med = (a) => { const s = [...a].sort((x, y) => x - y); return s[Math.floor(s.length / 2)]; };
const fmt = (a, d = 0) => `${med(a).toFixed(d)} [${Math.min(...a).toFixed(d)}-${Math.max(...a).toFixed(d)}]`;
const order = ["none", "rex 0.5s", "rex 2s", "rex 5s", "big"];
console.log("config | runs | load max | poll p50 ms | poll p95 | poll p99 | hist p50 | model_settings p50 | slow cmd p50 | errors | busy % | overlapped % | req/s | cpu hub/runtime %");
for (const key of Object.keys(by).sort((a, b) => order.indexOf(a.split(" N=")[0]) - order.indexOf(b.split(" N=")[0]) || Number(a.split("N=")[1]) - Number(b.split("N=")[1]))) {
  const all = by[key]; const rs = all.filter((j) => Math.max(...j.load) <= 4);
  if (!rs.length) { console.log(`${key} | 0/${all.length}`); continue; }
  const S = (k, f) => rs.map((j) => j.summary[k]?.[f] ?? NaN);
  const slowK = rs[0].slow === "rex" ? "rex_open" : rs[0].slow === "big" ? "history_big" : null;
  const errs = rs.reduce((a, j) => a + Object.values(j.summary).reduce((b, v) => b + v.errors, 0), 0);
  const errKinds = [...new Set(rs.flatMap((j) => Object.entries(j.summary).filter(([, v]) => v.errors).map(([k, v]) => `${k}:${v.firstErr}`)))];
  console.log([key, `${rs.length}/${all.length}`, Math.max(...rs.flatMap((j) => j.load)).toFixed(2), fmt(S("poll", "p50"), 1), fmt(S("poll", "p95")), fmt(S("poll", "p99")), fmt(S("history", "p50"), 1), fmt(S("model_settings", "p50"), 1),
    slowK ? fmt(S(slowK, "p50")) : "-", errs + (errKinds.length ? " " + errKinds.join(";").slice(0, 160) : ""), fmt(rs.map((j) => 100 * j.busyShare), 1), fmt(rs.map((j) => 100 * j.overlappedShare)), fmt(rs.map((j) => j.reqPerSec), 1),
    `${fmt(rs.map((j) => 100 * j.cpuShare.hub), 1)} / ${fmt(rs.map((j) => 100 * j.cpuShare.runtime), 1)}`].join(" | "));
}
