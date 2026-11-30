// Resolve every relative Markdown link, and its #anchor, the way GitHub does.
// Links inside code fences and inline code are skipped. Run from the
// repository root: node scripts/check-doc-links.mjs
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { dirname, join, normalize } from "node:path";

// The text's lines with code fences blanked, so line numbers are kept.
export function outsideFences(text) {
  let fence = null;
  return text.split("\n").map(line => {
    const marker = line.match(/^ {0,3}(`{3,}|~{3,})/)?.[1];
    if (marker && (!fence || (marker[0] === fence[0] && marker.length >= fence.length))) { fence = fence ? null : marker; return ""; }
    return fence ? "" : line;
  });
}

// github-slugger: lowercase, keep letters, marks, numbers, _, space and -,
// then turn spaces into -. A repeated slug gets -1, -2 and so on.
export function anchors(text) {
  const occurrences = new Map(), result = new Set();
  for (const line of outsideFences(text)) {
    for (const [, id] of line.matchAll(/<a\s+(?:id|name)="([^"]+)"/g)) result.add(id);
    const heading = line.match(/^ {0,3}#{1,6}\s+(.*?)(?:\s+#+)?\s*$/)?.[1];
    if (heading === undefined) continue;
    const words = heading.replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1").replace(/<[^>]+>/g, "");
    const original = words.toLowerCase().replace(/[^\p{L}\p{M}\p{N}\p{Pc} -]/gu, "").replaceAll(" ", "-");
    let slug = original;
    while (occurrences.has(slug)) {
      occurrences.set(original, occurrences.get(original) + 1);
      slug = `${original}-${occurrences.get(original)}`;
    }
    occurrences.set(slug, 0);
    result.add(slug);
  }
  return result;
}

// Link targets on one line, ignoring inline code.
export const links = line => [...line.replace(/(`+)(?:(?!\1).)+?\1/g, "")
  .matchAll(/\]\(\s*<?([^)\s>]+)>?(?:\s+"[^"]*")?\s*\)/g)].map(match => match[1]);

// files: Map from repository path to the text of every Markdown file to check.
// exists(path) answers for targets that are not in files.
export function checkLinks(files, exists = path => existsSync(path)) {
  const errors = [], cache = new Map();
  const anchorsOf = path => { if (!cache.has(path)) cache.set(path, anchors(files.get(path))); return cache.get(path); };
  for (const [path, text] of files) outsideFences(text).forEach((line, index) => {
    for (const link of links(line)) {
      if (/^[a-z][a-z0-9+.-]*:/i.test(link)) continue;
      const [target, anchor] = link.split("#", 2);
      const resolved = target ? normalize(join(dirname(path), decodeURIComponent(target))) : path;
      const where = `${path}:${index + 1}: ${link}`;
      if (!files.has(resolved) && !exists(resolved)) errors.push(`${where} names a missing file`);
      else if (anchor !== undefined && resolved.endsWith(".md") && !files.has(resolved)) errors.push(`${where} names an anchor in a file this check does not read`);
      else if (anchor !== undefined && resolved.endsWith(".md") && !anchorsOf(resolved).has(decodeURIComponent(anchor))) errors.push(`${where} names a missing anchor`);
    }
  });
  return errors;
}

export function readDocs() {
  const docs = readdirSync("docs", { recursive: true }).filter(name => name.endsWith(".md")).map(name => join("docs", name));
  return new Map(["README.md", "CLAUDE.md", ...docs].filter(path => existsSync(path)).map(path => [path, readFileSync(path, "utf8")]));
}

if (import.meta.main) {
  const files = readDocs();
  const errors = checkLinks(files);
  for (const error of errors) console.error(error);
  if (errors.length) process.exit(1);
  console.log(`doc links: ${files.size} files pass`);
}
