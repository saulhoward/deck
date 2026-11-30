// Pi 1.4.0 compatibility boundary. Native effects are supplied by the hub, never inferred here.
import { createHash, randomUUID } from "node:crypto";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { clampThinkingLevel, getSupportedThinkingLevels } from "@earendil-works/pi-ai/models";
import { validPiId } from "./generated/contracts.js";
import { sameSelection } from "./model-settings-contracts.js";
import { validSetModelSettingsArgs, type ModelSelection, type ModelSettingsSnapshot, type ModelSettingsAck, type SetModelSettingsArgs } from "./generated/contracts.js";
import { AgentDoc, configure as configureAgent, defineDocFamily, type Harness, type ConversationId, type Conversation, type AgentChange, type EntryId, type TaskId } from "@earendil-works/pi-durable";
import { instructionSnapshot, projectInstructionTask } from "./instructions-view.js";
import { configurationIdle, importingInstructions, instructionHash, IMPORT_KIND, InstructionRequest, InstructionSourceDoc, type InstructionImportResult } from "./instruction-import.js";
import { RexTerminals } from "./rex-terminals.js";
import { openRuntime, type InstalledExtensions, type RuntimeConfig, type RuntimeOptions } from "./runtime-open.js";
import { Views } from "./views.js";
import type { ChatListPage, OpenManagedChildArgs, RexAdoptArgs, RexOpenArgs } from "./generated/contracts.js";
import { prefixUnits } from "./view-text.js";
import { McpGrantsDoc, extensionName, grantKey, profileGrant } from "./mcp-tools.js";
import { validMcpGrantArgs, type McpCatalog, type McpGrantArgs, type McpGrantSnapshot } from "./generated/contracts.js";
import { projectToolInventory } from "./tool-inventory.js";

import { ChatDoc, type Binding } from "./chat-doc.js";
import { DeckError } from "./deck-error.js";
export { ChatDoc, DeckError, type Binding, type RuntimeOptions };
import { validHosts } from "./host-inventory.js";
import { briefFields, briefInstructions, validBriefBinding } from "./task-brief.js";
import { validManagedChildProblem } from "./mutation-contracts.js";
import { validChain, type MessageChain } from "./message-causality.js";
import { validMachineIdentity, type ChatListItem, type TaskBrief, type HostInventory } from "./generated/contracts.js";
import { ManagedChildRequest, managedAgentSnapshot, independentDeckChat, assertManagedMessageRelation } from "./managed-child.js";
import { assignAgentName, agentNameFields, lookupAgentName } from "./agent-names.js";
import type { Caller } from "./command-semantics.js";
// A reservation is not an ACK. A crash between this commit and submit is repaired by retrying
// the same Pi request ID. Pi 1.4.0 has no public submit(tx, draft) API.
const Admission = defineDocFamily<{ hash: string; capture: string }, { hash: string; capture: string }>({
  kind: "deck.admission", version: 1, scope: "conversation", history: "latest", fork: "initial", family: true,
  initial: (seed) => seed, checkpointWhen: () => true,
});
const TaskRequest = defineDocFamily<{ hash: string; chatId: number }, string>({
  kind: "deck.task-request", version: 1, scope: "session", family: true,
  initial: (hash) => ({ hash, chatId: 0 }), checkpointWhen: () => true,
});
function positiveId(id: string, kind: string): number {
  if (!validPiId(id)) throw new DeckError("invalid", `Invalid ${kind} ID`);
  return Number(id);
}
function chatId(id: string): ConversationId { return positiveId(id, "conversation") as ConversationId; }
export type Input = { requestId: string; text: string; mode: "steer" | "followUp"; origin?: { kind: "task-tool"; chatId: string; taskId: string; chain?: MessageChain } };
import { AsyncLocalStorage } from "node:async_hooks";
import { workerIdle } from "./worker-handoff.js";

export class DeckRuntime {
  private readonly workerPauses = new Map<string, string>();
  private requireWorkerAdmission(machine: string) { if (this.workerPauses.has(machine)) throw new DeckError("busy", "Worker upgrade in progress; input was not admitted"); }
  private async mutableChat(id: string) {
    const chat = await this.chat(id);
    const binding = await this.harness.snapshot(ChatDoc, chat.id, context);
    if (binding) this.requireWorkerAdmission(binding.machineId);
    return chat;
  }
  pauseWorker(machine: string, id: string) {
    return this.serial(async () => {
      const existing = this.workerPauses.get(machine);
      if (existing && existing !== id) throw new DeckError("busy", "Another worker transition owns admission");
      this.workerPauses.set(machine, id);
    });
  }
  workerDrained(machine: string, id: string) {
    return this.serial(async () => {
      if (this.workerPauses.get(machine) !== id) throw new DeckError("conflict", "Worker transition changed");
      return this.harness.commit(() => workerIdle(this.storage, machine), context);
    });
  }
  resumeWorker(machine: string, id: string) {
    return this.serial(async () => {
      if (this.workerPauses.has(machine) && this.workerPauses.get(machine) !== id) throw new DeckError("conflict", "Worker transition changed");
      this.workerPauses.delete(machine);
    });
  }
  private tail: Promise<unknown> = Promise.resolve();
  private readonly commandGuard = new AsyncLocalStorage<() => Promise<void>>();
  async guardedCommand<T>(guard: () => Promise<void>, fn: () => Promise<T>): Promise<T> {
    return this.commandGuard.run(guard, async () => { await guard(); const value = await fn(); await guard(); return value; });
  }
  requestStop(id: string): Promise<void> {
    return this.serial(async () => { const chat = await this.chat(id); void chat.abort(context).catch(() => { process.stderr.write("deck runtime: stop failed; inspect activity\n"); }); });
  }
  private readonly terminals: RexTerminals;
  private readonly views: Views;
  private constructor(
    private readonly harness: Harness, readonly main: Conversation,
    private readonly storage: import("@earendil-works/pi-durable").Storage,
    private readonly config: RuntimeConfig, private readonly extensions: InstalledExtensions,
  ) {
    this.terminals = new RexTerminals(this, harness, {
      serial: (fn) => this.serial(fn), guard: () => this.commandGuard.getStore(),
      mutableChat: (id) => this.mutableChat(id), requireWorkerAdmission: (machine) => this.requireWorkerAdmission(machine),
    }, config, extensions);
    this.views = new Views(this, harness);
  }

  get hubId() { return this.config.hubId; }
  get implementation() { return this.config.implementation; }
  get localFiles() { return !!this.config.host; }
  get localMachineId() { return this.config.machineId; }
  get rexClient() { return this.config.rexClient; }
  supportsHereAdoption(machineId: string): boolean {
    return !!this.rexClient && !!this.config.host && (machineId === this.localMachineId || !!this.config.host.rexClientFor?.(machineId));
  }
  get authentication() { return this.config.authentication; }
  // Settles when the Pi store closes, with the reason.
  get closed() { return this.harness.closed; }
  // Tests only, for Pi state that no runtime method exposes. The test-harness
  // rule in scripts/check-shared-helpers.mjs fails any other use.
  get testHarness(): Harness { return this.harness; }

  static open(path: string, options: RuntimeOptions): Promise<DeckRuntime> {
    return openRuntime(path, options, (...parts) => new DeckRuntime(...parts));
  }

  // Serializes only admission/configuration commits, never generation or host effects.
  private serial<T>(fn: () => Promise<T>): Promise<T> {
    const guard = this.commandGuard.getStore();
    const result = this.tail.then(async () => {
      await guard?.();
      // Scope this command's admission, not Pi-owned work it may schedule.
      return this.commandGuard.exit(fn);
    });
    this.tail = result.catch(() => {});
    return result;
  }

  async chat(id: string): Promise<Conversation> {
    const chat = await this.harness.conversation(chatId(id), context);
    if (!chat) throw new DeckError("not_found", "Unknown conversation");
    return chat;
  }

  // Saved Pi and Deck state of one chat, read without creating documents.
  async savedChat(id: ConversationId) {
    const record = await this.harness.commit(tx => tx.conversation(id), context);
    const [binding, agent] = await Promise.all([this.harness.snapshot(ChatDoc, id, context), this.harness.snapshot(AgentDoc, id, context)]);
    return { record, binding, agent };
  }
  // Launcher and worker-link scope: an ownerless task saved on machineId
  // whose agent runs in the saved cwd.
  async machineTask(id: ConversationId, machineId: string) {
    const { record, binding, agent } = await this.savedChat(id);
    return record && !record.owner && binding?.kind === "task" && binding.machineId === machineId && agent?.cwd === binding.cwd ? binding : undefined;
  }
  // The machine's tasks within one ascending scan of 25 conversations. As in
  // listChats, next is the last scanned ID.
  async machineTasks(machineId: string, after?: string) {
    const page = await this.harness.commit(tx => tx.scanConversations({ order: "ascending" }, 25, after ? { after: Number(after) as ConversationId, order: "ascending" } : undefined), context);
    const items = [];
    for (const record of page.items) {
      if (record.owner || record.id === this.main.id) continue;
      const binding = await this.machineTask(record.id, machineId);
      if (binding) items.push({ chatId: String(record.id), binding });
    }
    return { items, ...(page.next ? { next: String(page.items.at(-1)!.id) } : {}) };
  }
  // The Pi owner of id when the owner record and its task both belong to parentId.
  ownedBy(id: ConversationId, parentId: ConversationId) {
    return this.harness.commit(async tx => {
      const owner = (await tx.conversation(id))?.owner;
      return owner?.conversationId === parentId && (await tx.task(owner.taskId))?.conversationId === parentId ? owner : undefined;
    }, context);
  }
  agentNamed(name: string) { return lookupAgentName(this.harness, name, context); }
  // One retained entry by its global ID. The caller scopes it to a chat.
  entry(id: EntryId) { return this.harness.commit(tx => tx.entry(id), context); }

  async listChats({ limit = 50, after, includeObservations = false }: { limit?: number; after?: string; includeObservations?: boolean } = {}): Promise<ChatListPage> {
    if (!Number.isInteger(limit) || limit < 1 || limit > 100) throw new DeckError("invalid", "Chat page limit must be an integer from 1 to 100");
    // Pi 1.4.0's ID-ordered scan cursor stays behind this adapter. The wire continuation
    // is the last scanned conversation ID, including records without Deck metadata.
    const cursor = after === undefined ? undefined : { after: chatId(after), order: "ascending" };
    const page = await this.harness.commit((tx) => tx.scanConversations({ order: "ascending" }, limit, cursor), context);
    const items: ChatListPage["items"] = [];
    for (const record of page.items) {
      const metadata = await this.harness.snapshot(ChatDoc, record.id, context);
      let observation: Pick<ChatListItem, "activity" | "rexState"> | undefined;
      if (metadata && includeObservations) {
        observation = { activity: "unknown", rexState: "unknown" };
        try { const activity = await this.activity(String(record.id)); observation.activity = activity.busy || activity.queued > 0 ? "busy" : "idle"; } catch { /* Unknown is not idle. */ }
        try { observation.rexState = (await this.terminalStatus(String(record.id))).status; } catch { /* Saved allocation observation only, not terminal health. */ }
      }
      if (metadata) items.push({ ...observation, ...agentNameFields(metadata), chatId: String(record.id), kind: metadata.kind, title: metadata.title, machineId: metadata.machineId, cwd: metadata.cwd, ...(metadata.managedParentChatId ? { managedParentChatId: metadata.managedParentChatId } : {}), ...(metadata.parentChatId ? { parentChatId: metadata.parentChatId } : {}), ...(metadata.ownerTaskId ? { ownerTaskId: metadata.ownerTaskId } : {}), ...(metadata.brief ? { brief: metadata.brief } : {}) });
    }
    return { items, ...(page.next ? { next: String(page.items.at(-1)!.id) } : {}) };
  }

  private mcpActive=0;
  async mcpCall<T>(work:()=>Promise<T>):Promise<T> { this.mcpActive++; try { return await work(); } finally { this.mcpActive--; } }
  mcpBindingAllowed(profile: import("./generated/contracts.js").McpProfile, taskMachine: string): boolean {
    return validMachineIdentity(taskMachine) && (profile.machineId===taskMachine || (profile.workspace==="fixed" && profile.machineId===this.localMachineId));
  }
  mcpCatalog(): McpCatalog { return structuredClone(this.extensions.catalog); }
  // Serialize with grant/configuration changes so the public surface and saved
  // grant revision cannot be spliced across a concurrent control request.
  toolInventory(id: string) {
    return this.serial(async () => {
      const chat = await this.chat(id);
      const agent = await chat.agent(context);
      const binding = await this.harness.snapshot(ChatDoc, chat.id, context);
      const grants = await this.harness.snapshot(McpGrantsDoc, chat.id, context);
      return projectToolInventory(String(chat.id), agent, this.extensions.catalog, grants?.profiles ?? [], this.localMachineId, binding?.machineId, profile => this.mcpBindingAllowed(profile, binding?.machineId ?? ""), {
        ...(binding?.loadedSkills?.length ? { loadedSkills: binding.loadedSkills } : {}), ...(binding?.userAgentsMdHash ? { agentsMdLoaded: true } : {}),
      });
    });
  }
  async toolProfiles(id: string): Promise<McpGrantSnapshot> {
    const chat=await this.chat(id); const grants=await this.harness.snapshot(McpGrantsDoc,chat.id,context);
    return {chatId:id,revision:grants?.revision??0,profiles:grants?.profiles.map(g=>({...g}))??[]};
  }
  setToolProfiles(args: McpGrantArgs): Promise<McpGrantSnapshot> {
    return this.serial(async()=>{
      if(!validMcpGrantArgs(args)) throw new DeckError("invalid","Invalid MCP grant change");
      const chat=await this.mutableChat(args.chatId); const agent=await chat.agent(context);
      return chat.commit(async tx=>{
        const record=await tx.conversation(chat.id), binding=await tx.doc(ChatDoc,chat.id), saved=await tx.doc(McpGrantsDoc,chat.id);
        if(!record || record.owner || binding.kind==="subagent") throw new DeckError("invalid","Only independent chats can change MCP grants");
        if(this.mcpActive!==0 || !await configurationIdle(tx,chat.id)) throw new DeckError("busy","Stop/drain work before changing MCP grants");
        if(saved.revision!==args.expectedRevision) throw new DeckError("settings_changed","MCP grants changed; observe before another change");
        const selected=[]; const keys=new Set<string>();
        for(const grant of args.profiles) {
          const key=grantKey(grant); const profile=this.extensions.catalog.profiles.find(p=>grantKey(profileGrant(p))===key);
          if(keys.has(key) || !profile || !this.mcpBindingAllowed(profile,binding.machineId)) throw new DeckError("invalid","MCP profile/host/revision is not approved for this binding");
          keys.add(key); selected.push(this.extensions.mcp.find(e=>e.name===extensionName(profile))!);
        }
        if(selected.reduce((count,e)=>count+(e.tools?.length??0),0)>64) throw new DeckError("invalid","At most 64 MCP tools can be granted to one conversation");
        if(JSON.stringify(saved.profiles)!==JSON.stringify(args.profiles)) {
          if(saved.revision>=Number.MAX_SAFE_INTEGER) throw new DeckError("invalid","MCP grant revision exhausted; no change applied");
          await configureAgent(tx,chat.id,{extensions:[...agent.extensions.filter(e=>!e.name.startsWith("deck.mcp.")),...selected]});
          saved.profiles=args.profiles.map(g=>({...g})); saved.revision++;
        }
        return {chatId:args.chatId,revision:saved.revision,profiles:saved.profiles.map(g=>({...g}))};
      },context);
    });
  }

  async hosts(): Promise<HostInventory> {
    const sampledAtMs = Date.now();
    const items: HostInventory["items"] = [];
    if (this.localMachineId && validMachineIdentity(this.localMachineId)) items.push({ machineId: this.localMachineId, kind: "local", rex: !!this.rexClient, connection: "local" });
    items.push(...(await this.config.host?.registeredHosts?.() ?? []));
    const inventory = { sampledAtMs, items };
    if (!validHosts(inventory)) throw new DeckError("invalid", "Invalid registered-host inventory");
    return inventory;
  }
  async registeredTarget(machineId: string): Promise<boolean> {
    return (await this.hosts()).items.some(h => h.machineId === machineId);
  }

  createTask(title: string, binding: Binding, requestId: string = randomUUID(), signal?: AbortSignal, suppliedBrief: TaskBrief = {}): Promise<Conversation> {
    return this.serial(async () => {
      signal?.throwIfAborted();
      this.requireWorkerAdmission(binding.machineId);
      if (!title.trim() || !binding.machineId || !binding.cwd.startsWith("/")) throw new DeckError("invalid", "Task needs a title, host and absolute cwd");
      if (!requestId || requestId.length > 200) throw new DeckError("invalid", "Invalid task request ID");
      const brief = briefFields(suppliedBrief); const hasBrief = Object.keys(brief).length > 0;
      if (hasBrief && !validBriefBinding(title, binding.cwd)) throw new DeckError("invalid", "Brief creation requires bounded title and cwd");
      // Preserve every historical title-only request hash; presence of even an empty
      // brief field opts into a new identity, without rewriting old receipts.
      const hash = createHash("sha256").update(JSON.stringify(hasBrief ? ["deck.task-create.v2", title, binding.machineId, binding.cwd, brief] : [title, binding.machineId, binding.cwd])).digest("hex");
      const existing = await this.main.commit(async (tx) => {
        const receipt = await tx.doc(TaskRequest, requestId, hash);
        if (receipt.hash !== hash) throw new DeckError("conflict", "Task request ID already used with different arguments");
        return receipt.chatId;
      }, context);
      if (existing) return this.chat(String(existing));
      const agent = await this.main.agent(context);
      signal?.throwIfAborted();
      return this.harness.createConversation({
        ownership: { kind: "ownerless" },
        agent: { ...(agent.model ? { model: agent.model } : {}), thinkingLevel: agent.thinkingLevel, cwd: binding.cwd, ...(hasBrief ? { instructions: briefInstructions(title, brief) } : {}) },
        init: async (tx, id) => {
          const metadata = await tx.doc(ChatDoc, id);
          Object.assign(metadata, { machineId: binding.machineId, cwd: binding.cwd, title, kind: "task", ...(hasBrief ? { brief } : {}) });
          await assignAgentName(tx, id, metadata);
          (await tx.doc(TaskRequest, requestId, hash)).chatId = id;
        },
      }, context);
    });
  }

  createManagedChild(parentId: string, title: string | undefined, requestId: string, suppliedBrief: TaskBrief = {}, signal?: AbortSignal): Promise<Conversation> {
    const guard = this.commandGuard.getStore();
    return this.serial(async () => {
      signal?.throwIfAborted();
      const parent = await this.chat(parentId);
      if (typeof requestId !== "string" || !requestId || requestId.length > 200 || !requestId.isWellFormed()) throw new DeckError("invalid", "Invalid managed child request ID");
      const binding = await this.harness.snapshot(ChatDoc, parent.id, context);
      const record = await this.harness.commit(tx => tx.conversation(parent.id), context);
      if (!independentDeckChat(record, binding, this.main.id) || !binding) throw new DeckError("invalid", "Managed children require canonical main or an independent task parent, including a managed parent");
      this.requireWorkerAdmission(binding.machineId);
      if ((title !== undefined && typeof title !== "string") || !binding.machineId || !validBriefBinding(title ?? "child", binding.cwd)) throw new DeckError("invalid", "Managed child needs a bounded title and coherent parent binding");
      if (title === undefined && !validManagedChildProblem(suppliedBrief)) throw new DeckError("invalid", "Problem-only managed child needs a nonblank problem (at most 2048 UTF-8 bytes) and exactly empty description, without overrides");
      const brief = briefFields(suppliedBrief);
      // Do not change the historical explicit-title hash, even when it happens
      // to equal an allocated name. Mode is pinned before any name allocation.
      const hash = createHash("sha256").update(JSON.stringify(title === undefined
        ? ["deck.managed-child-create.problem.v1", parentId, brief]
        : ["deck.managed-child-create.v1", parentId, title, brief])).digest("hex");
      const prior = await this.harness.snapshot(ManagedChildRequest, requestId, context);
      if (prior) {
        if (prior.hash !== hash) throw new DeckError("conflict", "Managed child request ID already used with different arguments");
        if (prior.chatId) return this.chat(String(prior.chatId));
      }
      // Resolve outside the commit; verify the stored choices again inside it.
      // Tool discovery/import may update Pi's agent outside Deck's serial line.
      const saved = await this.harness.snapshot(AgentDoc, parent.id, context);
      const agent = await parent.agent(context);
      if (agent.cwd !== binding.cwd) throw new DeckError("invalid", "Parent agent cwd differs from its saved binding");
      const snapshot = managedAgentSnapshot(agent, saved ?? {}, title ?? "", brief, binding.cwd);
      await guard?.();
      signal?.throwIfAborted();
      const createdId = await this.harness.commit(async tx => {
        // All table reads precede createConversation (Pi rejects read-after-write).
        const currentRecord = await tx.conversation(parent.id);
        const currentBinding = await tx.doc(ChatDoc, parent.id);
        const currentAgent = await tx.doc(AgentDoc, parent.id);
        const grants = await tx.doc(McpGrantsDoc, parent.id);
        const receipt = await tx.doc(ManagedChildRequest, requestId, hash);
        if (receipt.hash !== hash) throw new DeckError("conflict", "Managed child request ID already used with different arguments");
        if (receipt.chatId) return receipt.chatId;
        if (!independentDeckChat(currentRecord, currentBinding, this.main.id)) throw new DeckError("invalid", "Managed child parent is not independent");
        if (JSON.stringify(currentAgent) !== JSON.stringify(saved ?? {}) || currentBinding.machineId !== binding.machineId || currentBinding.cwd !== binding.cwd) throw new DeckError("settings_changed", "Parent settings changed during managed child creation; retry the same request");
        signal?.throwIfAborted();
        const created = await tx.createConversation({ ownership: { kind: "ownerless" } });
        const metadata = await tx.doc(ChatDoc, created.id);
        Object.assign(metadata, { kind: "task", brief, managedParentChatId: parentId, machineId: binding.machineId, cwd: binding.cwd });
        await assignAgentName(tx, created.id, metadata);
        // Name claim, canonical title, immutable instructions and receipt all
        // commit with the child. Replays return above without consuming a name.
        metadata.title = title ?? metadata.agentName!;
        Object.assign(await tx.doc(AgentDoc, created.id), snapshot, { instructions: briefInstructions(metadata.title, brief) });
        Object.assign(await tx.doc(McpGrantsDoc, created.id), { revision: grants.revision, profiles: grants.profiles.map(grant => ({ ...grant })) });
        receipt.chatId = created.id;
        return created.id;
      }, context);
      return this.chat(String(createdId));
    });
  }

  admit(id: string, input: Input, signal?: AbortSignal) {
    return this.serial(async () => {
      signal?.throwIfAborted();
      if (!input.requestId || input.requestId.length > 200 || !input.text.trim() || !["steer", "followUp"].includes(input.mode)) {
        throw new DeckError("invalid", "Input needs requestId, text and a supported mode");
      }
      const origin = input.origin === undefined ? undefined : { kind: input.origin.kind, chatId: input.origin.chatId, taskId: input.origin.taskId, ...(input.origin.chain === undefined ? {} : { chain: input.origin.chain }) };
      if (origin) {
        if (origin.kind !== "task-tool") throw new DeckError("invalid", "Unsupported input origin");
        positiveId(origin.chatId, "origin conversation"); positiveId(origin.taskId, "origin task");
        if (origin.chain !== undefined && (!validChain(origin.chain) || origin.chain.hop < 1)) throw new DeckError("invalid", "Invalid message provenance");
      }
      const chat = await this.mutableChat(id);
      const target = await this.harness.snapshot(ChatDoc, chat.id, context);
      const source = origin ? await this.harness.snapshot(ChatDoc, chatId(origin.chatId), context) : undefined;
      const existing = await chat.commit(async (tx) => {
        const record = await tx.conversation(chat.id);
        if (!record || record.owner || target?.kind === "subagent") throw new DeckError("invalid", "Owned chats accept input only through their owning tool; inspect or stop them instead");
        if (origin) {
          const sender = await tx.conversation(chatId(origin.chatId));
          if (!source || !target || !independentDeckChat(sender, source, this.main.id) || !independentDeckChat(record, target, this.main.id)) throw new DeckError("invalid", "Agent messages require independent Deck source and target chats");
          assertManagedMessageRelation(origin.chatId, source, id, target);
        }
        const existing = await tx.submissionByRequest(chat.id, input.requestId);
        // Check before resolving the agent: the import applies outside this serial
        // admission line, so a later-only check could capture pre-apply instructions.
        if (!existing && await importingInstructions(tx, chat.id)) throw new DeckError("busy", "Conversation is importing instructions; wait for its Pi task to settle");
        return existing;
      }, context);
      signal?.throwIfAborted();
      if (!existing) await this.config.admissionGuard?.();
      signal?.throwIfAborted();
      const hash = createHash("sha256").update(JSON.stringify(origin ? [input.text, input.mode, origin] : [input.text, input.mode])).digest("hex");
      const agent = await chat.agent(context);
      const capture = await chat.commit(async (tx) => {
        if (!existing && await importingInstructions(tx, chat.id)) throw new DeckError("busy", "Conversation is importing instructions; wait for its Pi task to settle");
        const binding = await tx.doc(ChatDoc, chat.id);
        if (!existing && agent.cwd !== binding.cwd) throw new DeckError("invalid", "Agent cwd differs from its saved tool binding");
        // An admission observation, not a per-input override of Pi's later request resolution.
        const mcpGrants=await tx.doc(McpGrantsDoc,chat.id);
        const observations = {
          ...(mcpGrants.profiles.length ? {mcp:{revision:mcpGrants.revision,profiles:mcpGrants.profiles}} : {}),
          semantics: "observed-at-reservation", nativeTools: this.localFiles,
          model: agent.model ? { provider: agent.model.provider, modelId: agent.model.modelId } : null,
          thinkingLevel: agent.thinkingLevel, cwd: agent.cwd,
          binding: { machineId: binding.machineId, cwd: binding.cwd },
          extensions: agent.extensions.map((extension) => extension.name),
          tools: agent.tools.map((tool) => tool.name), callable: agent.callable.map((tool) => tool.name),
          deferred: agent.deferred.map((tool) => tool.name),
          ...(binding.userAgentsMdHash ? { userAgentsMdHash: binding.userAgentsMdHash } : {}),
          instructionsHash: agent.instructions === undefined ? null : createHash("sha256").update(agent.instructions).digest("hex"),
        };
        const capture = JSON.stringify({ version: 3, ...observations, implementation: this.implementation });
        const reservation = await tx.doc(Admission, chat.id, input.requestId, { hash, capture });
        if (reservation.hash !== hash) throw new DeckError("conflict", "Request ID was already used with different input");
        // Repair the reservation/submit gap only under the same observed choices. Already
        // admitted receipts remain retrievable after settings/auth changes.
        if (!existing && reservation.capture !== capture) throw new DeckError("settings_changed", "Unadmitted request settings or implementation changed; restore the original choices/build or explicitly discard and submit a new request");
        return reservation.capture;
      }, context);
      // Cancellation can leave a reservation, never a fabricated admission ACK.
      signal?.throwIfAborted();
      // ACK only after Pi has committed the submission. The capture remains unchanged on retry.
      return chat.submit({
        type: "input", content: origin ? `[Message from agent chat ${origin.chatId}, tool task ${origin.taskId}; not a direct human message${origin.chain ? `; provenance ${JSON.stringify({ requestId: input.requestId, ...origin.chain })}` : ""}]\n${input.text}` : input.text, requestId: input.requestId, whenBusy: input.mode,
        entry: { kind: "deck.input", data: { text: input.text, requestId: input.requestId, mode: input.mode, capture, ...(origin ? { origin } : {}) } },
      }, context);
    });
  }

  // Internal operator API only. Returns durable admission to a Pi task, not application
  // success. Callers keep requestId across lost replies and inspect/wait on that task.
  importInstructions(id: string, requestId: string, signal?: AbortSignal, expectedBinding?: Binding, source?: "user"): Promise<TaskId<InstructionImportResult>> {
    return this.serial(async () => {
      signal?.throwIfAborted();
      if (typeof requestId !== "string" || !requestId || requestId.length > 200) throw new DeckError("invalid", "Invalid instruction import request ID");
      const chat = await this.mutableChat(id);
      return chat.commit(async (tx) => {
        const receipt = await tx.doc(InstructionRequest, chat.id, requestId, null);
        if (receipt.taskId) {
          const original = (await tx.task(receipt.taskId as TaskId))?.input as { binding?: Binding; source?: "user" } | undefined;
          if (source !== original?.source) throw new DeckError("conflict", "Instruction request ID already used for another source");
          if (expectedBinding && (original?.binding?.machineId !== expectedBinding.machineId || original?.binding?.cwd !== expectedBinding.cwd)) throw new DeckError("conflict", "Instruction import ID already used with another binding");
          return receipt.taskId as TaskId<InstructionImportResult>;
        }
        const binding = await tx.doc(ChatDoc, chat.id); const agent = await tx.doc(AgentDoc, chat.id);
        if (!binding || !["main", "task"].includes(binding.kind) || (await tx.conversation(chat.id))?.owner) throw new DeckError("invalid", "Instruction imports require a managed ownerless chat");
        if (!binding.machineId || !binding.cwd.startsWith("/") || agent?.cwd !== binding.cwd) throw new DeckError("invalid", "Instruction import requires a coherent saved tool binding");
        if (expectedBinding && (expectedBinding.machineId !== binding.machineId || expectedBinding.cwd !== binding.cwd)) throw new DeckError("settings_changed", "Saved instruction host/cwd changed; discard the draft explicitly before starting a new import");
        if (!this.localFiles) throw new DeckError("offline", "Instruction import requires the assigned native worker");
        if (!await configurationIdle(tx, chat.id)) throw new DeckError("busy", "Conversation has unfinished work; stop/drain it before importing instructions");
        signal?.throwIfAborted();
        const taskId = await tx.createTask(this.extensions.importInstructions, { ...(source ? { source } : {}), binding: { machineId: binding.machineId, cwd: binding.cwd }, previousHash: instructionHash(agent.instructions) }, { ownership: { kind: "conversation" } });
        receipt.taskId = taskId; return taskId;
      }, context);
    });
  }

  // Rex terminal commands live in rex-terminals.ts.
  allocateTerminal(...args: Parameters<RexTerminals["allocateTerminal"]>) { return this.terminals.allocateTerminal(...args); }
  adoptTerminal(args: RexAdoptArgs) { return this.terminals.adoptTerminal(args); }
  openTerminal(args: RexOpenArgs) { return this.terminals.openTerminal(args); }
  openManagedChild(args: OpenManagedChildArgs) { return this.terminals.openManagedChild(args); }
  terminalStatus(id: string) { return this.terminals.terminalStatus(id); }
  reconcileTerminal(...args: Parameters<RexTerminals["reconcileTerminal"]>) { return this.terminals.reconcileTerminal(...args); }
  inspectTerminal(id: string, signal?: AbortSignal) { return this.terminals.inspectTerminal(id, signal); }
  terminalBinding(id: string) { return this.terminals.terminalBinding(id); }
  registerTerminalStartup(id: string, allocationId: string, blockId: string) { return this.terminals.registerTerminalStartup(id, allocationId, blockId); }
  terminalStartup(id: string) { return this.terminals.terminalStartup(id); }
  terminalAttempt(id: ConversationId) { return this.terminals.terminalAttempt(id); }

  async instructionSource(id: string) {
    const chat = await this.chat(id);
    const source = (await this.harness.snapshot(InstructionSourceDoc, chat.id, context))?.source;
    return source && source.sha256 === instructionHash((await chat.agent(context)).instructions) ? source : undefined;
  }

  async instructionsStatus(id: string, taskId?: string) {
    const chat = await this.chat(id);
    const task = await chat.commit(async (tx) => {
      if (taskId === undefined) return (await tx.scanTasks({ conversationId: chat.id, kind: IMPORT_KIND, order: "descending" }, 1)).items[0];
      const task = await tx.task(positiveId(taskId, "instruction task") as TaskId);
      if (!task || task.conversationId !== chat.id || task.kind !== IMPORT_KIND) throw new DeckError("not_found", "Unknown instruction import in selected chat");
      return task;
    }, context);
    return instructionSnapshot(String(chat.id), await this.instructionSource(id), projectInstructionTask(task));
  }

  private selection(agent: Pick<AgentChange, "model" | "thinkingLevel">): ModelSelection {
    if (!agent.model) throw new DeckError("invalid", "Chat has no selected model");
    return { provider: agent.model.provider, modelId: agent.model.modelId, thinkingLevel: agent.thinkingLevel ?? "off" };
  }

  async modelSettings(id: string): Promise<ModelSettingsSnapshot> {
    const chat = await this.chat(id);
    // Registered chat catalog only: no network refresh, credential/header exposure
    // or claim that the account is entitled to every catalog entry.
    const models = this.config.models.getModels().flatMap((model) => {
      const thinkingLevels = getSupportedThinkingLevels(model);
      return thinkingLevels.length ? [{ provider: model.provider, modelId: model.id, name: prefixUnits(model.name, 160), thinkingLevels, defaultThinkingLevel: clampThinkingLevel(model, "medium") }] : [];
    }).sort((a, b) => a.provider.localeCompare(b.provider) || a.modelId.localeCompare(b.modelId));
    if (models.length > 256) throw new DeckError("too_large", "Model catalog exceeds client limit");
    const selection = this.selection(await this.harness.snapshot(AgentDoc, chat.id, context) ?? {});
    return { hubId: this.hubId, chatId: id, selection, defaultModel: { ...this.config.defaultModel }, models };
  }

  setModelSettings(args: SetModelSettingsArgs): Promise<ModelSettingsAck> {
    return this.serial(async () => {
      if (!validSetModelSettingsArgs(args)) throw new DeckError("invalid", "Invalid model settings");
      const chat = await this.mutableChat(args.chatId);
      const saved = await this.harness.snapshot(ChatDoc, chat.id, context);
      if (!saved || !["main", "task"].includes(saved.kind)) throw new DeckError("invalid", "Only ownerless Deck chats can change model settings");
      return chat.commit(async (tx) => {
        const binding = await tx.doc(ChatDoc, chat.id);
        const record = await tx.conversation(chat.id);
        if (!record || record.owner || binding.kind === "subagent") throw new DeckError("invalid", "Owned subagents inherit their owner's settings");
        if (!await configurationIdle(tx, chat.id)) throw new DeckError("busy", "Conversation has unfinished work; wait for it to settle before changing model/thinking");
        const agent = await tx.doc(AgentDoc, chat.id);
        if (!sameSelection(this.selection(agent), args.expected)) throw new DeckError("conflict", "Model settings changed; refresh before choosing again");
        const model = this.config.models.getModel(args.selection.provider, args.selection.modelId);
        if (!model || !getSupportedThinkingLevels(model).includes(args.selection.thinkingLevel)) throw new DeckError("invalid", "Model or thinking level is not supported by this hub");
        // Keep model extensions intact when changing only thinking. No cwd,
        // instructions, bindings, prior captures or outstanding inputs are rewritten.
        await configureAgent(tx, chat.id, {
          ...(agent.model?.provider === args.selection.provider && agent.model?.modelId === args.selection.modelId ? {} : { model: { provider: args.selection.provider, modelId: args.selection.modelId } }),
          thinkingLevel: args.selection.thinkingLevel,
        });
        return { hubId: this.hubId, chatId: args.chatId, selection: { ...args.selection } };
      }, context);
    });
  }

  configure(id: string, change: AgentChange) {
    return this.serial(async () => {
      const chat = await this.mutableChat(id);
      return chat.commit(async (tx) => {
        // Query Pi's authoritative work records, not a second execution tracker. This
        // includes pending/parked/background work and effects still draining after stop.
        if (!await configurationIdle(tx, chat.id)) throw new DeckError("busy", "Conversation has unfinished work; stop/drain it before configuring");
        const binding = await tx.doc(ChatDoc, chat.id);
        if (change.cwd !== undefined && change.cwd !== binding.cwd) throw new DeckError("invalid", "Configure cannot move or clear the saved tool-host cwd");
        await configureAgent(tx, chat.id, change);
        if (change.instructions !== undefined) delete (await tx.doc(InstructionSourceDoc, chat.id)).source;
      }, context);
    });
  }
  // Read projections live in views.ts.
  progress(id: string) { return this.views.progress(id); }
  activity(...args: Parameters<Views["activity"]>) { return this.views.activity(...args); }
  status(chatId: string | undefined, caller: Caller) { return this.views.status(chatId, caller); }

  async history(id: string, { limit = 100, before, after }: { limit?: number; before?: string; after?: string } = {}) {
    if (!Number.isInteger(limit) || limit < 1 || limit > 100) throw new DeckError("invalid", "History page limit must be an integer from 1 to 100");
    if (before !== undefined && after !== undefined) throw new DeckError("invalid", "Choose before or after, not both");
    const order = after === undefined ? "descending" : "ascending";
    const position = after ?? before;
    const cursor = position === undefined ? undefined : { after: after === "0" ? 0 : positiveId(position, "entry"), order };
    const page = await (await this.chat(id)).entries({ order }, limit, cursor, context);
    return { items: page.items, ...(page.next ? { next: String(page.items.at(-1)!.id) } : {}) };
  }
  async stop(id: string) { await (await this.chat(id)).abort(context); }
  async close() { await this.tail; await this.harness.close(context); }
}
