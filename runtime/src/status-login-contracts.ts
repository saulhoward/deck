import { validInventoryFields } from "./tool-inventory-contracts.js";
import { validBrief } from "./task-brief.js";
import * as wire from "./generated/contracts.js";
import { validArgs } from "./command-semantics.js";
import { validManagedParent, type ReplyContext } from "./mutation-contracts.js";

export function validLoginSnapshot(value: unknown): value is wire.LoginSnapshot {
  if (!wire.validLoginSnapshot(value)) return false;
  if ("id" in value && value.id.length > 200_000) return false;
  if (value.status === "pending" && value.prompt) {
    if (value.prompt.id.length > 200_000) return false;
    if (value.prompt.type === "select" && (new Set(value.prompt.options.map((option) => option.id)).size !== value.prompt.options.length || value.prompt.options.some((option) => option.id.length > 200_000))) return false;
  }
  return true;
}
export function validStatusLoginReply(request: ReplyContext, value: unknown): boolean {
  const { command } = request, args = request.args ?? {};
  switch (command) {
    case "status": {
      if (!validArgs(command, args) || !wire.validStatusSnapshot(value) || !wire.validPiId(value.mainChatId) || !wire.validPiId(value.chatId) || value.hubId.length > 200) return false;
      if (value.chatId !== (args.chatId ?? value.mainChatId) || (request.hubId !== undefined && request.hubId !== value.hubId)) return false;
      if (!["offline", "native-files + bash"].includes(value.tools) || !validInventoryFields(value)) return false;
      if (value.provider !== undefined && value.model?.provider !== undefined && value.provider !== value.model.provider) return false;
      const binding = value.binding;
      return !binding || (validManagedParent(value.chatId, binding) && (binding.brief === undefined || validBrief(binding.brief)) && (binding.parentChatId === undefined) === (binding.ownerTaskId === undefined) && (binding.parentChatId === undefined || (wire.validPiId(binding.parentChatId) && wire.validPiId(binding.ownerTaskId))));
    }
    case "login_start": return validArgs(command, args) && validLoginSnapshot(value) && "id" in value && value.id === args.requestId;
    case "login_status": return validArgs(command, args) && validLoginSnapshot(value);
    case "login_reply": return validArgs(command, args) && wire.validLoginReplyAck(value);
    case "login_cancel": return validArgs(command, args) && wire.validLoginCancelAck(value);
    default: return true;
  }
}
