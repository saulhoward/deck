import { messageContent } from "./message-content.js";
import { subagentView } from "./subagent-view.js";
import { AgentDoc } from "@earendil-works/pi-durable";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import type { Readable, Writable } from "node:stream";
import { ChatDoc } from "./chat-doc.js";
import { DeckError } from "./deck-error.js";
import type { DeckRuntime } from "./deck.js";
import { independentDeckChat } from "./managed-child.js";
import { agentNameFields } from "./agent-names.js";
import { briefFields } from "./task-brief.js";
import type { Login } from "./login.js";
import { encodeFrame, FrameDecoder, FrameSizeError, PROTOCOL_VERSION } from "./protocol.js";
import { responseFrame } from "./responses.js";
import { parseRequest, subagentReadArgs } from "./command-semantics.js";
import { validRequestEnvelope, type CommandArgs, type CommandResult, type HubCommand, type HubRequest, type ResponseEnvelope, type ToolInventory } from "./generated/contracts.js";

export type Session = { runtime: DeckRuntime; login?: Login | undefined; taskClient?: boolean; pinnedTaskId?: string | undefined };
type Context = Session & { id: string; hubId?: string | undefined };
// Pi hands back readonly arrays; a result never needs mutating after dispatch.
type Result<T> = T extends readonly (infer U)[] ? readonly Result<U>[] : T extends object ? { readonly [P in keyof T]: Result<T[P]> } : T;
type Handlers = { readonly [K in HubCommand]: (args: CommandArgs[K], ctx: Context) => Promise<Result<CommandResult[K]>> };
const loginRequired = (login: Login | undefined) => { if (!login) throw new DeckError("invalid", "Login unsupported in this mode"); return login; };
const refuseTaskClient = ({ taskClient }: Context, message: string) => { if (taskClient) throw new DeckError("invalid", message); };
const pinned = ({ taskClient, pinnedTaskId }: Context, chatId: string, message: string) => { if (taskClient && (!pinnedTaskId || chatId !== pinnedTaskId)) throw new DeckError("invalid", message); };

const handlers: Handlers = {
  async login_start({ requestId }, { login }) {
    if (!login) throw new DeckError("invalid", "ChatGPT login requires a real-provider hub or offline deck login openai");
    return login.start(requestId);
  },
  async login_status(_args, { login }) { return login?.snapshot() ?? { status: "unsupported" }; },
  async login_cancel({ loginId }, { login }) { return loginRequired(login).cancel(loginId); },
  async login_reply({ loginId, promptId, answer }, { login }) { return loginRequired(login).answer(loginId, promptId, answer); },
  async subagent_view(args, ctx) {
    return subagentView(ctx.runtime, args, (command, chatId) => {
      const nested = parseRequest({ version: 1, id: ctx.id, ...(ctx.hubId === undefined ? {} : { hubId: ctx.hubId }), command, args: subagentReadArgs(args, chatId) });
      if (!nested) throw new DeckError("invalid", "Invalid subagent read options");
      return dispatch(nested, { runtime: ctx.runtime, taskClient: true });
    });
  },
  async status(args, { runtime, taskClient = false, pinnedTaskId }) {
    const chat = args.chatId === undefined ? runtime.main : await runtime.chat(args.chatId);
    const saved = await runtime.harness.snapshot(ChatDoc, chat.id, context);
    const model = (await chat.agent(context)).model;
    const savedAgent = await runtime.harness.snapshot(AgentDoc, chat.id, context);
    const record = await runtime.harness.commit(tx => tx.conversation(chat.id), context);
    const managed = (!taskClient || pinnedTaskId === String(chat.id)) && independentDeckChat(record, saved, runtime.main.id);
    let inventory: { toolInventory?: ToolInventory; toolInventoryStatus: "ready" | "unavailable" };
    try { inventory = { toolInventory: await runtime.toolInventory(String(chat.id)), toolInventoryStatus: "ready" }; }
    catch { inventory = { toolInventoryStatus: "unavailable" }; } // No stale/partial projection or diagnostic payload.

    // Project Deck metadata without rewriting retained documents. Pi model
    // parameters and global inspection records remain compatible opaque data.
    const binding = saved && { ...agentNameFields(saved), machineId: saved.machineId, cwd: saved.cwd, kind: saved.kind, title: saved.title, ...(saved.parentChatId === undefined ? {} : { parentChatId: saved.parentChatId }), ...(saved.ownerTaskId === undefined ? {} : { ownerTaskId: saved.ownerTaskId }), ...(saved.managedParentChatId === undefined ? {} : { managedParentChatId: saved.managedParentChatId }), ...(saved.brief ? { brief: saved.brief } : {}) };
    return { ...inventory, ...(runtime.authentication ? { authentication: runtime.authentication } : {}), ...(!taskClient && runtime.localMachineId ? { machineId: runtime.localMachineId } : {}), implementation: runtime.implementation, hubId: runtime.hubId, ...(managed && saved?.kind === "task" && savedAgent?.cwd === saved.cwd && runtime.supportsHereAdoption(saved.machineId) ? { rexHereAdopt: 1 } : {}), ...(managed ? { managedChildren: 1 } : {}), ...(taskClient ? {} : { hostInventory: 1, rexAdopt: 1 }), rexOpen: runtime.rexClient && runtime.localFiles ? 1 : 0, mainChatId: String(runtime.main.id), chatId: String(chat.id), ...(binding ? { binding } : {}), ...(taskClient ? {} : { activity: await runtime.harness.inspect(context) }), ...(model ? { provider: model.provider, model: taskClient ? { provider: model.provider, modelId: model.modelId } : model } : {}), tools: runtime.localFiles ? "native-files + bash" : "offline" };
  },
  async model_settings({ chatId }, { runtime }) { return runtime.modelSettings(chatId); },
  async set_model_settings(args, { runtime }) { return runtime.setModelSettings(args); },
  async rex_adopt(args, ctx) {
    refuseTaskClient(ctx, "Bootstrap adoption requires the hub control surface");
    return ctx.runtime.adoptTerminal(args);
  },
  async rex_open(args, ctx) {
    refuseTaskClient(ctx, "Rex open requires the hub control surface");
    return ctx.runtime.openTerminal(args);
  },
  async rex_status({ chatId }, { runtime }) { return runtime.terminalStatus(chatId); },
  async rex_inspect({ chatId }, { runtime }) { return runtime.inspectTerminal(chatId); },
  async rex_startup({ chatId, allocationId, blockId }, { runtime }) { return runtime.registerTerminalStartup(chatId, allocationId, blockId); },
  async activity(args, { runtime }) { return runtime.activity(args.chatId ?? String(runtime.main.id), args.includeAgentStatus === true, args.includeSubagents === true, args.includeChildren === true); },
  async progress(args, { runtime }) { return runtime.progress(args.chatId ?? String(runtime.main.id)); },
  async mcp_catalog(_args, ctx) {
    refuseTaskClient(ctx, "MCP configuration requires the hub control surface");
    return ctx.runtime.mcpCatalog();
  },
  async tool_profiles({ chatId }, ctx) {
    refuseTaskClient(ctx, "MCP configuration requires the hub control surface");
    return ctx.runtime.toolProfiles(chatId);
  },
  async set_tool_profiles(args, ctx) {
    refuseTaskClient(ctx, "MCP configuration requires the hub control surface");
    return ctx.runtime.setToolProfiles(args);
  },
  async list_hosts(_args, { runtime }) { return runtime.hosts(); },
  async list_chats(args, { runtime }) { return runtime.listChats(args); },
  async create_managed_child(args, ctx) {
    pinned(ctx, args.parentChatId, "Managed child creation requires the pinned parent");
    const brief = briefFields(args);
    const chat = await ctx.runtime.createManagedChild(args.parentChatId, args.title, args.requestId, brief);
    return { chatId: String(chat.id), parentChatId: args.parentChatId, brief };
  },
  async open_managed_child(args, ctx) {
    pinned(ctx, args.chatId, "Managed child open requires the pinned parent");
    return ctx.runtime.openManagedChild(args);
  },
  async create_task(args, ctx) {
    refuseTaskClient(ctx, "Task creation requires the hub control surface");
    const brief = briefFields(args);
    const chat = await ctx.runtime.createTask(args.title, { machineId: args.machineId, cwd: args.cwd }, args.requestId, undefined, brief);
    return { chatId: String(chat.id), ...(Object.keys(brief).length ? { brief } : {}) };
  },
  async import_instructions(args, { runtime }) {
    const { chatId, requestId } = args;
    const taskId = await runtime.importInstructions(chatId, requestId, undefined, { machineId: args.machineId, cwd: args.cwd }, args.source);
    return { chatId, requestId, taskId: String(taskId), admitted: true, completion: "not_waited" };
  },
  async instruction_status(args, { runtime }) { return runtime.instructionsStatus(args.chatId ?? String(runtime.main.id), args.taskId); },
  async admit(args, { runtime }) {
    const submission = await runtime.admit(args.chatId, { requestId: args.requestId, text: args.text, mode: args.mode });
    return { submissionId: String(submission.id) };
  },
  async message_content(args, { runtime }) { return messageContent(runtime, args); },
  async history(args, { runtime, id }) {
    const chatId = args.chatId;
    const page = await runtime.history(chatId, { ...(args.limit === undefined ? {} : { limit: args.limit }), ...(args.before === undefined ? {} : { before: args.before }), ...(args.after === undefined ? {} : { after: args.after }) });
    const canonical = { ...page, ...(args.includeActivity ? { activity: await runtime.activity(chatId, args.includeAgentStatus === true, args.includeSubagents === true, args.includeChildren === true) } : {}) };
    if (!args.includeProgress && !args.includeInstructions) return canonical;
    const combined = { ...canonical, ...(args.includeProgress ? { progress: await runtime.progress(chatId) } : {}), ...(args.includeInstructions ? { instructions: await runtime.instructionsStatus(chatId) } : {}) };
    // Optional previews/instruction samples never make fitting canonical history fail.
    // Canonical oversize pages still get the usual too_large/adaptive retry path.
    try { encodeFrame({ version: PROTOCOL_VERSION, id, ok: true, result: combined }); }
    catch (error) {
      if (error instanceof FrameSizeError) return canonical;
      throw new DeckError("invalid_response", "Runtime response invalid; observation unchanged");
    }
    return combined;
  },
  async stop({ chatId }, { runtime, taskClient }) {
    // Remote scope is checked again inside admission. Keep trusted-local stop
    // independent of other admission requests; neither path waits for drainage.
    if (taskClient) await runtime.requestStop(chatId);
    else {
      const chat = await runtime.chat(chatId);
      void chat.abort(context).catch(() => { process.stderr.write("deck runtime: stop failed; inspect activity\n"); });
    }
    return { requested: true };
  },
};

// Requests arrive parsed: the table checked the args and the hub-ID rule.
export function dispatch<K extends HubCommand>(request: HubRequest<K>, session: Session): Promise<Result<CommandResult[K]>> {
  if (request.hubId !== undefined && request.hubId !== session.runtime.hubId) return Promise.reject(new DeckError("conflict", "Hub identity changed; reconnect to the intended hub. No command applied"));
  return handlers[request.command](request.args, { ...session, id: request.id, hubId: request.hubId });
}

// Admission returns promptly; long-running stop commands cannot monopolize the input loop.
// Bound both concurrent commands and the output queue. Pipe closure never means abort.
export async function serveIpc(runtime: DeckRuntime, input: Readable, output: Writable, login?: Login): Promise<void> {
  const decoder = input.pipe(new FrameDecoder());
  const fail = (error: Error) => { decoder.destroy(error); };
  input.on("error", fail);
  output.on("error", fail);
  const active = new Set<Promise<void>>();
  let writes: Promise<void> = Promise.resolve();
  const send = (value: ResponseEnvelope, request?: HubRequest) => {
    const frame = responseFrame(value, request);
    const write = writes.then(() => new Promise<void>((resolve, reject) => {
      output.write(frame, (error) => error ? reject(error) : resolve());
    }));
    writes = write;
    return write;
  };
  try {
    for await (const value of decoder) {
      if (!validRequestEnvelope(value)) throw new DeckError("invalid", "Invalid IPC envelope or version");
      const envelope = value, request = parseRequest(value);
      if (active.size >= 16 || !request) {
        await send({ version: 1, id: envelope.id, ok: false, error: request ? { code: "busy", message: "Too many outstanding commands" } : { code: "invalid", message: `Invalid ${envelope.command} arguments or hub identity` } });
        continue;
      }
      const job = (async () => {
        let response: ResponseEnvelope;
        try { response = { version: 1, id: request.id, ok: true, result: await dispatch(request, { runtime, login }) }; }
        catch (error) { response = { version: 1, id: request.id, ok: false, error: { code: error instanceof DeckError ? error.code : "runtime_failed", message: error instanceof DeckError ? error.message : "Runtime command failed" } }; }
        await send(response, request);
      })();
      active.add(job);
      // Keep a rejection handler attached even before EOF joins outstanding commands.
      void job.then(() => active.delete(job), () => { active.delete(job); input.destroy(); });
    }
    await Promise.all(active);
    await writes;
  } finally {
    input.unpipe(decoder);
    input.off("error", fail);
    output.off("error", fail);
    decoder.destroy();
  }
}
