// Test-only: send an unparsed request the way serveIpc receives one. Use the
// typed dispatch for valid requests; this is for inputs that must be refused.
import { DeckError } from "./deck-error.js";
import { parseRequest, validResult } from "./command-semantics.js";
import { dispatch, type Session } from "./ipc.js";
import type { HubRequest } from "./generated/contracts.js";

export function dispatchRaw(raw: unknown, session: Session): Promise<unknown> {
  const request = parseRequest(raw);
  if (!request) return Promise.reject(new DeckError("invalid", "Invalid arguments or hub identity"));
  return dispatch(request, session);
}
// The request a shared fixture names, parsed as a boundary parses it. By the
// fixtures' convention, omitted or null args mean the empty object.
export type FixtureRequest = { command: string; args?: unknown; hubId?: unknown };
export function fixtureRequest(fixture: FixtureRequest): HubRequest | undefined {
  return parseRequest({ version: 1, id: "test", command: fixture.command, args: fixture.args ?? {}, ...(fixture.hubId === undefined ? {} : { hubId: fixture.hubId }) });
}
// Whether a reply to that request passes the table: a malformed request has no valid reply.
export function validFixtureReply(fixture: FixtureRequest, result: unknown): boolean {
  const request = fixtureRequest(fixture);
  return request !== undefined && validResult(request.command, request.args, result, request.hubId);
}
