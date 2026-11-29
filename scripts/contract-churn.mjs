import { execFileSync, spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { compileSchema } from "./generate-contracts.mjs";

// Generated lines changed by small schema edits. Stable validator names keep
// this proportional to the edit instead of renumbering the rest of the file.
export const edits = {
  "new definition": (schema) => { schema.$defs = { ChurnProbe: { type: "object", properties: { id: { $ref: "#/$defs/PiId" }, note: { type: "string", maxLength: 7 } }, required: ["id"], additionalProperties: false }, ...schema.$defs }; },
  "new property": (schema) => { schema.$defs.StatusArgs.properties.churnProbe = { type: "string", maxLength: 7 }; },
};

function render(schema) {
  const output = compileSchema(schema);
  return { ts: output.ts, zig: execFileSync("zig", ["fmt", "--stdin"], { input: output.zig, encoding: "utf8" }) };
}

export function churn(schema) {
  const directory = mkdtempSync(join(tmpdir(), "deck-contract-churn-"));
  try {
    const base = render(schema); const result = {};
    for (const [name, edit] of Object.entries(edits)) {
      const copy = structuredClone(schema); edit(copy); const next = render(copy);
      result[name] = {};
      for (const language of ["zig", "ts"]) {
        const [before, after] = [join(directory, `before.${language}`), join(directory, `after.${language}`)];
        writeFileSync(before, base[language]); writeFileSync(after, next[language]);
        const lines = spawnSync("diff", [before, after], { encoding: "utf8" }).stdout.split("\n");
        const [added, removed] = [">", "<"].map((mark) => lines.filter((line) => line.startsWith(`${mark} `)).length);
        result[name][language] = { added, removed };
      }
    }
    return result;
  } finally { rmSync(directory, { recursive: true, force: true }); }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const schema = JSON.parse(readFileSync(new URL("../contracts/wire.schema.json", import.meta.url), "utf8"));
  for (const [name, counts] of Object.entries(churn(schema))) console.log(`${name}: ${Object.entries(counts).map(([language, { added, removed }]) => `${language} +${added} -${removed}`).join(", ")}`);
}
