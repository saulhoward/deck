import { randomUUID } from "node:crypto";
import type { CommandArgs, CommandResult, FailurePolicy, HubCommand } from "./generated/contracts.js";
import { parseRequest } from "./command-semantics.js";
import { encodeFrame, MAX_FRAME_BYTES } from "./protocol.js";
import { HubError, responseResult } from "./responses.js";
import { failurePolicy } from "./command-policy.js";

export class HubCallError extends Error {
  constructor(message: string, readonly policy: FailurePolicy) { super(message); }
}
async function boundedJson(response: Response): Promise<unknown> {
  const length = response.headers.get("content-length");
  if (length !== null && (!/^\d+$/.test(length) || Number(length) > MAX_FRAME_BYTES)) {
    void response.body?.cancel().catch(() => {}); throw new Error("Invalid hub response size");
  }
  if (!response.body) throw new Error("Missing hub response");
  const reader = response.body.getReader(); const chunks: Uint8Array[] = []; let size = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read(); if (done) break;
      size += value.byteLength;
      if (size > MAX_FRAME_BYTES) throw new Error("Invalid hub response size");
      chunks.push(value);
    }
    if (!size) throw new Error("Missing hub response");
    return JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(Buffer.concat(chunks, size)));
  } finally { void reader.cancel().catch(() => {}); reader.releaseLock(); }
}
// A transport sends one encoded request and returns the decoded reply. It
// throws NotSent when nothing left this process; any other throw means the
// exchange was lost after sending.
export type Send = (body: string, signal?: AbortSignal) => Promise<unknown>;
export class NotSent extends Error {}
// A transport bound to `call`: what sessions and helpers take as their hub.
export type Call = <K extends HubCommand>(command: K, args: CommandArgs[K], hubId?: string) => Promise<CommandResult[K]>;
// The one client path: parse locally, send once, accept only a correlated reply.
// No retries, redirects, identity changes, draft mutations, execution or storage.
export async function call<K extends HubCommand>(send: Send, command: K, args: CommandArgs[K], hubId?: string, signal?: AbortSignal): Promise<CommandResult[K]> {
  const id = randomUUID(); let body: string;
  try {
    signal?.throwIfAborted();
    body = encodeFrame({ version: 1, id, command, args, ...(hubId === undefined ? {} : { hubId }) }).subarray(4).toString("utf8");
    if (!parseRequest(JSON.parse(body))) throw new Error();
  } catch { throw new HubCallError(`Invalid ${command} arguments; no request sent`, failurePolicy(command, "", "local")); }
  let value: unknown;
  try { value = await send(body, signal); }
  catch (error) { throw new HubCallError(error instanceof Error && error.message ? error.message : "Hub exchange lost; request outcome unconfirmed", failurePolicy(command, "", error instanceof NotSent ? "local" : "transport")); }
  try { return responseResult(value, id, command, args, hubId); }
  catch (error) {
    if (error instanceof HubError) throw error;
    throw new HubCallError(error instanceof Error ? error.message : "Invalid hub response; request outcome unconfirmed", failurePolicy(command));
  }
}
// The hub's loopback HTTP endpoint: one bounded POST, no redirects or credentials.
export function httpSend(port: number): Send {
  return async (body, signal) => {
    if (!Number.isInteger(port) || port < 1 || port > 65535) throw new NotSent("Invalid hub port; no request sent");
    let response: Response;
    try {
      response = await fetch(`http://127.0.0.1:${port}/v1/command`, {
        method: "POST", headers: { "content-type": "application/json" }, body,
        redirect: "error", credentials: "omit",
        signal: AbortSignal.any([...(signal ? [signal] : []), AbortSignal.timeout(10_000)]),
      });
    } catch { throw new Error("Hub connection lost or cancelled; request outcome unconfirmed"); }
    if (!response.ok) {
      void response.body?.cancel().catch(() => {});
      throw new Error(`Hub HTTP ${response.status}; request outcome unconfirmed`);
    }
    try { return await boundedJson(response); }
    catch { throw new Error("Invalid or incomplete hub response; request outcome unconfirmed"); }
  };
}
export function hubCommand<K extends HubCommand>(port: number, command: K, args: CommandArgs[K], hubId?: string, signal?: AbortSignal): Promise<CommandResult[K]> {
  return call(httpSend(port), command, args, hubId, signal);
}
