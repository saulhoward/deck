// Opens the Pi store, installs Deck's Pi extensions and binds the runtime
// before recovered Pi work resumes.
import { createHash, randomUUID } from "node:crypto";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { clampThinkingLevel, type Models } from "@earendil-works/pi-ai/models";
import { createRegistry, defineDoc, Harness, type Conversation, type Cursor, type Storage } from "@earendil-works/pi-durable";
import type { ExecutionEnv } from "@earendil-works/pi-durable/env";
import { CodingTools } from "@earendil-works/pi-durable/tools";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { ChatDoc, type Binding } from "./chat-doc.js";
import { DeckError } from "./deck-error.js";
import type { DeckRuntime } from "./deck.js";
import type { McpCatalog, ModelRef } from "./generated/contracts.js";
import { instructionImport } from "./instruction-import.js";
import { rexAllocation } from "./rex-allocation.js";
import { rexReconciliation } from "./rex-reconciliation.js";
import { bindImplementation, checkCompatibility, defaultImplementation, stampImplementation } from "./compatibility.js";
import { nativeFiles, type HostFiles } from "./host-files.js";
import { foregroundSubagent } from "./subagent.js";
import { taskControl } from "./task-control.js";
import { taskTools } from "./task-tools.js";
import { mcpExtensions } from "./mcp-tools.js";
import { validCatalog } from "./mcp-contracts.js";
import { assignAgentName } from "./agent-names.js";

const Identity = defineDoc<{ id: string }>({ kind: "deck.identity", version: 1, scope: "session", initial: () => ({ id: randomUUID() }), checkpointWhen: () => true });

export type RuntimeOptions = {
  models: Models;
  model: { provider: string; modelId: string };
  binding: Binding;
  environment: (binding: Binding) => ExecutionEnv | undefined;
  hostFiles?: HostFiles;
  mcpCatalog?: McpCatalog;
  // Trusted native registration scope; checked before any recovered work resumes.
  expectedHubId?: string;
  // Trusted launcher supplies its own Deck wrapper, never public caller argv.
  rexClient?: string;
  admissionGuard?: () => Promise<void>;
  validateSavedModels?: boolean;
  authentication?: "mock" | "api_key" | "chatgpt_oauth";
  // Trusted embedded callers identify injected code; production main fingerprints
  // the actual runtime/dependency closure, Node and native executable.
  implementation?: string;
};

export type RuntimeConfig = {
  hubId: string;
  implementation: string;
  models: Models;
  defaultModel: ModelRef;
  host: HostFiles | undefined;
  machineId: string;
  rexClient: string | undefined;
  authentication: RuntimeOptions["authentication"];
  admissionGuard: RuntimeOptions["admissionGuard"];
};
export type InstalledExtensions = {
  importInstructions: ReturnType<typeof instructionImport>["task"];
  allocate: ReturnType<typeof rexAllocation>["task"];
  reconcile: ReturnType<typeof rexReconciliation>["task"];
  catalog: McpCatalog;
  mcp: ReturnType<typeof mcpExtensions>;
};
export type RuntimeParts = [harness: Harness, main: Conversation, storage: Storage, config: RuntimeConfig, extensions: InstalledExtensions];

export async function openRuntime(path: string, options: RuntimeOptions, bind: (...parts: RuntimeParts) => DeckRuntime): Promise<DeckRuntime> {
  let runtime: DeckRuntime | undefined;
  const registry = createRegistry();
  registry.install(CodingTools);
  const current = () => {
    if (!runtime) throw new Error("Deck runtime is not ready");
    return runtime;
  };
  registry.install(taskTools(current));
  const control = taskControl(current, () => harness);
  registry.install(control);
  registry.install(foregroundSubagent(control));
  if (options.hostFiles) registry.install(nativeFiles(options.hostFiles, options.binding.machineId));
  const importer = instructionImport(options.hostFiles); registry.install(importer.extension);
  const rex = rexAllocation(options.hostFiles); registry.install(rex.extension);
  const reconciler = rexReconciliation(options.hostFiles); registry.install(reconciler.extension);
  const baseExtensions = registry.snapshot().installed();
  const catalog: McpCatalog = options.mcpCatalog === undefined ? {version:1,profiles:[]} : structuredClone(options.mcpCatalog);
  if(!validCatalog(catalog) || (catalog.profiles.length && !options.hostFiles)) throw new DeckError("invalid","Invalid MCP catalog or missing native host");
  const installed = options.hostFiles ? mcpExtensions(catalog, options.hostFiles, current) : [];
  for(const extension of installed) registry.install(extension);
  const baseImplementation = bindImplementation(options.implementation ?? await defaultImplementation(), !!options.hostFiles);
  const implementation = catalog.profiles.length ? createHash("sha256").update(JSON.stringify(["deck.mcp.v1",baseImplementation,catalog])).digest("hex") : baseImplementation;
  const storage = await openNodeSqliteStorage(path);
  try { await checkCompatibility(storage, implementation); }
  catch (error) { await storage.close(context); throw error; }
  const harness = await Harness.open(storage, {
    models: options.models, registry,
    settings: { steeringMode: "all", followUpMode: "one-at-a-time", extensions: baseExtensions },
    env: async ({ conversationId, read }) => {
      if (options.hostFiles) return undefined; // Native adapter resolves saved binding itself; never use a hub-local environment.
      const binding = await read.snapshot(ChatDoc, conversationId, context);
      if (!binding?.machineId) throw new DeckError("offline", "Conversation has no assigned tool host");
      const env = options.environment({ machineId: binding.machineId, cwd: binding.cwd });
      if (!env) throw new DeckError("offline", `Assigned worker ${binding.machineId} is unavailable`);
      return env;
    },
  }, context);
  try {
    if (options.expectedHubId !== undefined) {
      const identity = await harness.commit(async (tx) => (await tx.doc(Identity)).id, context);
      if (identity !== options.expectedHubId) throw new DeckError("conflict", "Remote registry belongs to a different hub; work was not resumed");
    }
    await stampImplementation(harness, implementation);
    const initialModel = options.models.getModel(options.model.provider, options.model.modelId);
    const main = await harness.root(context, {
      agent: { model: options.model, thinkingLevel: initialModel ? clampThinkingLevel(initialModel, "medium") : "medium", cwd: options.binding.cwd },
      init: async (tx, id) => {
        const metadata = await tx.doc(ChatDoc, id);
        Object.assign(metadata, { machineId: options.binding.machineId, cwd: options.binding.cwd });
        await assignAgentName(tx, id, metadata, undefined, true);
      },
    });
    if (options.validateSavedModels) {
      let cursor: Cursor | undefined;
      do {
        const page = await harness.commit((tx) => tx.scanConversations({}, 100, cursor), context);
        for (const record of page.items) {
          const agent = await (await harness.conversation(record.id, context))!.agent(context);
          if (!agent.model || !options.models.getModel(agent.model.provider, agent.model.modelId)) throw new DeckError("invalid", "Saved model is unavailable in this runtime mode; use the original mode/state directory");
        }
        cursor = page.next;
      } while (cursor);
    }
    const hubId = await harness.commit(async (tx) => (await tx.doc(Identity)).id, context);
    // Bind Deck tool callbacks before recovered Pi tool tasks can run.
    runtime = bind(harness, main, storage, {
      hubId, implementation, models: options.models, defaultModel: { ...options.model },
      host: options.hostFiles, machineId: options.binding.machineId, rexClient: options.rexClient,
      authentication: options.authentication, admissionGuard: options.admissionGuard,
    }, { importInstructions: importer.task, allocate: rex.task, reconcile: reconciler.task, catalog, mcp: installed });
    harness.resume();
    return runtime;
  } catch (error) {
    await harness.close(context);
    throw error;
  }
}
