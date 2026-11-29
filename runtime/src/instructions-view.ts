// Bounded, text-free public projection. No Pi/worker runtime is loaded by the client.
import { validSafePiId } from "./mutation-contracts.js";
import { validInstructionTaskState, validInstructionOutcome, validInstructionRejection, type InstructionSourceView, type InstructionResultView, type InstructionTaskView, type InstructionSnapshot } from "./generated/contracts.js";
import { validSource, validInstructionTask } from "./view-contracts.js";
import { prefixUnits } from "./view-text.js";
import type { JsonValue } from "@earendil-works/chord";
import type { TaskRecord } from "@earendil-works/pi-durable";
function object(value: unknown): Record<string, unknown> | undefined { return value && typeof value === "object" && !Array.isArray(value) ? value as Record<string, unknown> : undefined; }
const validInstructionId = validSafePiId;
// Domain projection may omit invalid/private stored data; wire ingress below
// never normalizes a malformed sample into a valid one.
function sourceView(value: unknown): InstructionSourceView | undefined {
  const source = object(value);
  if (!source || typeof source.machineId !== "string" || typeof source.cwd !== "string") return;
  const projected = { machineId: prefixUnits(source.machineId, 80), cwd: prefixUnits(source.cwd, 256), path: source.path, sha256: source.sha256, bytes: source.bytes, taskId: source.taskId, ...(source.machineId.length > 80 || source.cwd.length > 256 || source.labelsClipped === true ? { labelsClipped: true } : {}) };
  return validSource(projected) ? projected : undefined;
}
function resultView(value: unknown): InstructionResultView | undefined {
  const result = object(value); if (!result) return;
  if (result.status === "applied") { const source = sourceView(result.source); if (source) return { status: "applied" as const, source }; }
  if (result.status === "aborted") return { status: "aborted" as const };
  if (result.status === "rejected" && validInstructionRejection(result.reason)) return { status: "rejected" as const, reason: result.reason };
}
function importView(value: unknown): InstructionTaskView | undefined {
  const task = object(value);
  if (!task || !validInstructionId(task.taskId) || !validInstructionTaskState(task.state)) return;
  const outcome = task.state === "terminal" && validInstructionOutcome(task.outcome) ? task.outcome : undefined;
  const projected = outcome === "completed" ? resultView(task.result) : undefined;
  const result = projected?.status === "applied" && projected.source.taskId !== task.taskId ? undefined : projected;
  const view = { taskId: task.taskId, state: task.state, ...(task.abortRequested === true ? { abortRequested: true } : {}), ...(outcome ? { outcome } : {}), ...(result ? { result } : {}), ...(outcome === "completed" && !result ? { resultOmitted: true } : {}) };
  return validInstructionTask(view) ? view : undefined;
}
export function projectInstructionTask(task: TaskRecord<JsonValue, JsonValue, JsonValue> | undefined): InstructionTaskView | null {
  if (!task) return null;
  const view = importView({ taskId: String(task.id), state: task.state.status, abortRequested: task.abortRequested, ...(task.state.status === "terminal" ? { outcome: task.state.outcome.status, ...(task.state.outcome.status === "completed" ? { result: task.state.outcome.result } : {}) } : {}) });
  if (!view) throw new Error("Invalid instruction task projection");
  return view;
}
export function instructionSnapshot(chatId: string, source: unknown, task: ReturnType<typeof projectInstructionTask>): InstructionSnapshot {
  const projected = sourceView(source);
  return { version: 1 as const, chatId, source: projected ?? null, import: task, ...(source && !projected ? { sourceOmitted: true } : {}) };
}
