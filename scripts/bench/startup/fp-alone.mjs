// Time the implementation fingerprint alone, in a fresh process, with the arguments the runtime passes:
// the full hash, then startupImplementation, which reads an installed package's build record instead.
// usage: node scripts/bench/startup/fp-alone.mjs ROOT NATIVE [MODE]
// ROOT holds package.json, runtime/dist and node_modules. NATIVE is the real deck executable, which
// is bin/.deck-wrapped in the package. Run it with the Node the runtime uses: DECK_NODE in the package.
import { realpath } from "node:fs/promises";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const [root, native, mode = "--mock"] = process.argv.slice(2);
if (!root || !native) throw new Error("usage: fp-alone.mjs ROOT NATIVE [MODE]");
const real = await realpath(root);
const { fingerprintImplementation, startupImplementation } = await import(pathToFileURL(join(real, "runtime/dist/compatibility.js")).href);
const inputs = { root: real, native, entry: join(real, "runtime/dist/main.js"), mode };
const time = async (work) => {
  const start = performance.now(); const before = process.resourceUsage();
  const result = await work(); const after = process.resourceUsage();
  return { ms: Math.round(performance.now() - start), cpuUserMs: Math.round((after.userCPUTime - before.userCPUTime) / 1000), cpuSysMs: Math.round((after.systemCPUTime - before.systemCPUTime) / 1000), result };
};
console.log(JSON.stringify({ startup: await time(() => startupImplementation(inputs)), hashed: await time(() => fingerprintImplementation(inputs)) }));
