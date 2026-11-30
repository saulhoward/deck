// Argument rules the schema cannot state, one entry per hub command. The
// generated `commands` table owns each shape; these refinements keep the
// legacy UTF-16 caps, cursor and brief rules and are total by construction.
import { commands, validHubRequest, validPiId, type CommandArgs, type HubCommand, type HubRequest, type SubagentViewArgs, type SubagentViewOperation } from "./generated/contracts.js";
import { validBrief, validBriefBinding } from "./task-brief.js";
import { validBootstrapClaim, validResolvedTarget, validTargetOptions } from "./rex-open-contracts.js";
import { briefOf, hasBrief, validManagedChildProblem } from "./mutation-contracts.js";

type Semantics<K extends HubCommand> = { refine(args: CommandArgs[K]): boolean };
const shapeOnly = { refine: () => true };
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
function validSubagentRead(args: SubagentViewArgs): boolean {
  const options = args.options;
  if (options !== undefined && (typeof options !== "object" || options === null || Array.isArray(options) || Object.keys(options).some(key => !subagentOptions[args.operation].includes(key)))) return false;
  return validArgs(args.operation, subagentReadArgs(args, args.childId ?? "1"));
}

export const semantics: { readonly [K in HubCommand]: Semantics<K> } = {
  status: shapeOnly,
  login_start: { refine: (a) => units(a.requestId, 200_000) },
  login_status: shapeOnly,
  login_reply: { refine: (a) => [a.loginId, a.promptId, a.answer].every(text => units(text, 200_000)) },
  login_cancel: { refine: (a) => units(a.loginId, 200_000) },
  rex_open: { refine: (a) => a.target === undefined || validTargetOptions(a.target) },
  rex_adopt: { refine: (a) => validResolvedTarget(a.target) && validBootstrapClaim(a.bootstrap) },
  rex_status: shapeOnly,
  rex_inspect: shapeOnly,
  rex_startup: shapeOnly,
  activity: shapeOnly,
  progress: shapeOnly,
  list_chats: shapeOnly,
  list_hosts: shapeOnly,
  create_task: { refine: (a) => units(a.requestId, 200) && units(a.machineId, 200_000) && (hasBrief(a) ? validBriefBinding(a.title, a.cwd) && validBrief(briefOf(a)) : [a.title, a.cwd].every(text => units(text, 200_000))) },
  create_managed_child: { refine: (a) => units(a.requestId, 200) && (a.title === undefined ? validManagedChildProblem({ problem: a.problem, description: a.description }) : validBriefBinding(a.title, "/")) && validBrief(briefOf(a)) },
  open_managed_child: { refine: (a) => Number(a.childId) > Number(a.chatId) },
  mcp_catalog: shapeOnly,
  tool_profiles: shapeOnly,
  set_tool_profiles: { refine: (a) => new Set(a.profiles.map(g => `${g.machineId}/${g.profileId}`)).size === a.profiles.length },
  import_instructions: { refine: (a) => units(a.requestId, 200) && [a.machineId, a.cwd].every(text => units(text, 200_000)) },
  instruction_status: shapeOnly,
  admit: { refine: (a) => units(a.requestId, 200) && units(a.text, 200_000) },
  history: { refine: (a) => !(a.before !== undefined && a.after !== undefined) && (a.after === undefined || a.after === "0" || validPiId(a.after)) },
  stop: shapeOnly,
  model_settings: shapeOnly,
  set_model_settings: shapeOnly,
  subagent_view: { refine: (a) => (a.name === undefined) !== (a.childId === undefined) && (a.childId === undefined || Number(a.childId) > Number(a.chatId)) && validSubagentRead(a) },
  message_content: shapeOnly,
};

export function validArgs<K extends HubCommand>(command: K, x: unknown): x is CommandArgs[K] {
  return commands[command].args(x) && semantics[command].refine(x);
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
