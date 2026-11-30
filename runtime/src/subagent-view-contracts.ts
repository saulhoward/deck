// Read-only, parent-scoped adapter. Nested reads retain their normal validators;
// the outer selector never becomes general child mutation/navigation authority.
import { validMessageContentPage } from "./message-content-contracts.js";
import * as wire from "./generated/contracts.js";
import { type ReplyContext } from "./mutation-contracts.js";
import { validHistoryPage } from "./history-contracts.js";
import { validViewReply } from "./view-contracts.js";
import { validStatusLoginReply } from "./status-login-contracts.js";
import { validModelSettingsReply } from "./model-settings-contracts.js";
import { subagentReadArgs, validArgs } from "./command-semantics.js";
export function validSubagentViewReply(request: ReplyContext, value: unknown): boolean {
  if (request.command !== "subagent_view") return true;
  const args = request.args;
  if (!validArgs("subagent_view", args) || !wire.validSubagentViewReply(value) || !request.hubId || value.hubId !== request.hubId || value.parentChatId !== args.chatId || value.operation !== args.operation || value.name !== args.name || !wire.validPiId(value.childId) || Number(value.childId) <= Number(args.chatId) || (args.childId !== undefined && value.childId !== args.childId)) return false;
  if (Buffer.byteLength(JSON.stringify(value)) >= 1024 * 1024) return false;
  const nested = { command: args.operation, args: subagentReadArgs(args, value.childId), hubId: value.hubId };
  if (args.operation === "status" && (!wire.validStatusSnapshot(value.result) || value.result.binding?.kind !== "subagent" || value.result.binding.parentChatId !== args.chatId || !wire.validPiId(value.result.binding.ownerTaskId) || value.result.activity !== undefined)) return false;
  return (args.operation !== "message_content" || validMessageContentPage(value.result, nested.args)) && (args.operation !== "history" || validHistoryPage(value.result, nested.args)) && validStatusLoginReply(nested, value.result) && validViewReply(nested.command, value.result, nested.args) && validModelSettingsReply(nested, value.result);
}
