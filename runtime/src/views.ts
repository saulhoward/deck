// Bounded read projections of committed Pi state. They write nothing.
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { AgentDoc, InboxDoc, LiveDoc, type ConversationId, type Harness } from "@earendil-works/pi-durable";
import { agentStatus } from "./agent-status.js";
import { agentNameFields } from "./agent-names.js";
import type { Caller } from "./command-semantics.js";
import type { Result } from "./ipc.js";
import { ChatDoc } from "./chat-doc.js";
import type { DeckRuntime } from "./deck.js";
import { validAgentName, validAgentRune, type ActivitySnapshot, type ManagedChildSnapshot, type StatusSnapshot, type SubagentSnapshot, type ToolInventory } from "./generated/contracts.js";
import { independentDeckChat } from "./managed-child.js";
import { projectProgress } from "./progress.js";
import { prefixUnits } from "./view-text.js";

export class Views {
  constructor(private readonly runtime: DeckRuntime, private readonly harness: Harness) {}

  async progress(id: string) {
    const chat = await this.runtime.chat(id);
    return projectProgress(String(chat.id), await this.harness.snapshot(LiveDoc, chat.id, context));
  }
  private async subagents(parentId: ConversationId): Promise<SubagentSnapshot> {
    // Ownership, not Deck's display hints, defines the scope. Scan once; never
    // refill a sparse page with a global scan or walk an unbounded child tree.
    const page = await this.harness.commit(async (tx) => {
      const scanned = await tx.scanConversations({ ownerConversationId: parentId, order: "descending" }, 16);
      const items = []; let hasMore = !!scanned.next;
      for (const record of scanned.items) {
        const owner = record.owner;
        if (!owner || owner.conversationId !== parentId || (await tx.task(owner.taskId))?.conversationId !== parentId) { hasMore = true; continue; }
        items.push(record);
      }
      return { items, hasMore };
    }, context);
    const result: SubagentSnapshot = { chatId: String(parentId), items: [], hasMore: page.hasMore };
    for (const record of page.items) {
      // snapshot is deliberately outside commit: tx.doc would create metadata
      // on unmanaged Pi children, and snapshot itself must not nest a commit.
      const metadata = await this.harness.snapshot(ChatDoc, record.id, context);
      if (!metadata || metadata.kind !== "subagent" || metadata.parentChatId !== String(parentId) || metadata.ownerTaskId !== String(record.owner!.taskId) || typeof metadata.title !== "string" || !metadata.title.isWellFormed()) {
        result.hasMore = true; continue;
      }
      const item: SubagentSnapshot["items"][number] = {
        chatId: String(record.id), title: prefixUnits(metadata.title, 160),
        ...(validAgentName(metadata.agentName) ? { agentName: metadata.agentName } : {}),
        ...(validAgentRune(metadata.agentRune) && metadata.agentRune !== "Δ" ? { agentRune: metadata.agentRune } : {}),
      };
      try {
        const inbox = await this.harness.snapshot(InboxDoc, record.id, context);
        item.status = await this.harness.commit(tx => agentStatus(tx, record.id, (inbox?.items.length ?? 0) > 0), context);
      } catch { /* An unavailable status is unknown (absent), never invented idle. */ }
      result.items.push(item);
    }
    // Immutable ownership makes separate document/status samples safe to scope;
    // their observations can still be superseded by concurrent child work.
    return result;
  }

  private async managedChildren(parentId: ConversationId): Promise<ManagedChildSnapshot | undefined> {
    // A Deck relation is not Pi ownership. Validate this parent directly; never
    // scope-walk a captured child to its owner or expose that owner's children.
    const parent = await this.harness.commit(tx => tx.conversation(parentId), context);
    const binding = await this.harness.snapshot(ChatDoc, parentId, context);
    if (!independentDeckChat(parent, binding, this.runtime.main.id)) return undefined;
    // Existing managed children have no list index. One descending canonical
    // page bounds each opt-in poll (including legacy records); no migration,
    // refill, persisted cache, name allocation, or read-triggered generation.
    const page = await this.harness.commit(tx => tx.scanConversations({ order: "descending" }, 100), context);
    const result: ManagedChildSnapshot = { chatId: String(parentId), items: [], hasMore: !!page.next };
    for (const record of page.items) {
      if (record.owner || record.id <= parentId) continue;
      // snapshot outside commit is essential: tx.doc creates missing metadata.
      const metadata = await this.harness.snapshot(ChatDoc, record.id, context);
      if (!metadata || metadata.managedParentChatId !== String(parentId)) continue;
      if (metadata.kind !== "task" || metadata.parentChatId !== undefined || metadata.ownerTaskId !== undefined) { result.hasMore = true; continue; }
      if (result.items.length === 16) { result.hasMore = true; break; }
      const problem = metadata.brief?.problem;
      const title = typeof problem === "string" && problem.trim() ? problem : metadata.title;
      if (typeof title !== "string" || !title.isWellFormed()) { result.hasMore = true; continue; }
      const item: ManagedChildSnapshot["items"][number] = {
        chatId: String(record.id), title: prefixUnits(title, 160),
        ...(validAgentName(metadata.agentName) ? { agentName: metadata.agentName } : {}),
        ...(validAgentRune(metadata.agentRune) && metadata.agentRune !== "Δ" ? { agentRune: metadata.agentRune } : {}),
      };
      try {
        const inbox = await this.harness.snapshot(InboxDoc, record.id, context);
        item.status = await this.harness.commit(tx => agentStatus(tx, record.id, (inbox?.items.length ?? 0) > 0), context);
      } catch { /* Unknown status is absent, never an invented idle observation. */ }
      result.items.push(item);
    }
    return result;
  }

  async activity(id: string, includeAgentStatus = false, includeSubagents = false, includeChildren = false): Promise<ActivitySnapshot> {
    const chat = await this.runtime.chat(id);
    const [live, inbox] = await Promise.all([
      this.harness.snapshot(LiveDoc, chat.id, context), this.harness.snapshot(InboxDoc, chat.id, context),
    ]);
    const children = includeChildren ? await this.managedChildren(chat.id) : undefined;
    const primary = live?.tools ?? []; const nested = live?.nestedTools ?? [];
    const tools = [...primary.slice(0, 32), ...nested.slice(0, Math.max(0, 32 - primary.length))];
    // Deliberately omit arguments, partial messages, output, details and retry errors.
    // This is a bounded presentation of Pi's committed state, not another execution tracker.
    return {
      chatId: String(chat.id), busy: !!live?.run, queued: inbox?.items.length ?? 0,
      ...(includeAgentStatus ? { agentStatus: await chat.commit((tx) => agentStatus(tx, chat.id, (inbox?.items.length ?? 0) > 0), context) } : {}),
      ...(includeSubagents ? { subagents: await this.subagents(chat.id) } : {}),
      ...(children === undefined ? {} : { children }),
      ...(live?.run ? { runTaskId: String(live.run.taskId) } : {}),
      ...(live?.generation ? { generation: { attempt: live.generation.attempt, phase: live.generation.retry ? "retrying" : live.generation.deferred ? "deferred" : "generating" } } : {}),
      tools: tools.slice(0, 32).map((tool) => ({ callId: prefixUnits(tool.callId, 128), name: prefixUnits(tool.name, 80), status: tool.status, ...(tool.taskId === undefined ? {} : { taskId: String(tool.taskId) }), nested: "parentTaskId" in tool })),
      omittedTools: Math.max(0, primary.length + nested.length - 32), compactions: live?.compactions?.length ?? 0, compactionFailed: !!live?.compactionFailure,
    };
  }

  // The status command. Task clients see a narrower projection than the hub.
  async status(chatId: string | undefined, caller: Caller): Promise<Result<StatusSnapshot>> {
    const runtime = this.runtime;
    const taskClient = caller.kind !== "hub";
    const chat = chatId === undefined ? runtime.main : await runtime.chat(chatId);
    const saved = await this.harness.snapshot(ChatDoc, chat.id, context);
    const model = (await chat.agent(context)).model;
    const savedAgent = await this.harness.snapshot(AgentDoc, chat.id, context);
    const record = await this.harness.commit(tx => tx.conversation(chat.id), context);
    const managed = (caller.kind === "hub" || ("chatId" in caller && caller.chatId === String(chat.id))) && independentDeckChat(record, saved, runtime.main.id);
    let inventory: { toolInventory?: ToolInventory; toolInventoryStatus: "ready" | "unavailable" };
    try { inventory = { toolInventory: await runtime.toolInventory(String(chat.id)), toolInventoryStatus: "ready" }; }
    catch { inventory = { toolInventoryStatus: "unavailable" }; } // No stale/partial projection or diagnostic payload.

    // Project Deck metadata without rewriting retained documents. Pi model
    // parameters and global inspection records remain compatible opaque data.
    const binding = saved && { ...agentNameFields(saved), machineId: saved.machineId, cwd: saved.cwd, kind: saved.kind, title: saved.title, ...(saved.parentChatId === undefined ? {} : { parentChatId: saved.parentChatId }), ...(saved.ownerTaskId === undefined ? {} : { ownerTaskId: saved.ownerTaskId }), ...(saved.managedParentChatId === undefined ? {} : { managedParentChatId: saved.managedParentChatId }), ...(saved.brief ? { brief: saved.brief } : {}) };
    return { ...inventory, ...(runtime.authentication ? { authentication: runtime.authentication } : {}), ...(!taskClient && runtime.localMachineId ? { machineId: runtime.localMachineId } : {}), implementation: runtime.implementation, hubId: runtime.hubId, ...(managed && saved?.kind === "task" && savedAgent?.cwd === saved.cwd && runtime.supportsHereAdoption(saved.machineId) ? { rexHereAdopt: 1 } : {}), ...(managed ? { managedChildren: 1 } : {}), ...(taskClient ? {} : { hostInventory: 1, rexAdopt: 1 }), rexOpen: runtime.rexClient && runtime.localFiles ? 1 : 0, mainChatId: String(runtime.main.id), chatId: String(chat.id), ...(binding ? { binding } : {}), ...(taskClient ? {} : { activity: await this.harness.inspect(context) }), ...(model ? { provider: model.provider, model: taskClient ? { provider: model.provider, modelId: model.modelId } : model } : {}), tools: runtime.localFiles ? "native-files + bash" : "offline" };
  }
}
