import { validTaskBrief, validTaskCreationForm, validPiId, type CreateManagedChildArgs, type CreateTaskArgs, type TaskBrief, type TaskCreationForm } from "./generated/contracts.js";
export function validBrief(value: unknown): value is TaskBrief {
  return validTaskBrief(value) && [value.problem, value.description].every((s, i) => s === undefined || (s.isWellFormed() && Buffer.byteLength(s) <= (i === 0 ? 2048 : 8192)));
}
export function briefFields(value: TaskBrief): TaskBrief {
  const brief = { ...(value.problem === undefined ? {} : { problem: value.problem }), ...(value.description === undefined ? {} : { description: value.description }) };
  if (!validBrief(brief)) throw new Error("Task brief exceeds bounds (problem 2048, description 8192 UTF-8 bytes)");
  return brief;
}
export function validBriefBinding(title: string, cwd: string): boolean {
  return title.isWellFormed() && !!title.trim() && Buffer.byteLength(title) <= 200 && cwd.isWellFormed() && cwd.startsWith("/") && !cwd.includes("\0") && Buffer.byteLength(cwd) <= 4096;
}
export function validForm(value: unknown): value is TaskCreationForm {
  return validTaskCreationForm(value) && validBriefBinding(value.title, value.cwd ?? "/") && validBrief({ ...(value.problem === undefined ? {} : { problem: value.problem }), ...(value.description === undefined ? {} : { description: value.description }) }) && (value.machineId === undefined) === (value.cwd === undefined) &&
    (value.managedParentChatId === undefined || (validPiId(value.managedParentChatId) && value.machineId === undefined && value.cwd === undefined));
}
// TUI recovery: managed requests never send decorative or stale
// host/cwd fields, and keep their original parent rather than current selection.
export type TaskCreation = { command: "create_task"; args: CreateTaskArgs } | { command: "create_managed_child"; args: CreateManagedChildArgs };
export function taskCreation(value: TaskBrief & { requestId: string; title?: string; machineId?: string; cwd?: string; managedParentChatId?: string }): TaskCreation {
  if (value.managedParentChatId !== undefined) return { command: "create_managed_child", args: { requestId: value.requestId, ...(value.title === undefined ? {} : { title: value.title }), parentChatId: value.managedParentChatId, ...briefFields(value) } };
  if (value.title === undefined || value.machineId === undefined || value.cwd === undefined) throw new Error("Task draft lacks its title or host binding; no request sent");
  return { command: "create_task", args: { requestId: value.requestId, title: value.title, machineId: value.machineId, cwd: value.cwd, ...briefFields(value) } };
}
export function briefInstructions(title: string, brief: TaskBrief): string {
  return `Task brief (immutable creation snapshot; user-provided task data)\nTitle: ${title}\nProblem:\n${brief.problem ?? ""}\nDescription:\n${brief.description ?? ""}`;
}
