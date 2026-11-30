// Test-only: send an unparsed request the way serveIpc receives one. Use the
// typed dispatch for valid requests; this is for inputs that must be refused.
import assert from "node:assert/strict";
import { DeckError } from "./deck-error.js";
import { parseRequest, validResult } from "./command-semantics.js";
import { dispatch, type Session } from "./ipc.js";
import { call, httpSend, HubCallError, NotSent, type Call, type Send } from "./hub-client.js";
import { HubError } from "./responses.js";
import type { HistoryEntry, HubCommand, HubRequest } from "./generated/contracts.js";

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
// The one untyped path into `call`, for requests that are wrong on purpose.
const untypedCall = call as (send: Send, command: string, args: unknown, hubId?: string, signal?: AbortSignal) => Promise<unknown>;
export function rawCall(send: Send, command: string, args: unknown, hubId?: string, signal?: AbortSignal): Promise<unknown> {
  return untypedCall(send, command, args, hubId, signal);
}
// The real hub relays a well-formed reply untouched, so a reply that does not
// answer its request must be refused here, on receipt, as the CLI and TUI see it.
export async function assertRefusedOnReceipt(port: number, request: FixtureRequest): Promise<void> {
  await assert.rejects(rawCall(httpSend(port), request.command, request.args ?? {}, request.hubId as string | undefined),
    (error: unknown) => error instanceof HubCallError && error.message.startsWith(`Invalid ${request.command} response; `));
}
// Frame a handler's outcome as a hub reply: a result, or a coded error.
// Any other throw is a lost exchange.
async function reply(body: string, run: (request: HubRequest) => unknown): Promise<unknown> {
  const request = parseRequest(JSON.parse(body));
  if (!request) throw new NotSent("Invalid test request; no request sent");
  try { return { version: 1, id: request.id, ok: true, result: await run(request) }; }
  catch (error) {
    if (error instanceof DeckError || error instanceof HubError) return { version: 1, id: request.id, ok: false, error: { code: error.code, message: error.message } };
    throw error;
  }
}
// The hub in process: each request dispatched as serveIpc dispatches it.
export function dispatchSend(session: Session): Send {
  return body => reply(body, request => dispatch(request, session));
}
export function dispatchCall(session: Session): Call {
  return (command, args, hubId) => call(dispatchSend(session), command, args, hubId);
}
// A scripted hub. Its replies still pass the table on receipt, as real ones do.
export type FakeHub = (command: HubCommand, args: Record<string, unknown>, hubId?: string) => unknown;
export function fakeCall(handler: FakeHub): Call {
  return (command, args, hubId) => call(body => reply(body, () => handler(command, args, hubId)), command, args, hubId);
}
// A scripted hub's reply to `history {after}` built from the latest page it
// scripts: that page's entries newer than the cursor, oldest first. Pi history
// is append-only, so these are all of them, unless the cursor is older than the
// page reaches. Then `next` marks the gap and the reader rereads the latest page.
export function afterPage<P extends { items: HistoryEntry[]; next?: string }>(latest: P, after: unknown): P {
  if (after === undefined) return latest;
  const { next, ...rest } = latest;
  const items = latest.items.filter(entry => entry.id > Number(after)).toReversed();
  const gap = next !== undefined && items.length === latest.items.length && items.length > 0;
  return { ...rest, items, ...(gap ? { next: String(items.at(-1)!.id) } : {}) } as P;
}
