import { encodeFrame, FrameSizeError } from "./protocol.js";
import { commands, validResponseEnvelope, validTransportId, type CommandArgs, type CommandResult, type FailureClass, type FailurePolicy, type HubCommand, type HubRequest, type ResponseEnvelope } from "./generated/contracts.js";
import { failurePolicy } from "./command-policy.js";
import { validResult } from "./command-semantics.js";

// Launcher commands sit outside the hub table, so their errors name no command
// and keep the conservative guidance.
const inspectOutcome: FailurePolicy = { outcome: "unconfirmed", action: "inspect_outcome", preserveDrafts: true, automaticMutationRetry: false };
export class HubError extends Error {
  readonly policy: FailurePolicy;
  constructor(readonly code: string, message: string, command?: HubCommand) { super(message); this.policy = command === undefined ? inspectOutcome : failurePolicy(command, code, "remote"); }
}
// What an invalid result leaves uncertain, by the command's failure class.
const unconfirmed: { readonly [C in FailureClass]: string } = {
  read: "observation unchanged", read_paged: "cursor unchanged", saved: "request outcome unconfirmed", terminal: "outcome unknown, no automatic retry",
  login: "login outcome unconfirmed", login_answer: "login outcome unconfirmed", explicit: "request outcome unconfirmed",
};
function correlated<K extends HubCommand>(request: HubRequest<K>, result: unknown): boolean {
  return validResult(request.command, request.args, result, request.hubId);
}
// Received replies: the envelope, its identity, then the table's result check.
export function responseResult<K extends HubCommand>(value: unknown, expectedId: string, command: K, args: CommandArgs[K], hubId: string | undefined): CommandResult[K] {
  if (!validResponseEnvelope(value) || value.id !== expectedId) throw new Error("Invalid hub response envelope or identity; request not acknowledged");
  if (!value.ok) throw new HubError(value.error.code, value.error.message, command);
  if (!validResult(command, args, value.result, hubId)) throw new Error(`Invalid ${command} response; ${unconfirmed[commands[command].failure]}`);
  return value.result;
}
// Validate the actual serialized egress, not only its pre-serialization type:
// undefined fields/toJSON can otherwise disappear or change required ACK fields.
export function responseFrame(value: ResponseEnvelope, request?: HubRequest): Buffer {
  const id = value.id;
  if (!validTransportId(id)) throw new Error("Invalid response identity");
  let code = "invalid_response", message = "Runtime response invalid; inspect the request outcome before retrying";
  try {
    const frame = encodeFrame(value);
    const encoded: unknown = JSON.parse(frame.subarray(4).toString("utf8"));
    if (validResponseEnvelope(encoded) && encoded.id === id && (!encoded.ok || !request || correlated(request, encoded.result))) return frame;
  } catch (error) {
    if (error instanceof FrameSizeError) { code = "too_large"; message = "Response exceeds IPC limit"; }
  }
  // Dispatch may already have committed. Do not echo invalid/private contents or
  // retry here, and do not tell callers that a mutation was not executed.
  return encodeFrame({ version: 1, id, ok: false, error: { code, message } } satisfies ResponseEnvelope);
}
