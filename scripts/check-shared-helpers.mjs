// Fail when code re-implements an invariant that already has one owner.
// Each rule names the owner. Its allowlist holds the exact files that may
// still match, each with the reason, and an entry that stops matching fails
// too, so the list only shrinks. It also holds each runtime/src file's count
// of `any` types to scripts/any-allowlist.json, and resolves every doc link
// with scripts/check-doc-links.mjs. Files .gitattributes marks generated are
// skipped. Run from the repository root: node scripts/check-shared-helpers.mjs
import { readdirSync, readFileSync } from "node:fs";
import { basename, join } from "node:path";
import { checkLinks, readDocs } from "./check-doc-links.mjs";

const isTest = path => /(?:^|[._-])test(?:[._-]|$)/.test(basename(path));
const isZig = path => /^src\/.*\.zig$/.test(path);
const isRuntime = path => /^runtime\/src\/.*\.ts$/.test(path);
const isDeck = path => isZig(path) || isRuntime(path);
// Test files, and the scripts/ drivers that Nix runs inside its sandbox.
const testCode = path => /\.(zig|ts|mjs|js|py|sh)$/.test(path) && (isTest(path) || path.startsWith("scripts/"));

// A rule with `tests: false` skips test files and top-level Zig test blocks,
// which zig fmt keeps between `test` and `}` at column 0.

// Hub command names come from the command table, so the rule follows it.
const commandName = `["'\`](?:${Object.keys(JSON.parse(readFileSync(new URL("../contracts/wire.schema.json", import.meta.url), "utf8")).commands).join("|")})["'\`]`;

export const rules = [
  {
    name: "pi-id-bound",
    pattern: /9_?007_?199_?254_?740_?99[12]|MAX_SAFE_INTEGER|maxInt\(u53\)|isSafeInteger\(Number\(|\^\[1-9\]\\d/,
    scope: isDeck,
    tests: false,
    message: "Check Pi IDs with the generated validPiId. The 2^53-1 bound lives only in contracts/wire.schema.json (ChatId, format safe-integer).",
    allow: {
      "runtime/src/agent-names.ts": "name sequence cursors, not IDs",
      "runtime/src/deck.ts": "MCP grant revision",
      "runtime/src/mcp-contracts.ts": "MCP JSON numbers",
      "runtime/src/native-contracts.ts": "cancellation IDs, which also allow 2^63..2^64-1",
      "src/mcp_schema.zig": "MCP JSON numbers",
      "src/mcp_stdio.zig": "MCP JSON-RPC error codes",
      "src/native_contracts.zig": "cancellation IDs, which also allow 2^63..2^64-1",
      "src/rex_inspect.zig": "Rex API revision and record revision",
      "src/tui_bridge.zig": "entry i64 IDs",
      "src/tui_message_content.zig": "entry i64 IDs",
    },
  },
  {
    name: "atomic-write",
    pattern: /\.tmp["'`]/,
    scope: isDeck,
    tests: false,
    message: "Write durable files with Native.atomicWrite in src/native.zig (Publish.create for create-only). runtime/src has no shared helper yet, so do not add another copy.",
    allow: {
      "src/native.zig": "the owner",
      "runtime/src/agent-storage.ts": "TypeScript copy",
      "runtime/src/backup.ts": "TypeScript copy",
      "runtime/src/credentials.ts": "TypeScript copy",
      "runtime/src/drafts.ts": "TypeScript copy",
      "runtime/src/launcher-drafts.ts": "TypeScript copy",
      "runtime/src/worker-upgrade.ts": "TypeScript copy",
    },
  },
  {
    name: "frame",
    pattern: /(?:read|write)Int\(u32\b[^;]*\.big\b|(?:read|write)UInt32BE\(/,
    scope: path => isZig(path) || (isRuntime(path) && !isTest(path)),
    tests: true,
    message: "Encode and decode u32 big-endian frames with src/frame.zig, or runtime/src/protocol.ts in TypeScript.",
    allow: {
      "src/frame.zig": "the owner",
      "runtime/src/protocol.ts": "the TypeScript owner",
    },
  },
  {
    name: "rex-cli",
    pattern: /--autostart=false/,
    scope: isDeck,
    tests: false,
    message: "Build Rex invocations with rex_cli.argv or rex_cli.run in src/rex_cli.zig.",
    allow: { "src/rex_cli.zig": "the owner" },
  },
  {
    name: "writer-lock",
    pattern: /\b[fl]?stat(?:Sync)?\(.*(?:writer[. ]lock|\block)|(?:writer[. ]lock|\block).*\b[fl]?stat(?:Sync)?\(/i,
    scope: isRuntime,
    tests: false,
    message: "Verify the inherited writer lock with verifyWriterLock in runtime/src/writer-lock.ts.",
    allow: { "runtime/src/writer-lock.ts": "the owner" },
  },
  {
    name: "command-list",
    // Two command names as neighbouring elements: an array or set, a union
    // type, or a chain of comparisons such as `=== "a" || x === "b"` or
    // `eql(u8, x, "a") or eql(u8, x, "b")`.
    pattern: new RegExp(`${commandName}\\s*[,|]\\s*${commandName}|${commandName}\\)?\\s*(?:\\|\\||&&|\\bor\\b|\\band\\b)\\s*!?[\\w.]*(?:\\(u8, [\\w.]+, |\\s*[!=]==?\\s*)${commandName}`),
    scope: isDeck,
    tests: false,
    message: "List hub commands only in the commands table in contracts/wire.schema.json. Read a column from the generated commands (TypeScript) or command_info (Zig), and put a command's own rules in command-semantics.ts or command_semantics.zig.",
    allow: {
      "runtime/src/tui-session.ts": "Pick<HistoryPage, ...> names page fields that share command names",
    },
  },
  {
    name: "host-binary",
    pattern: /(?:["'`]|.#!)(?:\/usr)?\/bin\/(?!sh\b)/,
    scope: testCode,
    tests: true,
    message: "Nix runs tests with only /bin/sh and declared build inputs. Call the tool by name from PATH and add it to nix/deck.nix.",
    allow: {
      "runtime/src/agent-here-rex-native.test.ts": "skips without DECK_TEST_REX_FORWARD; login variants are darwin-only",
      "runtime/src/agent-startup.test.ts": "skips without DECK_TEST_REX_FORWARD",
      "src/rex_forward_test.zig": "skips without DECK_TEST_REX_FORWARD",
      "scripts/check-shared-helpers.test.mjs": "violations this check must catch, never run",
      "scripts/rex-here-pty-test.py": "run by hand, never by a Nix check",
      "scripts/test-runtime.mjs": "best-effort darwin watchdog sample; a failed spawn is ignored",
    },
  },
  {
    name: "test-harness",
    pattern: /\.testHarness\b/,
    scope: isRuntime,
    tests: false,
    message: "Read Pi state through a DeckRuntime method. DeckRuntime.testHarness exists only for tests that need Pi internals.",
    allow: {},
  },
];

// files: [{ path, text }] relative to the repository root.
export function checkRules(files) {
  const errors = [];
  for (const rule of rules) {
    const matched = new Set();
    for (const { path, text } of files) {
      if (!rule.scope(path) || (!rule.tests && isTest(path))) continue;
      let inTest = false;
      text.split("\n").forEach((line, index) => {
        if (isZig(path) && /^test\b/.test(line)) inTest = true;
        const skip = inTest && !rule.tests;
        if (inTest && line === "}") inTest = false;
        if (skip || !rule.pattern.test(line)) return;
        matched.add(path);
        if (!Object.hasOwn(rule.allow, path)) errors.push(`${path}:${index + 1}: [${rule.name}] ${rule.message}`);
      });
    }
    for (const path of Object.keys(rule.allow)) {
      if (!matched.has(path)) errors.push(`${path}: [${rule.name}] allowlisted but no longer matches. Remove it from the rule in scripts/check-shared-helpers.mjs.`);
    }
  }
  return errors;
}

// `any` as a type: `: any`, `as any`, `<any>`, `Promise<any>`, `Record<K, any>`
// and `any[]`, outside strings and comments.
const anyType = /:\s*any\b|\bas\s+any\b|<\s*any\s*[>,]|,\s*any\s*>|\bany\[\]/g;
export function countAny(text) {
  const code = text.replace(/"(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|`(?:[^`\\]|\\.)*`|\/\*[\s\S]*?\*\/|\/\/.*/g, "");
  return code.match(anyType)?.length ?? 0;
}

// limits: the checked-in per-file counts. A count above its limit, or any
// count in a file without one, fails. A count below its limit is a note.
export function checkAny(files, limits) {
  const errors = [], notes = [];
  const counts = new Map(files.filter(({ path }) => isRuntime(path) && !isTest(path)).map(({ path, text }) => [path, countAny(text)]));
  for (const [path, count] of counts) {
    const limit = limits[path] ?? 0;
    if (count > limit) errors.push(`${path}: [any] ${count} uses of any as a type, above the limit of ${limit} in scripts/any-allowlist.json. Use a generated type, or unknown and a guard.`);
  }
  for (const [path, limit] of Object.entries(limits)) {
    const count = counts.get(path) ?? 0;
    if (count < limit) notes.push(`${path}: [any] ${count} uses of any as a type, below the limit of ${limit}. Lower it in scripts/any-allowlist.json.`);
  }
  return { errors, notes };
}

function generated() {
  return new Set(readFileSync(".gitattributes", "utf8").split("\n")
    .map(line => line.trim().split(/\s+/)).filter(([path, ...attributes]) => path && attributes.includes("linguist-generated=true"))
    .map(([path]) => path));
}

export function readTree(roots) {
  const skip = generated();
  return roots.flatMap(root => readdirSync(root, { recursive: true, withFileTypes: true })
    .filter(entry => entry.isFile())
    .map(entry => join(entry.parentPath, entry.name))
    .filter(path => !skip.has(path) && !path.includes("__pycache__"))
    .map(path => ({ path, text: readFileSync(path, "utf8") })));
}

if (import.meta.main) {
  const files = readTree(["src", "runtime/src", "scripts"]);
  const any = checkAny(files, JSON.parse(readFileSync("scripts/any-allowlist.json", "utf8")));
  const docs = readDocs();
  const errors = [...checkRules(files), ...any.errors, ...checkLinks(docs)];
  for (const note of any.notes) console.log(note);
  for (const error of errors) console.error(error);
  if (errors.length) process.exit(1);
  console.log(`shared helpers: ${rules.length} rules, the any limits and links in ${docs.size} docs pass`);
}
