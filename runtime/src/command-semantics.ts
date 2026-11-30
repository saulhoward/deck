// What the schema cannot state, one entry per hub command. The generated
// `commands` table owns each shape. `refine` keeps the legacy UTF-16 caps,
// cursor, brief and target rules for arguments; `correlate` binds a result to
// the request that asked for it. Both are total by construction.
import { commands, validHubRequest, validPiId, validRexUuid, validStatusSnapshot, type CommandArgs, type CommandResult, type HubCommand, type HubRequest, type McpGrant, type RexReadArgs, type RexStatusSnapshot, type StatusArgs, type StatusSnapshot, type SubagentViewArgs, type SubagentViewOperation, type SubagentViewReply, type TaskBrief } from "./generated/contracts.js";
import { validBrief, validBriefBinding } from "./task-brief.js";
import { validBootstrapClaim, validResolvedTarget, validTargetOptions } from "./rex-open-contracts.js";
import { briefOf, hasBrief, validManagedChildProblem, validManagedParent } from "./mutation-contracts.js";
import { validInventoryFields } from "./tool-inventory-contracts.js";
import { validLoginSnapshot } from "./status-login-contracts.js";
import { sameSelection, validModelSettingsSnapshot } from "./model-settings-contracts.js";
import { validActivity, validInstructions, validProgress } from "./view-contracts.js";
import { validDiscoveryPage } from "./discovery-contracts.js";
import { validHistoryPage } from "./history-contracts.js";
import { validMessageContentPage } from "./message-content-contracts.js";
import { validHosts } from "./host-inventory.js";
import { validCatalog } from "./mcp-contracts.js";

const units = (text: string, maximum: number) => text.length <= maximum;
// Nested reads take the selected operation's own arguments, minus chatId,
// which always names the resolved child.
const subagentOptions: { readonly [K in SubagentViewOperation]: readonly string[] } = {
  status: [], activity: ["includeAgentStatus", "includeSubagents"], progress: [], model_settings: [], message_content: ["entryId", "offset"],
  history: ["limit", "before", "after", "includeActivity", "includeProgress", "includeInstructions", "includeAgentStatus", "includeSubagents"],
};
export function subagentReadArgs(args: SubagentViewArgs, chatId: string): object {
  return { ...(typeof args.options === "object" && args.options !== null ? args.options : {}), chatId };
}
function validSubagentOptions(args: SubagentViewArgs): boolean {
  const options = args.options;
  if (options !== undefined && (typeof options !== "object" || options === null || Array.isArray(options) || Object.keys(options).some(key => !subagentOptions[args.operation].includes(key)))) return false;
  return validArgs(args.operation, subagentReadArgs(args, args.childId ?? "1"));
}

type Semantics<K extends HubCommand> = {
  refine(args: CommandArgs[K]): boolean;
  // Binds a result whose shape the table already checked to the request.
  correlate(args: CommandArgs[K], result: CommandResult[K], hubId: string | undefined): boolean;
};
const always = () => true;
const shapeOnly = { refine: always, correlate: always };
const echoesBrief = (args: TaskBrief, brief: TaskBrief | undefined) => validBrief(brief) && brief.problem === args.problem && brief.description === args.description;
const uniqueGrants = (grants: readonly McpGrant[]) => new Set(grants.map(g => `${g.machineId}/${g.profileId}`)).size === grants.length;
const rexHub = (hubId: string | undefined): hubId is string => validRexUuid(hubId);
function validStatus(args: StatusArgs, value: StatusSnapshot, hubId: string | undefined): boolean {
  if (value.hubId.length > 200 || value.chatId !== (args.chatId ?? value.mainChatId) || (hubId !== undefined && hubId !== value.hubId)) return false;
  if (!["offline", "native-files + bash"].includes(value.tools) || !validInventoryFields(value)) return false;
  if (value.provider !== undefined && value.model?.provider !== undefined && value.provider !== value.model.provider) return false;
  const binding = value.binding;
  return !binding || (validManagedParent(value.chatId, binding) && (binding.brief === undefined || validBrief(binding.brief)) && (binding.parentChatId === undefined) === (binding.ownerTaskId === undefined));
}
function validRexStatus(args: RexReadArgs, value: RexStatusSnapshot, hubId: string | undefined): boolean {
  if (!rexHub(hubId) || value.chatId !== args.chatId || value.hubId !== hubId || (value.status === "unallocated") !== (value.taskId === null) || (value.status === "allocated" && value.binding === null)) return false;
  return [value.binding, value.previousBinding].every((binding) => !binding || (binding.chatId === args.chatId && binding.hubId === hubId)) && (!value.binding || value.binding.taskId === value.taskId);
}
// A subagent read nests the selected operation's own reply, checked by its row.
function validSubagentRead(args: SubagentViewArgs, value: SubagentViewReply, hubId: string | undefined): boolean {
  if (hubId === undefined || value.hubId !== hubId || value.parentChatId !== args.chatId || value.operation !== args.operation || value.name !== args.name || Number(value.childId) <= Number(args.chatId) || (args.childId !== undefined && value.childId !== args.childId)) return false;
  if (Buffer.byteLength(JSON.stringify(value)) >= 1024 * 1024) return false;
  const nested = subagentReadArgs(args, value.childId);
  if (args.operation === "status" && (!validStatusSnapshot(value.result) || value.result.binding?.kind !== "subagent" || value.result.binding.parentChatId !== args.chatId || value.result.binding.ownerTaskId === undefined || value.result.activity !== undefined)) return false;
  return validArgs(args.operation, nested) && validResult(args.operation, nested, value.result, value.hubId);
}

export const semantics: { readonly [K in HubCommand]: Semantics<K> } = {
  status: { refine: always, correlate: validStatus },
  login_start: { refine: (a) => units(a.requestId, 200_000), correlate: (a, r) => validLoginSnapshot(r) && "id" in r && r.id === a.requestId },
  login_status: { refine: always, correlate: (_a, r) => validLoginSnapshot(r) },
  login_reply: { refine: (a) => [a.loginId, a.promptId, a.answer].every(text => units(text, 200_000)), correlate: always },
  login_cancel: { refine: (a) => units(a.loginId, 200_000), correlate: always },
  rex_open: { refine: (a) => a.target === undefined || validTargetOptions(a.target), correlate: (a, r, hubId) => rexHub(hubId) && r.chatId === a.chatId && r.requestId === a.requestId },
  rex_adopt: { refine: (a) => validResolvedTarget(a.target) && validBootstrapClaim(a.bootstrap), correlate: (a, r, hubId) => rexHub(hubId) && r.hubId === hubId && r.chatId === a.chatId && r.requestId === a.requestId },
  rex_status: { refine: always, correlate: validRexStatus },
  rex_inspect: { refine: always, correlate: (a, r, hubId) => rexHub(hubId) && r.chatId === a.chatId && r.hubId === hubId && r.finishedAtMs >= r.startedAtMs && (r.status === "sampled") === (r.observation !== null) && (!r.observation || (r.observation.state === "exited") === (r.observation.exitCode !== null)) },
  rex_startup: { refine: always, correlate: (a, r, hubId) => hubId !== undefined && r.chatId === a.chatId && r.allocationId === a.allocationId && r.blockId === a.blockId },
  activity: { refine: always, correlate: (a, r) => validActivity(r, a.chatId) },
  progress: { refine: always, correlate: (a, r) => validProgress(r, a.chatId) },
  list_chats: { refine: always, correlate: (a, r) => validDiscoveryPage(r, a) },
  list_hosts: { refine: always, correlate: (_a, r) => validHosts(r) },
  create_task: {
    refine: (a) => units(a.requestId, 200) && units(a.machineId, 200_000) && (hasBrief(a) ? validBriefBinding(a.title, a.cwd) && validBrief(briefOf(a)) : [a.title, a.cwd].every(text => units(text, 200_000))),
    correlate: (a, r) => hasBrief(a) ? echoesBrief(a, r.brief) : r.brief === undefined,
  },
  create_managed_child: {
    refine: (a) => units(a.requestId, 200) && (a.title === undefined ? validManagedChildProblem({ problem: a.problem, description: a.description }) : validBriefBinding(a.title, "/")) && validBrief(briefOf(a)),
    correlate: (a, r, hubId) => hubId !== undefined && Number(r.parentChatId) < Number(r.chatId) && r.parentChatId === a.parentChatId && echoesBrief(a, r.brief),
  },
  open_managed_child: {
    refine: (a) => Number(a.childId) > Number(a.chatId),
    correlate: (a, r, hubId) => rexHub(hubId) && r.parentChatId === a.chatId && r.childId === a.childId && r.ack.chatId === a.childId && r.ack.requestId === a.requestId,
  },
  mcp_catalog: { refine: always, correlate: (_a, r) => validCatalog(r) && Buffer.byteLength(JSON.stringify(r)) <= 256 * 1024 },
  tool_profiles: { refine: always, correlate: (a, r) => r.chatId === a.chatId && uniqueGrants(r.profiles) },
  set_tool_profiles: {
    refine: (a) => uniqueGrants(a.profiles),
    correlate: (a, r) => r.chatId === a.chatId && uniqueGrants(r.profiles) && (r.revision === a.expectedRevision || r.revision === a.expectedRevision + 1) && r.profiles.length === a.profiles.length && r.profiles.every((g, i) => g.machineId === a.profiles[i]!.machineId && g.profileId === a.profiles[i]!.profileId && g.revision === a.profiles[i]!.revision),
  },
  import_instructions: { refine: (a) => units(a.requestId, 200) && [a.machineId, a.cwd].every(text => units(text, 200_000)), correlate: (a, r) => r.chatId === a.chatId && r.requestId === a.requestId },
  instruction_status: { refine: always, correlate: (a, r) => validInstructions(r, a.chatId, a.taskId) },
  admit: { refine: (a) => units(a.requestId, 200) && units(a.text, 200_000), correlate: always },
  history: {
    refine: (a) => !(a.before !== undefined && a.after !== undefined) && (a.after === undefined || a.after === "0" || validPiId(a.after)),
    correlate: (a, r) => validHistoryPage(r, a),
  },
  stop: shapeOnly, // Requested only, never drained or idle.
  model_settings: { refine: always, correlate: (a, r, hubId) => hubId !== undefined && validModelSettingsSnapshot(r) && r.hubId === hubId && r.chatId === a.chatId },
  set_model_settings: { refine: always, correlate: (a, r, hubId) => hubId !== undefined && r.hubId === hubId && r.chatId === a.chatId && sameSelection(r.selection, a.selection) },
  subagent_view: { refine: (a) => (a.name === undefined) !== (a.childId === undefined) && (a.childId === undefined || Number(a.childId) > Number(a.chatId)) && validSubagentOptions(a), correlate: validSubagentRead },
  message_content: { refine: always, correlate: (a, r) => validMessageContentPage(r, a) },
};

export function validArgs<K extends HubCommand>(command: K, x: unknown): x is CommandArgs[K] {
  return commands[command].args(x) && semantics[command].refine(x);
}
// A reply result for a parsed request: the table's shape, then the echoes.
export function validResult<K extends HubCommand>(command: K, args: CommandArgs[K], result: unknown, hubId: string | undefined): result is CommandResult[K] {
  return commands[command].result(result) && semantics[command].correlate(args, result, hubId);
}
function refined<K extends HubCommand>(request: HubRequest<K>): boolean {
  return semantics[request.command].refine(request.args);
}
// Who sent a request. A task link names its pinned chat and whether that chat's
// Rex startup was observed; an attachment names its chat; subagent reads come
// from inside an already-authorized subagent_view.
export type Caller = { kind: "hub" } | { kind: "task"; chatId: string; started: boolean } | { kind: "attachment"; chatId: string } | { kind: "subagent" };
// The table's task, attachment, subagent and scope columns are the whole access rule.
export function permitted<K extends HubCommand>(request: HubRequest<K>, caller: Caller): boolean {
  const info = commands[request.command];
  switch (caller.kind) {
    case "hub": return true;
    case "subagent": return info.subagent;
    case "attachment": return info.attachment && info.scope?.(request.args) === caller.chatId;
    case "task": return (info.task === "any" || (info.task === "started" && caller.started)) && info.scope?.(request.args) === caller.chatId;
  }
}
// The one request parse for every TypeScript boundary. It checks and never
// copies, so durable request hashes see the caller's exact fields.
export function parseRequest(x: unknown): HubRequest | undefined {
  return validHubRequest(x) && refined(x) ? x : undefined;
}
