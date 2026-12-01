// Private child entry point. Only Zig opens/owns the inherited writer lock.
import { fstatSync } from "node:fs";
import { Socket } from "node:net";
import { basename, dirname, join } from "node:path";
import { CompatibilityError, startupImplementation } from "./compatibility.js";
import { startupProviders } from "./providers.js";
import { DeckError, DeckRuntime } from "./deck.js";
import { PipeFiles } from "./host-files.js";
import { serveAutomaticWorkerClients } from "./remote-clients.js";
import { parseRexRoutes, RexRoutedFiles } from "./rex-routes.js";
import { loadCatalog } from "./mcp-tools.js";
import { serveIpc } from "./ipc.js";
import { serveWorkerHandoffs } from "./worker-handoff.js";
import { verifyWriterLock } from "./writer-lock.js";

// The hub's command pipes after stdin and stdout, as "read,write" descriptor
// pairs. Each carries one exchange at a time, so the hub runs eight at once.
function commandFds(list: string | undefined, reserved: number[]): number[] {
  const fds = list ? list.split(",").map(Number) : [];
  const distinct = new Set([...reserved, ...fds]).size === reserved.length + fds.length;
  if (fds.length % 2 || !distinct || !fds.every((fd) => Number.isSafeInteger(fd) && fd >= 3 && fstatSync(fd).isFIFO())) throw new Error("Runtime must be launched by deck serve");
  return fds;
}

async function main() {
  const [path, machineId, cwd, descriptor, mode, modelId, readFd, writeFd, controlFd, nativeExecutable, mcpCatalogPath, automaticJson, commandList] = process.argv.slice(2);
  const lockFd = Number(descriptor);
  if (!nativeExecutable || !path || !machineId || !cwd || !Number.isSafeInteger(lockFd) || lockFd < 3 || (mode !== "--mock" && mode !== "--chatgpt" && mode !== "--api-key" && mode !== "--auto")) throw new Error("Runtime must be launched by deck serve");
  if (!verifyWriterLock(dirname(path), lockFd)) throw new Error("Missing inherited writer lock");
  // Upstream's callback bind override must not expose a public listener.
  process.env.PI_OAUTH_CALLBACK_HOST = "127.0.0.1";
  const provider = await startupProviders(mode, join(dirname(path), "auth.json"), machineId, modelId || undefined);
  process.stderr.write(`deck: authentication ${provider.mode === "--mock" ? "mock" : provider.mode === "--api-key" ? "API key (billable)" : "ChatGPT OAuth"}\n`);
  const reserved = [lockFd, Number(readFd), Number(writeFd), Number(controlFd)];
  const command = commandFds(commandList, reserved);
  const automatic = automaticJson ? parseRexRoutes(automaticJson, machineId, [...reserved, ...command]) : undefined;
  const local = readFd && writeFd ? new PipeFiles(Number(readFd), Number(writeFd), controlFd ? Number(controlFd) : undefined) : undefined;
  if (automatic && !local) throw new Error("Remote routing requires the native launcher");
  let files: PipeFiles | RexRoutedFiles | undefined = local;
  let automaticFiles: RexRoutedFiles | undefined;
  try {
    if (automatic) files = automaticFiles = new RexRoutedFiles(machineId, local!, automatic);
  }
  catch (error) { await local?.close(); throw error; }
  let runtime: DeckRuntime | undefined;
  const clients: ReturnType<typeof serveAutomaticWorkerClients>[] = [];
  let closing = false;
  let commands: { input: Socket; output: Socket }[] = [];
  const closeCommands = () => { process.stdin.destroy(); for (const pipe of commands) { pipe.input.destroy(); pipe.output.destroy(); } };
  const shutdown = async () => {
    if (closing) return;
    closing = true;
    closeCommands();
    for (const client of clients) client.close();
    await provider.login?.close();
    await runtime?.close();
    await files?.close();
    // Keep lockFd open until process exit, including startup/shutdown failures.
  };
  process.once("SIGTERM", () => { void shutdown().then(() => process.exit(0)); });
  process.once("SIGINT", () => { void shutdown().then(() => process.exit(0)); });
  try {
    const implementation = await startupImplementation({ native: nativeExecutable, entry: process.argv[1]!, mode: provider.mode });
    process.stderr.write(`deck: implementation ${implementation.recorded ? "from the build record" : "hashed"}\n`);
    runtime = await DeckRuntime.open(path, {
      ...(automatic?.hubId ? { expectedHubId: automatic.hubId } : {}),
      ...(mcpCatalogPath ? {mcpCatalog:await loadCatalog(mcpCatalogPath,machineId)} : {}),
      models: provider.models, model: provider.model, admissionGuard: provider.guard, validateSavedModels: true,
      authentication: provider.mode === "--mock" ? "mock" : provider.mode === "--api-key" ? "api_key" : "chatgpt_oauth",
      implementation: implementation.code,
      rexClient: basename(nativeExecutable) === ".deck-wrapped" ? join(dirname(nativeExecutable), "deck") : nativeExecutable,
      binding: { machineId, cwd }, environment: () => undefined, ...(files ? { hostFiles: files } : {}),
    });
    // A failed Harness closes itself. Do not leave a live command process/listener
    // around a dead store. Never echo the failure payload (it can contain input).
    void runtime.closed.then((end) => {
      if (end.reason === "failed") {
        process.stderr.write("deck runtime: store failed; stopping writer\n");
        // The store has already closed. Do not wait on unrelated admission guards.
        closing = true; closeCommands();
        void (async () => {
          try { await provider.login?.close(); }
          finally { await files?.close(); process.exit(1); }
        })();
      }
    });
    for (const handoff of automatic?.handoffs ?? []) {
      automaticFiles!.restoreHandoff(handoff.plan);
      await runtime.pauseWorker(handoff.plan.machineId, handoff.plan.id);
    }
    if (automatic?.handoffReadFd !== undefined) clients.push(serveWorkerHandoffs(runtime, automaticFiles!, automatic.handoffReadFd, automatic.handoffWriteFd!));
    for (const [index, slot] of (automatic?.slots ?? []).entries()) clients.push(serveAutomaticWorkerClients(runtime, slot.clientReadFd, slot.clientWriteFd, registration => automaticFiles!.register(index, registration), () => automaticFiles!.registration(index)));
    // Open the extra pipes only now: a reading socket would keep a failed startup alive.
    commands = command.flatMap((fd, i) => i % 2 ? [] : [{ input: new Socket({ fd, readable: true, writable: false }), output: new Socket({ fd: command[i + 1]!, readable: false, writable: true }) }]);
    const served = runtime;
    await Promise.all([{ input: process.stdin, output: process.stdout }, ...commands].map((pipe) => serveIpc(served, pipe.input, pipe.output, provider.login)));
  } finally { await shutdown(); }
}

main().catch((error: unknown) => {
  // Do not echo provider/storage exception text: it may contain input or secrets.
  process.stderr.write(error instanceof DeckError || error instanceof CompatibilityError ? `deck runtime: ${error.message}\n` : "deck runtime: startup or IPC failed\n");
  process.exitCode = 1;
});
