// Conservative startup compatibility, not code attestation or a settings snapshot.
import { createHash } from "node:crypto";
import { createReadStream } from "node:fs";
import { lstat, readFile, readdir, realpath, stat, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { defineDoc, type Harness, type Storage } from "@earendil-works/pi-durable";
import type { ProviderMode } from "./providers.js";

export const unfinishedTasks = ["pending", "running", "waiting", "sleeping", "completing"] as const;
export const unfinishedSubmissions = ["queued", "placed"] as const;

export const ImplementationDoc = defineDoc<{ digest: string }>({
  kind: "deck.implementation", version: 1, scope: "session",
  initial: () => ({ digest: "" }), checkpointWhen: () => true,
});
export class CompatibilityError extends Error {
  constructor(format = false) { super(format ? "Unsupported Deck implementation stamp; use the original build and a tested store migration. No work was resumed." : "Unfinished work requires the original Deck implementation; restart that build to drain it, or explicitly discard it with deck serve --force. No work was resumed."); }
}
export function bindImplementation(code: string, nativeTools: boolean): string {
  if (!/^[a-f0-9]{64}$/.test(code)) throw new Error("Invalid implementation identity");
  return createHash("sha256").update(JSON.stringify({ version: 1, code, nativeTools })).digest("hex");
}

// Read only, BEFORE Harness.open can normalize running tasks/restart counters.
// Caller owns the writer lock and has exposed no admission handles. Public Pi
// storage reads are bounded; never write Pi tables or keep a second work list.
export async function checkCompatibility(storage: Storage, digest: string): Promise<void> {
  if (!/^[a-f0-9]{64}$/.test(digest)) throw new Error("Invalid implementation identity");
  if (await savedImplementation(storage) !== digest) await requireIdleStorage(storage);
}
export async function savedImplementation(storage: Storage): Promise<string | undefined> {
  const record = await storage.findDocument({ kind: ImplementationDoc.definition.kind, scope: { kind: "session" } }, "current", context);
  if (!record) return undefined;
  const saved = await storage.document(record.id, "current", context);
  if (!saved || saved.version !== 1 || typeof saved.value.digest !== "string" || !/^[a-f0-9]{64}$/.test(saved.value.digest)) throw new CompatibilityError(true);
  return saved.value.digest;
}
// Global, canonical drainage check; no selected-chat activity sample or Harness
// opening (which could normalize/resume work) may stand in for this predicate.
export async function requireIdleStorage(storage: Storage): Promise<void> {
  for (const status of unfinishedTasks) {
    if ((await storage.scanTasks({ status }, 1, undefined, context)).items.length) throw new CompatibilityError();
  }
  for (const status of unfinishedSubmissions) {
    if ((await storage.scanSubmissions({ status }, 1, undefined, context)).items.length) throw new CompatibilityError();
  }
}
export async function stampImplementation(harness: Harness, digest: string): Promise<void> {
  await harness.commit(async (tx) => { (await tx.doc(ImplementationDoc)).digest = digest; }, context);
}

type PackageInfo = { name?: string; version?: string; dependencies?: Record<string, string>; optionalDependencies?: Record<string, string>; peerDependencies?: Record<string, string>; peerDependenciesMeta?: Record<string, { optional?: boolean }> };
const applicationRoot = fileURLToPath(new URL("../../", import.meta.url));
let defaultCode: Promise<string> | undefined;
export function defaultImplementation(): Promise<string> { return defaultCode ??= fingerprintImplementation(); }

type Inputs = { root?: string; node?: string; native?: string; entry?: string };
export async function fingerprintImplementation({ mode = "embedded", ...inputs }: Inputs & { mode?: string } = {}): Promise<string> {
  return digest((await measure(inputs)).measured, mode);
}
const digest = (measured: object, mode: string) => createHash("sha256").update(JSON.stringify({ version: 1, mode, ...measured })).digest("hex");

// Paths are not hashed: a byte-identical package can be relocated. Hash actual
// declared production/peer/optional dependency contents, including lazy assets,
// rather than treating a version string or lockfile as proof of installed bytes.
// Also return the directories read, which the Nix build checks are in the store.
async function measure({ root = applicationRoot, node = process.execPath, native, entry }: Inputs) {
  let files = 0; let bytes = 0;
  const hashFile = async (path: string) => {
    const info = await stat(path);
    if (!info.isFile() || ++files > 20_000 || (bytes += info.size) > 512 * 1024 * 1024) throw new Error("Implementation exceeds fingerprint limits");
    const hash = createHash("sha256");
    if (info.size <= 1024 * 1024) hash.update(await readFile(path));
    else for await (const chunk of createReadStream(path)) hash.update(chunk);
    return hash.digest("hex");
  };
  const hashTree = async (path: string, runtime = false) => {
    const hash = createHash("sha256");
    const walk = async (directory: string, relative: string): Promise<void> => {
      const entries = (await readdir(directory, { withFileTypes: true })).filter((entry) => entry.name !== "node_modules" && !(runtime && entry.name.includes(".test."))).sort((a, b) => a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
      // Bounded file concurrency, deterministic hashing order. Finish each batch
      // before walking directories, so nesting cannot multiply open handles.
      for (let index = 0; index < entries.length; index += 16) {
        const batch = entries.slice(index, index + 16);
        const digests = await Promise.all(batch.map((entry) => entry.isFile() ? hashFile(join(directory, entry.name)) : undefined));
        for (const [offset, entry] of batch.entries()) {
          const name = relative ? `${relative}/${entry.name}` : entry.name;
          if (entry.isDirectory()) { hash.update(JSON.stringify(["directory", name])); await walk(join(directory, entry.name), name); }
          else if (entry.isFile()) hash.update(JSON.stringify(["file", name, digests[offset]]));
          else throw new Error("Unsupported implementation file type"); // No arbitrary asset-directory symlink traversal.
        }
      }
    };
    await walk(path, ""); return hash.digest("hex");
  };
  const manifest = async (path: string) => JSON.parse(await readFile(join(path, "package.json"), "utf8")) as PackageInfo;
  const locate = async (from: string, name: string) => {
    if (!/^(?:@[a-zA-Z0-9._-]+\/)?[a-zA-Z0-9._-]+$/.test(name) || name === "." || name === "..") throw new Error("Invalid dependency name");
    for (let directory = from;; directory = dirname(directory)) {
      const candidate = join(directory, "node_modules", name);
      try { await stat(join(candidate, "package.json")); return await realpath(candidate); }
      catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
      if (dirname(directory) === directory) return undefined;
    }
  };
  const seen = new Map<string, number>();
  const packages: { name: string; version: string; content: string; dependencies: [string, number | null][] }[] = [];
  const dependencies = async (path: string, info: PackageInfo): Promise<[string, number | null][]> => {
    const names = Object.keys({ ...info.dependencies, ...info.peerDependencies, ...info.optionalDependencies }).sort();
    const result: [string, number | null][] = [];
    for (const name of names) {
      const found = await locate(path, name);
      const optional = Object.hasOwn(info.optionalDependencies ?? {}, name) || (!Object.hasOwn(info.dependencies ?? {}, name) && info.peerDependenciesMeta?.[name]?.optional);
      if (!found && !optional) throw new Error("Missing implementation dependency");
      result.push([name, found ? await visit(found) : null]);
    }
    return result;
  };
  const visit = async (path: string): Promise<number> => {
    const previous = seen.get(path); if (previous !== undefined) return previous;
    if (seen.size >= 1000) throw new Error("Implementation exceeds package limit");
    const id = packages.length; seen.set(path, id);
    const info = await manifest(path);
    const record = { name: info.name ?? "", version: info.version ?? "", content: await hashTree(path), dependencies: [] as [string, number | null][] };
    packages.push(record); record.dependencies = await dependencies(path, info); return id;
  };
  root = await realpath(root);
  const roots = await dependencies(root, await manifest(root));
  const runtime = join(root, "runtime", "dist");
  const measured = {
    platform: process.platform, arch: process.arch, nodeVersion: process.version,
    node: await hashFile(node), native: native ? await hashFile(native) : null, entry: entry ? await hashFile(entry) : null,
    runtime: await hashTree(runtime, true), roots, packages,
  };
  return { measured, directories: [runtime, ...seen.keys()] };
}

// An installed Nix package carries the build's digests of its exact store
// paths, at <package of the native binary>/share/deck/implementation.json.
// Startup reads them only when the root, Node, native binary, entry and the
// record itself all resolve to immutable store paths that match the record.
// Anything else, including a missing or malformed record, hashes every byte:
// hashing is always a complete proof, so a doubtful record costs time only.
const store = "/nix/store/";
const recordedModes: Record<ProviderMode, true> = { "--mock": true, "--chatgpt": true, "--api-key": true };
const recordFile = (native: string) => join(native.split("/").slice(0, 4).join("/"), "share", "deck", "implementation.json");
type Paths = { root: string; node: string; native: string; entry: string };

export async function startupImplementation({ root = applicationRoot, node = process.execPath, native, entry, mode }: Inputs & { native: string; entry: string; mode: ProviderMode }): Promise<{ code: string; recorded: boolean }> {
  const code = await recorded({ root, node, native, entry }, mode).catch(() => undefined);
  return code ? { code, recorded: true } : { code: await fingerprintImplementation({ root, node, native, entry, mode }), recorded: false };
}
async function recorded(paths: Paths, mode: ProviderMode): Promise<string | undefined> {
  const [root, node, native, entry] = await Promise.all([paths.root, paths.node, paths.native, paths.entry].map(immutable));
  const file = native && await immutable(recordFile(native));
  if (!root || !node || !entry || !file) return undefined;
  const record = JSON.parse(await readFile(file, "utf8")) as { version?: unknown; paths?: Partial<Paths>; digests?: Record<string, unknown> };
  const code = record.digests && Object.hasOwn(record.digests, mode) ? record.digests[mode] : undefined;
  const same = record.paths?.root === root && record.paths.node === node && record.paths.native === native && record.paths.entry === entry;
  return record.version === 1 && same && typeof code === "string" && /^[a-f0-9]{64}$/.test(code) ? code : undefined;
}
// Nix makes every file of a registered store path read-only and owned by root
// (or the daemon's user). Accept a realpath in the store only when each
// component from the store entry down is read-only and owned by another user.
// A path still being built, a single-user store and a root-run hub all hash.
async function immutable(path: string): Promise<string | undefined> {
  const real = await realpath(path);
  if (!real.startsWith(store)) return undefined;
  let component = store.slice(0, -1);
  for (const part of real.slice(store.length).split("/")) {
    component = `${component}/${part}`;
    const info = await lstat(component);
    if (info.uid === process.geteuid!() || info.mode & 0o222) return undefined;
  }
  return real;
}

// Nix build step: write the record for the package that holds `native`. Every
// directory hashed must be in the store too, or the record would vouch for
// bytes that can still change after the build.
export async function recordImplementation(native: string): Promise<void> {
  const paths: Paths = { root: await realpath(applicationRoot), node: await realpath(process.execPath), native: await realpath(native), entry: await realpath(join(applicationRoot, "runtime", "dist", "main.js")) };
  const { measured, directories } = await measure(paths);
  for (const path of [...Object.values(paths), ...await Promise.all(directories.map((directory) => realpath(directory)))]) {
    if (!path.startsWith(store)) throw new Error(`Implementation path outside the Nix store: ${path}`);
  }
  const digests = Object.fromEntries(Object.keys(recordedModes).map((mode) => [mode, digest(measured, mode)]));
  await writeFile(recordFile(paths.native), JSON.stringify({ version: 1, paths, digests }));
}
