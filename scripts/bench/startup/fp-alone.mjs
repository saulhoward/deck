// Time the implementation fingerprint alone, in a fresh process, with the arguments the runtime passes.
// usage: node scripts/bench/startup/fp-alone.mjs ROOT NATIVE [MODE]
// ROOT holds package.json, runtime/dist and node_modules. NATIVE is the real deck executable, which
// is bin/.deck-wrapped in the package. Run it with the Node the runtime uses: DECK_NODE in the package.
import { realpath } from "node:fs/promises";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const [root, native, mode = "--mock"] = process.argv.slice(2);
if (!root || !native) throw new Error("usage: fp-alone.mjs ROOT NATIVE [MODE]");
const real = await realpath(root);
const { fingerprintImplementation } = await import(pathToFileURL(join(real, "runtime/dist/compatibility.js")).href);
const start = performance.now(); const before = process.resourceUsage();
const digest = await fingerprintImplementation({ root: real, native, entry: join(real, "runtime/dist/main.js"), mode });
const after = process.resourceUsage();
console.log(JSON.stringify({
  ms: Math.round(performance.now() - start), cpuUserMs: Math.round((after.userCPUTime - before.userCPUTime) / 1000),
  cpuSysMs: Math.round((after.systemCPUTime - before.systemCPUTime) / 1000), digest,
}));
