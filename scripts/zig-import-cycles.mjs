// Print every import cycle among src/*.zig: strongly connected components
// (Tarjan) of the graph whose edges are literal @import("x.zig") calls.
// Usage: node scripts/zig-import-cycles.mjs [file-prefix ...]
// With prefixes, only cycles touching a matching file count. Exit 1 if any.
import { readdirSync, readFileSync } from "node:fs";

const dir = new URL("../src/", import.meta.url);
const files = readdirSync(dir).filter(name => name.endsWith(".zig"));
const edges = new Map(files.map(name => {
  const text = readFileSync(new URL(name, dir), "utf8");
  const targets = [...text.matchAll(/@import\("([\w.]+\.zig)"\)/g)].map(match => match[1]).filter(target => files.includes(target));
  return [name, [...new Set(targets)]];
}));

let next = 0;
const index = new Map(), low = new Map(), stack = [], onStack = new Set(), components = [];
function connect(node) {
  index.set(node, next); low.set(node, next); next += 1;
  stack.push(node); onStack.add(node);
  for (const target of edges.get(node)) {
    if (!index.has(target)) { connect(target); low.set(node, Math.min(low.get(node), low.get(target))); }
    else if (onStack.has(target)) low.set(node, Math.min(low.get(node), index.get(target)));
  }
  if (low.get(node) !== index.get(node)) return;
  const component = [];
  let member;
  do { member = stack.pop(); onStack.delete(member); component.push(member); } while (member !== node);
  if (component.length > 1 || edges.get(node).includes(node)) components.push(component.sort());
}
for (const name of files) if (!index.has(name)) connect(name);

const prefixes = process.argv.slice(2);
const cycles = components.filter(component => prefixes.length === 0 || component.some(name => prefixes.some(prefix => name.startsWith(prefix))));
for (const component of cycles) console.log(`cycle (${component.length}): ${component.join(" ")}`);
console.log(`${cycles.length} cycle(s) among ${files.length} files`);
process.exit(cycles.length === 0 ? 0 : 1);
