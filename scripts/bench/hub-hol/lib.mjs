// Shared helpers: the real Deck client path (runtime/dist/hub-client.js) against a scratch hub.
// HOL_DIR holds the scratch state and output, HOL_PORT is the scratch hub's port.
import { hubCommand } from "../../../runtime/dist/hub-client.js";
import { readFileSync } from "node:fs";
import { execSync } from "node:child_process";
import { tmpdir } from "node:os";
import { join } from "node:path";
export const PORT = Number(process.env.HOL_PORT ?? 52971);
export const DIR = process.env.HOL_DIR ?? join(tmpdir(), "deck-hub-hol");
export const DATA = join(DIR, "data");
export const ids = () => JSON.parse(readFileSync(join(DATA, "ids.json"), "utf8"));
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
export const now = () => performance.now();
// Returns {ok, ms, start, end, err?}; never throws.
export async function timed(command, args, hubId) {
  const start = now();
  try { const result = await hubCommand(PORT, command, args, hubId); return { ok: true, start, end: now(), ms: now() - start, result }; }
  catch (e) { const end = now(); return { ok: false, start, end, ms: end - start, err: `${e?.constructor?.name}: ${e?.message}`.slice(0, 200) }; }
}
export function pct(xs, p) { if (!xs.length) return NaN; const s = [...xs].sort((a, b) => a - b); return s[Math.min(s.length - 1, Math.floor(p / 100 * s.length))]; }
export const uptime = () => execSync("uptime").toString().trim();
export const load1 = (u) => Number(u.match(/load averages?: ([\d.]+)/)[1]);
