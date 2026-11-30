import { encodeFrame, FrameSizeError } from "./protocol.js";
import { commands, validResponseEnvelope, validTransportId, type FailureClass, type FailurePolicy, type HubCommand, type HubRequest, type ResponseEnvelope } from "./generated/contracts.js";
import { failurePolicy } from "./command-policy.js";
import { validResult } from "./command-semantics.js";

export class HubError extends Error {
  readonly policy: FailurePolicy;
  constructor(readonly code: string, message: string, command = "") { super(message); this.policy = failurePolicy(command, code, "remote"); }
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
export function responseResult(value: unknown, expectedId: string, request?: HubRequest): unknown {
  if (!validResponseEnvelope(value) || value.id !== expectedId) throw new Error("Invalid hub response envelope or identity; request not acknowledged");
  if (!value.ok) throw new HubError(value.error.code, value.error.message, request?.command);
  if (request && !correlated(request, value.result)) throw new Error(`Invalid ${request.command} response; ${unconfirmed[commands[request.command].failure]}`);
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
