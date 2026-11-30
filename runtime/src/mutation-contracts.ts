// Reply checks for the mutation commands, not a command registry or a second
// source of wire shapes.
import { validBrief } from "./task-brief.js";
import { validCreateManagedChildAck, validAdmitAck, validCreateTaskAck, validInstructionImportAck, validStopAck, validRexStartupAck, validTransportId, validPiId, type TaskBrief } from "./generated/contracts.js";
import { validArgs } from "./command-semantics.js";

export type ReplyContext = { command: string; args?: unknown; hubId?: unknown };
// Managed links are navigation metadata, never captured-child ownership.
// Call only after the containing generated shape guard has succeeded.
export function validManagedParent(chatId: string, value: { kind?: string; managedParentChatId?: string; parentChatId?: string; ownerTaskId?: string }): boolean {
  return value.managedParentChatId === undefined || (value.kind === "task" && value.parentChatId === undefined && value.ownerTaskId === undefined && validPiId(chatId) && validPiId(value.managedParentChatId) && Number(value.managedParentChatId) < Number(chatId));
}
// Omitted-title mode is a closed problem-only brief, also checked by the direct
// runtime API before briefFields can discard unknown overrides.
export function validManagedChildProblem(value: unknown): value is { problem: string; description: "" } {
  return validBrief(value) && typeof value.problem === "string" && !!value.problem.trim() && value.description === "";
}
export const hasBrief = (value: TaskBrief) => value.problem !== undefined || value.description !== undefined;
export const briefOf = (value: TaskBrief): TaskBrief => ({ ...(value.problem === undefined ? {} : { problem: value.problem }), ...(value.description === undefined ? {} : { description: value.description }) });
export function validMutationAck(request: ReplyContext, value: unknown): boolean {
  const { command, args } = request;
  switch (command) {
    case "admit": return validArgs(command, args) && validAdmitAck(value) && validPiId(value.submissionId);
    case "create_task": {
      if (!validArgs(command, args) || !validCreateTaskAck(value) || !validPiId(value.chatId)) return false;
      return hasBrief(args) ? validBrief(value.brief) && value.brief.problem === args.problem && value.brief.description === args.description : value.brief === undefined;
    }
    case "create_managed_child": {
      if (!validArgs(command, args) || !validTransportId(request.hubId) || request.hubId.length > 200 || !validCreateManagedChildAck(value) || !validPiId(value.chatId) || !validPiId(value.parentChatId)) return false;
      return Number(value.parentChatId) < Number(value.chatId) && value.parentChatId === args.parentChatId && validBrief(value.brief) && value.brief.problem === args.problem && value.brief.description === args.description;
    }
    case "import_instructions": return validArgs(command, args) && validInstructionImportAck(value) && validPiId(value.chatId) && validPiId(value.taskId) && value.chatId === args.chatId && value.requestId === args.requestId;
    case "stop": return validArgs(command, args) && validStopAck(value); // Requested only, never drained/idle.
    case "rex_startup": return validArgs(command, args) && validTransportId(request.hubId) && request.hubId.length <= 200 && validRexStartupAck(value) && validPiId(value.chatId) && validPiId(value.taskId) && value.chatId === args.chatId && value.allocationId === args.allocationId && value.blockId === args.blockId;
    default: return true;
  }
}
