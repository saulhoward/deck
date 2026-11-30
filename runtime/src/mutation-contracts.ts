import { validBrief } from "./task-brief.js";
import { validPiId, type TaskBrief } from "./generated/contracts.js";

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
