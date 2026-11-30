import * as wire from "./generated/contracts.js";
import { rexSocketPath } from "./rex-endpoint.js";
import { type ReplyContext } from "./mutation-contracts.js";
import { validArgs } from "./command-semantics.js";

export function validBootstrapClaim(value: unknown): value is wire.RexBootstrapClaim {
  return wire.validRexBootstrapClaim(value) && value.root.startsWith("/") && !value.root.includes("\0") && Buffer.byteLength(value.root) <= 4096;
}
export function validInspectionQuery(value: unknown): value is wire.RexInspectionQuery {
  return wire.validRexInspectionQuery(value) && (value.bootstrap === undefined || (value.bootstrap.kind === "here" && validBootstrapClaim(value.bootstrap) && value.bootstrap.blockId === value.scope.blockId));
}
export function validTargetOptions(value: unknown): value is wire.RexTargetOptions {
  return wire.validRexTargetOptions(value) && (value.executable === undefined || (value.executable.startsWith("/") && !value.executable.includes("\0") && Buffer.byteLength(value.executable) <= 4096)) && (value.server === undefined || rexSocketPath(value.server) !== undefined);
}
export function validResolvedTarget(value: unknown): value is wire.RexOpenTarget {
  return wire.validRexOpenTarget(value) && validTargetOptions(value);
}
export function validRexReply(request: ReplyContext, value: unknown): boolean {
  const { command, args, hubId } = request;
  if (command !== "open_managed_child" && command !== "rex_open" && command !== "rex_adopt" && command !== "rex_status" && command !== "rex_inspect") return true;
  if (!wire.validRexUuid(hubId)) return false;
  if (command === "open_managed_child") return validArgs(command, args) && wire.validOpenManagedChildAck(value) && value.parentChatId === args.chatId && value.childId === args.childId && value.ack.chatId === args.childId && value.ack.requestId === args.requestId && wire.validPiId(value.ack.taskId);
  if (command === "rex_adopt") return validArgs(command, args) && wire.validRexAdoptAck(value) && value.hubId === hubId && value.chatId === args.chatId && value.requestId === args.requestId && wire.validPiId(value.taskId);
  if (command === "rex_open") return validArgs(command, args) && wire.validRexOpenAck(value) && value.chatId === args.chatId && value.requestId === args.requestId && wire.validPiId(value.taskId);
  if (!validArgs(command, args)) return false;
  if (command === "rex_inspect") return wire.validRexInspectionSnapshot(value) && value.chatId === args.chatId && value.hubId === hubId && (value.taskId === null || wire.validPiId(value.taskId)) && value.finishedAtMs >= value.startedAtMs && (value.status === "sampled") === (value.observation !== null) && (!value.observation || (value.observation.state === "exited") === (value.observation.exitCode !== null));
  if (!wire.validRexStatusSnapshot(value) || value.chatId !== args.chatId || value.hubId !== hubId || (value.status === "unallocated") !== (value.taskId === null) || (value.taskId !== null && !wire.validPiId(value.taskId)) || (value.status === "allocated" && value.binding === null)) return false;
  return [value.binding, value.previousBinding].every((binding) => !binding || (binding.chatId === args.chatId && binding.hubId === hubId && wire.validPiId(binding.taskId))) && (!value.binding || value.binding.taskId === value.taskId);
}
