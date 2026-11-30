// Rex terminal commands: allocation, adoption, open, reconciliation and startup.
// The DeckRuntime facade owns the admission line and lends it to these commands.
import { createHash, randomUUID } from "node:crypto";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { AgentDoc, type Conversation, type ConversationId, type Harness, type TaskId, type Tx } from "@earendil-works/pi-durable";
import { ChatDoc, type Binding } from "./chat-doc.js";
import { DeckError } from "./deck-error.js";
import type { DeckRuntime } from "./deck.js";
import type { InstalledExtensions, RuntimeConfig } from "./runtime-open.js";
import { rexSocketPath } from "./rex-endpoint.js";
import { RexInspector } from "./rex-inspection.js";
import { RexReconcileRequest, allocationRequest, type ReconcileResult } from "./rex-reconciliation.js";
import { validResolvedTarget } from "./rex-open-contracts.js";
import { validArgs } from "./command-semantics.js";
import { validRexAllocationPlan, validRexAllocationReceiptQuery, type OpenManagedChildArgs, type OpenManagedChildAck, type RexOpenArgs, type RexOpenAck, type RexAdoptArgs, type RexAdoptAck, type RexStatusSnapshot } from "./generated/contracts.js";
import { REX_KIND, RexDoc, RexRequest, RexHereBlock, rexHereBlockConflict, rexCoherent, rexTarget, rexUuid, rexBlock, rexStartup, type RexInput, type RexTarget, type RexResult } from "./rex-allocation.js";
import { ManagedChildOpenRequest, independentDeckChat } from "./managed-child.js";

// The facade's serial admission line, lent to the Rex commands it orders.
export type AdmissionLine = {
  serial<T>(fn: () => Promise<T>): Promise<T>;
  guard(): (() => Promise<void>) | undefined;
  mutableChat(id: string): Promise<Conversation>;
  requireWorkerAdmission(machine: string): void;
};

export class RexTerminals {
  private readonly inspector: RexInspector;
  constructor(
    private readonly runtime: DeckRuntime, private readonly harness: Harness, private readonly line: AdmissionLine,
    private readonly config: RuntimeConfig, private readonly extensions: InstalledExtensions,
  ) { this.inspector = new RexInspector(runtime, harness, config.host); }

  // Legacy internal admission retains its one-attempt rule. Only explicit public
  // open/reopen opts into a new attempt; accepted native operations never replay.
  allocateTerminal(id: string, requestId: string, target: RexTarget, signal?: AbortSignal, expectedBinding?: Binding, replacement?: { priorTaskId: number; sessionId?: string }): Promise<TaskId<RexResult>> {
    return this.line.serial(async () => {
      signal?.throwIfAborted();
      if (typeof requestId !== "string" || !requestId || requestId.length > 200) throw new DeckError("invalid", "Invalid Rex allocation request ID");
      let saved: RexTarget;
      try { saved = rexTarget(target); } catch { throw new DeckError("invalid", "Rex allocation needs an explicit local target and client"); }
      const hash = createHash("sha256").update(JSON.stringify([id, this.runtime.hubId, saved])).digest("hex");
      const chat = await this.line.mutableChat(id);
      return chat.commit(async (tx) => {
        const receipt = await tx.doc(RexRequest, chat.id, requestId, hash);
        if (receipt.hash !== hash) throw new DeckError("conflict", "Rex allocation request ID reused with different launch arguments");
        if (receipt.taskId) {
          const original = (await tx.task(receipt.taskId as TaskId))?.input as { binding: Binding } | undefined;
          if (expectedBinding && (original?.binding.machineId !== expectedBinding.machineId || original?.binding.cwd !== expectedBinding.cwd)) throw new DeckError("conflict", "Rex allocation request ID reused with another host/cwd");
          return receipt.taskId as TaskId<RexResult>;
        }
        if (!await rexCoherent(tx, chat.id)) throw new DeckError("invalid", "Rex allocation requires a managed ownerless task with a coherent saved worker/cwd");
        const current = await tx.doc(ChatDoc, chat.id);
        if (expectedBinding && (current.machineId !== expectedBinding.machineId || current.cwd !== expectedBinding.cwd)) throw new DeckError("settings_changed", "Saved Rex worker/cwd changed");
        if (!this.runtime.localFiles) throw new DeckError("offline", "Rex allocation requires the assigned native worker");
        const doc = await tx.doc(RexDoc, chat.id);
        if (doc.taskId && (!replacement || saved.bootstrap?.kind === "here")) throw new DeckError("conflict", "This chat already has a Rex allocation attempt; use explicit open/reopen for a new attempt");
        if (replacement && doc.taskId !== replacement.priorTaskId) throw new DeckError("conflict", "Rex attempt changed; inspect before opening again");
        if (doc.taskId && (await tx.task(doc.taskId as TaskId))?.state.status !== "terminal") throw new DeckError("busy", "Rex creation is still pending; inspect status before another attempt");
        signal?.throwIfAborted();
        // Exact request replay returned above, before touching the global fence.
        // The private native HERE record still authorizes only its pinned chat;
        // this reservation prevents competing canonical allocations across roots.
        const blockKey = saved.bootstrap?.kind === "here" ? createHash("sha256").update(JSON.stringify([current.machineId, rexSocketPath(saved.server), saved.hostId, saved.instanceId, saved.bootstrap.blockId])).digest("hex") : undefined;
        const claimHash = createHash("sha256").update(JSON.stringify([hash, requestId])).digest("hex");
        const block = blockKey ? await tx.doc(RexHereBlock, blockKey, claimHash) : undefined;
        if (block && (block.hash !== claimHash || block.taskId)) throw new DeckError("conflict", "This Rex block already has an adoption reservation; no replacement or replay");
        if (saved.bootstrap?.kind === "here") {
          const conflict = await rexHereBlockConflict(tx, current.machineId, saved, saved.bootstrap.blockId);
          if (conflict) throw new DeckError("conflict", conflict === "limit" ? "Rex allocation history exceeds the safe adoption scan limit" : "This Rex block already has a canonical allocation or bootstrap claim");
          signal?.throwIfAborted();
        }
        const taskId = await this.createTerminalAllocation(tx, chat.id, current, saved, replacement?.sessionId);
        if (block) block.taskId = taskId;
        receipt.taskId = taskId;
        return taskId;
      }, context);
    });
  }

  // Shared admission path: always a new Pi task/allocation for this conversation.
  // Supplying a session is an exact Rex run intent, never a new-session fallback.
  private async createTerminalAllocation(tx: Tx, id: ConversationId, binding: Binding, target: RexTarget, sessionId?: string): Promise<TaskId<RexResult>> {
    const doc = await tx.doc(RexDoc, id);
    const plan = { ...target, chatId: String(id), hubId: this.runtime.hubId, label: `deck-${this.runtime.hubId.slice(0, 8)}-chat-${id}`, allocationId: randomUUID(), ...(sessionId ? { sessionId } : {}) };
    if (Buffer.byteLength(JSON.stringify(plan)) > 16 * 1024) throw new DeckError("invalid", "Rex launch intent is too large");
    const taskId = await tx.createTask(this.extensions.allocate, { binding: { machineId: binding.machineId, cwd: binding.cwd }, plan }, { ownership: { kind: "conversation" } });
    if (doc.binding) doc.previousBinding = doc.binding;
    delete doc.binding; delete doc.startup; delete doc.reconciliationTaskId;
    doc.taskId = taskId; doc.allocationId = plan.allocationId;
    return taskId;
  }

  // First claim of an already-running, native-provenanced wizard or HERE block. The
  // native worker checks its private record, exact process and saved task host.
  // Exact retries retrieve the same Pi allocation task; they do not re-adopt.
  async adoptTerminal(args: RexAdoptArgs): Promise<RexAdoptAck> {
    if (!validArgs("rex_adopt", args) || !this.runtime.rexClient || !this.runtime.localFiles) throw new DeckError("invalid", "Invalid bootstrap adoption");
    const chat = await this.runtime.chat(args.chatId);
    const binding = await this.harness.snapshot(ChatDoc, chat.id, context);
    if (!binding || binding.kind !== "task") throw new DeckError("invalid", "Bootstrap adoption requires a saved task");
    const remote = binding.machineId === this.runtime.localMachineId ? undefined : this.config.host?.rexClientFor?.(binding.machineId);
    if (binding.machineId !== this.runtime.localMachineId && !remote) throw new DeckError("offline", "Assigned worker lacks a registered client; no fallback");
    const target = rexTarget({ ...args.target, client: remote?.executable ?? this.runtime.rexClient, port: args.port, bootstrap: args.bootstrap, clientState: args.bootstrap.root, ...(remote ? { workerSocket: remote.socket } : {}) });
    const taskId = await this.runtime.allocateTerminal(args.chatId, args.requestId, target, undefined, { machineId: binding.machineId, cwd: binding.cwd });
    const task = await this.harness.getTask(taskId, context);
    const input = task?.input as RexInput | undefined;
    if (!input?.plan.allocationId || input.plan.bootstrap?.id !== args.bootstrap.id || input.plan.bootstrap.blockId !== args.bootstrap.blockId || input.plan.bootstrap.kind !== args.bootstrap.kind) throw new DeckError("conflict", "Bootstrap admission unconfirmed");
    return { version: 1, hubId: this.runtime.hubId, chatId: args.chatId, requestId: args.requestId, taskId: String(taskId), allocationId: input.plan.allocationId };
  }

  // Best-effort explicit terminal management, not a model tool or replay loop.
  async openTerminal(args: RexOpenArgs): Promise<RexOpenAck> {
    if (!validArgs("rex_open", args)) throw new DeckError("invalid", "Invalid Rex open arguments");
    if (!this.runtime.rexClient || !this.runtime.localFiles) throw new DeckError("offline", "Public Rex open requires the native hub launcher");
    const chat = await this.runtime.chat(args.chatId);
    const doc = await this.harness.snapshot(RexDoc, chat.id, context);
    const prior = doc?.taskId ? await this.harness.getTask(doc.taskId as TaskId, context) : undefined;
    const original = prior?.input as RexInput | undefined;
    if (original && args.target && (["executable", "server", "hostId", "instanceId"] as const).some((key) => args.target![key] !== undefined && args.target![key] !== original.plan[key])) throw new DeckError("conflict", "Rex target differs from the saved attempt; server migration is not supported");
    // Only first open resolves defaults. Never silently retarget saved attempts
    // after PATH/default server changes, nor resolve on the client's computer.
    const target = original?.plan ?? (validResolvedTarget(args.target) ? args.target : await this.inspector.resolveTarget(args.chatId, args.target ?? {}));
    const machine = (await this.harness.snapshot(ChatDoc, chat.id, context))?.machineId;
    if (!machine) throw new DeckError("invalid", "Task has no saved execution binding");
    const remote = machine === this.runtime.localMachineId ? undefined : this.config.host?.rexClientFor?.(machine);
    if (machine !== this.runtime.localMachineId && !remote) throw new DeckError("offline", "Assigned worker lacks a registered task client; no local fallback");
    const saved = rexTarget({ ...target, client: remote?.executable ?? this.runtime.rexClient, port: args.port, ...(remote ? { workerSocket: remote.socket } : {}) });
    // An ordinary explicit reopen creates a new terminal, never another claim
    // on the original creation wizard (which may have exited long ago).
    delete saved.bootstrap;
    const ack = (taskId: number, status: RexOpenAck["status"]): RexOpenAck => ({ version: 1, chatId: args.chatId, requestId: args.requestId, taskId: String(taskId), status, completion: "not_waited", bestEffort: true });
    // Retrieving an admitted request does not inspect/create or rewrite its plan.
    const receipt = await this.harness.snapshot(RexRequest, chat.id, args.requestId, context);
    if (receipt?.taskId) return ack(await this.runtime.allocateTerminal(args.chatId, args.requestId, saved), "admitted");
    if (prior && prior.state.status !== "terminal") throw new DeckError("busy", "Rex creation is still pending; inspect status before another attempt");
    if (args.confirmedOnly && prior && !doc?.binding && (prior.state.status !== "terminal" || prior.state.outcome.status !== "completed" || (prior.state.outcome.result as RexResult)?.status !== "not_allocated")) throw new DeckError("conflict", "Previous Rex allocation is unconfirmed; inspect/reconcile it before an explicit new attempt. Resume did not create a terminal");
    let sessionId: string | undefined;
    if (doc?.binding) {
      const sample = await this.runtime.inspectTerminal(args.chatId);
      if (sample.status !== "sampled" || !sample.observation) throw new DeckError("conflict", "Rex inspection unavailable or changed; no new terminal requested");
      const state = sample.observation.state;
      if (state === "running") return ack(doc.taskId, "reused");
      if (state === "exited" || state === "client_exited" || state === "missing_terminal") sessionId = doc.binding.sessionId;
      else if (state !== "missing_session") throw new DeckError("conflict", "Rex terminal is pending, unavailable or inconclusive; no new terminal requested");
    }
    const taskId = await this.runtime.allocateTerminal(args.chatId, args.requestId, saved, undefined, undefined, { priorTaskId: doc?.taskId ?? 0, ...(sessionId ? { sessionId } : {}) });
    return ack(taskId, "admitted");
  }

  // Parent-scoped opening is not rex_open on a foreign chat. It derives the
  // entire destination from confirmed parent provenance and never adopts context.
  openManagedChild(args: OpenManagedChildArgs): Promise<OpenManagedChildAck> {
    const guard = this.line.guard();
    return this.line.serial(async () => {
      if (!validArgs("open_managed_child", args)) throw new DeckError("invalid", "Invalid managed child open arguments");
      const parent = await this.runtime.chat(args.chatId), child = await this.runtime.chat(args.childId);
      if (parent.id === child.id) throw new DeckError("invalid", "Managed child open requires a direct child");
      if (!this.runtime.rexClient || !this.runtime.localFiles) throw new DeckError("offline", "Same-session child opening requires a verified parent Rex binding and native launcher; no fallback");
      const capture = async () => {
        const records = await this.harness.commit(async tx => [await tx.conversation(parent.id), await tx.conversation(child.id)], context);
        const parentBinding = await this.harness.snapshot(ChatDoc, parent.id, context);
        const childBinding = await this.harness.snapshot(ChatDoc, child.id, context);
        const parentAgent = await this.harness.snapshot(AgentDoc, parent.id, context);
        const childAgent = await this.harness.snapshot(AgentDoc, child.id, context);
        const parentRex = await this.harness.snapshot(RexDoc, parent.id, context);
        const childRex = await this.harness.snapshot(RexDoc, child.id, context);
        if (!independentDeckChat(records[0], parentBinding, this.runtime.main.id) || !independentDeckChat(records[1], childBinding, this.runtime.main.id)
          || !parentBinding || !childBinding || childBinding.kind !== "task" || childBinding.managedParentChatId !== args.chatId
          || childBinding.machineId !== parentBinding.machineId || childBinding.cwd !== parentBinding.cwd
          || parentAgent?.cwd !== parentBinding.cwd || childAgent?.cwd !== childBinding.cwd) throw new DeckError("invalid", "Same-session open requires an independent parent and direct managed child with matching saved host/cwd");
        const parentTask = parentRex?.taskId ? await this.harness.getTask(parentRex.taskId as TaskId, context) : undefined;
        const original = parentTask?.input as RexInput | undefined, binding = parentRex?.binding;
        if (!binding || !parentTask || parentTask.kind !== REX_KIND || parentTask.conversationId !== parent.id || !original || !validRexAllocationPlan(original.plan)
          || original.plan.chatId !== args.chatId || original.plan.hubId !== this.runtime.hubId || original.plan.allocationId !== parentRex?.allocationId
          || original.binding.machineId !== parentBinding.machineId || original.binding.cwd !== parentBinding.cwd
          || binding.chatId !== args.chatId || binding.hubId !== this.runtime.hubId || binding.taskId !== String(parentTask.id)
          || binding.machineId !== parentBinding.machineId || binding.cwd !== parentBinding.cwd
          || binding.server !== original.plan.server || binding.hostId !== original.plan.hostId || binding.instanceId !== original.plan.instanceId) throw new DeckError("conflict", "Parent has no verified saved Rex binding; same-session child open refused (including --here without Rex); no new-session fallback");
        this.line.requireWorkerAdmission(parentBinding.machineId);
        return { parentBinding, childBinding, parentCwd: parentAgent.cwd, childCwd: childAgent.cwd, parentRex, childRex, original, binding };
      };
      const before = await capture(), { parentBinding, original, binding } = before;
      const destination = { executable: original.plan.executable, server: binding.server, hostId: binding.hostId, instanceId: binding.instanceId, sessionId: binding.sessionId };
      // Client executable/socket changes do not change an already admitted intent.
      // Parent, child, saved host/cwd, target, session and caller port DO.
      const hash = createHash("sha256").update(JSON.stringify(["deck.managed-child-open.v1", this.runtime.hubId, args.chatId, args.childId, args.port, parentBinding.machineId, parentBinding.cwd, destination])).digest("hex");
      const ack = (taskId: number, status: RexOpenAck["status"]): OpenManagedChildAck => ({ parentChatId: args.chatId, childId: args.childId, ack: { version: 1, chatId: args.childId, requestId: args.requestId, taskId: String(taskId), status, completion: "not_waited", bestEffort: true } });
      const receipt = await this.harness.snapshot(ManagedChildOpenRequest, args.requestId, context);
      if (receipt) {
        if (receipt.hash !== hash) throw new DeckError("conflict", "Managed child open ID already names another parent, child or Rex session");
        if (receipt.taskId) return ack(receipt.taskId, receipt.status);
      }
      const sample = await this.runtime.inspectTerminal(args.chatId);
      if (sample.status !== "sampled" || sample.taskId !== String(before.parentRex.taskId) || !sample.observation
        || !["running", "exited", "client_exited", "missing_terminal"].includes(sample.observation.state)
        || sample.observation.scope.sessionId !== binding.sessionId) throw new DeckError("conflict", "Parent Rex session is unavailable or unconfirmed; no child terminal requested");
      let reuse = false;
      if (before.childRex?.taskId) {
        const task = await this.harness.getTask(before.childRex.taskId as TaskId, context), input = task?.input as RexInput | undefined;
        if (!task || task.state.status !== "terminal") throw new DeckError("busy", "Child Rex creation is still pending; no new attempt requested");
        // Never migrate a child's existing attempt from a different session,
        // including an unconfirmed allocation which may already have run.
        if (task.kind !== REX_KIND || task.conversationId !== child.id || !input || !validRexAllocationPlan(input.plan)
          || input.plan.chatId !== args.childId || input.plan.hubId !== this.runtime.hubId || input.plan.allocationId !== before.childRex.allocationId || input.plan.sessionId !== binding.sessionId
          || input.binding.machineId !== parentBinding.machineId || input.binding.cwd !== parentBinding.cwd
          || (["executable", "server", "hostId", "instanceId"] as const).some(key => input.plan[key] !== destination[key])) throw new DeckError("conflict", "Child Rex attempt does not belong to the parent's saved session");
        if (before.childRex.binding) {
          const childSample = await this.runtime.inspectTerminal(args.childId);
          if (childSample.status !== "sampled" || !childSample.observation || childSample.observation.scope.sessionId !== binding.sessionId
            || !["running", "exited", "client_exited", "missing_terminal"].includes(childSample.observation.state)) throw new DeckError("conflict", "Child Rex state is unconfirmed; no new terminal requested");
          reuse = childSample.observation.state === "running";
        } else if (task.state.outcome.status !== "completed" || (task.state.outcome.result as RexResult)?.status !== "not_allocated") throw new DeckError("conflict", "Previous child Rex allocation is unconfirmed; inspect/reconcile before an explicit new attempt");
      }
      const remote = parentBinding.machineId === this.runtime.localMachineId ? undefined : this.config.host?.rexClientFor?.(parentBinding.machineId);
      if (parentBinding.machineId !== this.runtime.localMachineId && !remote) throw new DeckError("offline", "Assigned worker lacks a current registered client; no local fallback");
      const target = rexTarget({ ...destination, client: remote?.executable ?? this.runtime.rexClient, port: args.port,
        ...(remote ? { workerSocket: remote.socket } : {}), ...(original.plan.clientState ? { clientState: original.plan.clientState } : {}) });
      // Inspection is a sample, not an admission lease. Preserve the outer scope
      // across serial's context exit and recheck it after all awaited native reads.
      if (JSON.stringify(await capture()) !== JSON.stringify(before)) throw new DeckError("conflict", "Parent/child Rex binding changed before admission; no terminal requested");
      await guard?.();
      return child.commit(async tx => {
        const parentRecord = await tx.conversation(parent.id), childRecord = await tx.conversation(child.id);
        const currentParent = await tx.doc(ChatDoc, parent.id), currentChild = await tx.doc(ChatDoc, child.id);
        const parentAgent = await tx.doc(AgentDoc, parent.id), childAgent = await tx.doc(AgentDoc, child.id);
        const parentRex = await tx.doc(RexDoc, parent.id), childRex = await tx.doc(RexDoc, child.id);
        if (!independentDeckChat(parentRecord, currentParent, this.runtime.main.id) || !independentDeckChat(childRecord, currentChild, this.runtime.main.id)
          || JSON.stringify(currentParent) !== JSON.stringify(before.parentBinding) || JSON.stringify(currentChild) !== JSON.stringify(before.childBinding)
          || parentAgent.cwd !== before.parentCwd || childAgent.cwd !== before.childCwd
          || JSON.stringify(parentRex) !== JSON.stringify(before.parentRex) || JSON.stringify(childRex) !== JSON.stringify(before.childRex ?? { taskId: 0 })) throw new DeckError("conflict", "Parent/child relation or Rex target changed before allocation");
        this.line.requireWorkerAdmission(parentBinding.machineId);
        const receipt = await tx.doc(ManagedChildOpenRequest, args.requestId, hash);
        if (receipt.hash !== hash) throw new DeckError("conflict", "Managed child open request identity changed");
        if (receipt.taskId) return ack(receipt.taskId, receipt.status);
        const taskId = reuse ? childRex.taskId : await this.createTerminalAllocation(tx, child.id, currentChild, target, binding.sessionId);
        receipt.taskId = taskId; receipt.status = reuse ? "reused" : "admitted";
        return ack(taskId, receipt.status);
      }, context);
    });
  }

  async terminalStatus(id: string): Promise<RexStatusSnapshot> {
    const chat = await this.runtime.chat(id);
    const doc = await this.harness.snapshot(RexDoc, chat.id, context);
    const task = doc?.taskId ? await this.harness.getTask(doc.taskId as TaskId, context) : undefined;
    let status: RexStatusSnapshot["status"] = doc?.taskId ? "uncertain" : "unallocated";
    if (task) {
      status = "pending";
      if (task.state.status === "terminal") {
        const outcome = task.state.outcome;
        const result = outcome.status === "completed" ? outcome.result as RexResult : undefined;
        status = result && ["allocated", "not_allocated", "uncertain", "aborted"].includes(result.status) ? result.status : outcome.status === "aborted" ? "aborted" : "uncertain";
      }
    }
    // Like other live views these reads are samples, not an atomic health lease.
    // A binding commit observed after our document sample needs another read.
    if (status === "allocated" && !doc?.binding) status = "pending";
    return { version: 1, hubId: this.runtime.hubId, chatId: id, taskId: doc?.taskId ? String(doc.taskId) : null, status, binding: doc?.binding ?? null, previousBinding: doc?.previousBinding ?? null, bestEffort: true };
  }

  // Explicit internal provenance repair only. Never creates/replaces Rex objects.
  reconcileTerminal(id: string, requestId: string, signal?: AbortSignal, expectedBinding?: Binding): Promise<TaskId<ReconcileResult>> {
    return this.line.serial(async () => {
      signal?.throwIfAborted();
      if (typeof requestId !== "string" || !requestId || requestId.length > 200) throw new DeckError("invalid", "Invalid Rex reconciliation request ID");
      const hash = createHash("sha256").update(JSON.stringify([id, this.runtime.hubId])).digest("hex");
      const chat = await this.line.mutableChat(id);
      return chat.commit(async (tx) => {
        const receipt = await tx.doc(RexReconcileRequest, chat.id, requestId, hash);
        if (receipt.hash !== hash) throw new DeckError("conflict", "Rex reconciliation identity changed");
        if (receipt.taskId) {
          const input = (await tx.task(receipt.taskId as TaskId))?.input as { binding: Binding } | undefined;
          if (expectedBinding && (input?.binding.machineId !== expectedBinding.machineId || input?.binding.cwd !== expectedBinding.cwd)) throw new DeckError("conflict", "Rex reconciliation request ID reused with another host/cwd");
          return receipt.taskId as TaskId<ReconcileResult>;
        }
        if (!await rexCoherent(tx, chat.id)) throw new DeckError("invalid", "Rex reconciliation requires the original ownerless task worker/cwd");
        const current = await tx.doc(ChatDoc, chat.id); const doc = await tx.doc(RexDoc, chat.id);
        if (expectedBinding && (current.machineId !== expectedBinding.machineId || current.cwd !== expectedBinding.cwd)) throw new DeckError("settings_changed", "Saved Rex worker/cwd changed");
        if (!this.runtime.localFiles) throw new DeckError("offline", "Rex reconciliation requires the assigned native worker");
        if (doc.binding) throw new DeckError("conflict", "Rex binding is already known; use fresh inspection, not reconciliation");
        const original = doc.taskId ? await tx.task(doc.taskId as TaskId) : undefined;
        const input = original?.input as RexInput | undefined;
        if (!original || original.kind !== REX_KIND || original.conversationId !== chat.id || !input?.binding || !validRexAllocationPlan(input.plan) || input.plan.chatId !== id || input.plan.hubId !== this.runtime.hubId || (input.plan.allocationId ?? undefined) !== doc.allocationId || input.binding.machineId !== current.machineId || input.binding.cwd !== current.cwd) throw new DeckError("conflict", "Rex reconciliation needs the original saved allocation intent");
        if (original.state.status !== "terminal") throw new DeckError("busy", "Wait for the original Rex allocation task to settle");
        if (doc.reconciliationTaskId && (await tx.task(doc.reconciliationTaskId as TaskId))?.state.status !== "terminal") throw new DeckError("busy", "Rex reconciliation already in progress");
        const request = allocationRequest(doc.taskId, input);
        if (!validRexAllocationReceiptQuery({ operationId: String(doc.taskId), request }) || Buffer.byteLength(request) > 128 * 1024) throw new DeckError("invalid", "Rex reconciliation intent is too large");
        signal?.throwIfAborted();
        const taskId = await tx.createTask(this.extensions.reconcile, { allocationTaskId: doc.taskId, binding: { machineId: current.machineId, cwd: current.cwd }, request }, { ownership: { kind: "conversation" } });
        doc.reconciliationTaskId = taskId; receipt.taskId = taskId; return taskId;
      }, context);
    });
  }

  // Fresh read only, internal trusted operator API. No allocation or health write.
  inspectTerminal(id: string, signal?: AbortSignal) { return this.inspector.inspect(id, signal); }

  async terminalBinding(id: string) {
    const chat = await this.runtime.chat(id);
    return (await this.harness.snapshot(RexDoc, chat.id, context))?.binding;
  }

  // Startup observation only: never adopts objects, restarts work, or reports
  // current health. The client uses its native REX_BLOCK, not a block argv flag.
  registerTerminalStartup(id: string, allocationId: string, blockId: string) {
    return this.line.serial(async () => {
      if (!rexUuid(allocationId) || !rexBlock(blockId)) throw new DeckError("invalid", "Invalid Rex startup identity");
      const chat = await this.runtime.chat(id);
      return chat.commit(async (tx) => {
        const doc = await tx.doc(RexDoc, chat.id);
        const task = doc.taskId ? await tx.task(doc.taskId as TaskId) : undefined;
        const input = task?.input as RexInput | undefined;
        if (!task || task.kind !== REX_KIND || task.conversationId !== chat.id || doc.allocationId !== allocationId || input?.plan.allocationId !== allocationId || input.plan.hubId !== this.runtime.hubId || input.plan.chatId !== id) throw new DeckError("conflict", "Rex startup does not match the saved allocation intent");
        if (!await rexCoherent(tx, chat.id, input.binding)) throw new DeckError("settings_changed", "Rex startup requires the original ownerless task worker/cwd");
        if ((doc.startup && doc.startup.blockId !== blockId) || (doc.binding && doc.binding.blockId !== blockId)) throw new DeckError("conflict", "Rex startup block conflicts with saved allocation evidence");
        doc.startup = { blockId };
        // Startup was just recorded and a conflicting binding refused above.
        return { ...rexStartup(id, doc), taskId: String(task.id), observation: doc.binding ? "matched" as const : "unbound" as const, allocationId, blockId, registered: true as const };
      }, context);
    });
  }

  async terminalStartup(id: string) {
    const chat = await this.runtime.chat(id);
    return rexStartup(id, await this.harness.snapshot(RexDoc, chat.id, context));
  }

  // The saved Rex document and the allocation task it names.
  async terminalAttempt(id: ConversationId) {
    const doc = await this.harness.snapshot(RexDoc, id, context);
    return { doc, task: doc?.taskId ? await this.harness.getTask(doc.taskId as TaskId, context) : undefined };
  }
}
