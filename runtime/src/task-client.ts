// Client-only transport into the worker's private Unix socket. No store, model
// runtime, credentials or retry loop. Network authority comes from the verified
// worker link; the hub separately checks this exact saved allocation/task.
import { lstat } from "node:fs/promises";
import { dirname, isAbsolute } from "node:path";
import { createConnection } from "node:net";
import { validTaskClientScope, type TaskClientScope, validPiId } from "./generated/contracts.js";
import { parseRequest, permitted } from "./command-semantics.js";
import { NotSent, type Send } from "./hub-client.js";
import { FrameDecoder, encodeFrame } from "./protocol.js";
export function taskScope(hubId: unknown, chatId: unknown, allocationId: unknown, blockId: unknown): TaskClientScope {
  const scope = { hubId, chatId, allocationId, blockId };
  if (!validTaskClientScope(scope) || !validPiId(scope.chatId)) throw new Error("Worker task clients require a pinned hub/task/allocation and full REX_BLOCK");
  return scope;
}
// The hub decides whether this task's Rex startup was observed; locally the
// request must name this task's hub and fall inside its scope.
export function taskSend(path: string, scope: TaskClientScope): Send {
  return async (body, signal) => {
    let frame: Buffer;
    try {
      taskScope(scope.hubId, scope.chatId, scope.allocationId, scope.blockId);
      const request = parseRequest(JSON.parse(body));
      if (!request || request.hubId !== scope.hubId || !permitted(request, { kind: "task", chatId: scope.chatId, started: true }) || !isAbsolute(path) || Buffer.byteLength(path) > 100 || /[\0\r\n]/.test(path)) throw new Error();
      frame = encodeFrame({ scope, body });
      // Reserve the bounded outer link envelope before opening the socket.
      encodeFrame({ connectionId: "a".repeat(64), id: "b".repeat(64), scope, body });
      const [parent, socket] = await Promise.all([lstat(dirname(path)), lstat(path)]);
      if (!parent.isDirectory() || parent.uid !== process.getuid?.() || (parent.mode & 0o077) !== 0 || !socket.isSocket() || socket.uid !== parent.uid) throw new Error();
    } catch { throw new NotSent("Invalid or unavailable worker client socket/scope; this attempt was not sent; earlier attempts may have applied"); }
    const abort = AbortSignal.any([...(signal ? [signal] : []), AbortSignal.timeout(10_000)]);
    const socket = createConnection({ path }); const decoder = new FrameDecoder();
    const cancel = () => socket.destroy(new Error("Client detached"));
    abort.addEventListener("abort", cancel, { once: true });
    socket.on("error", error => decoder.destroy(error)); socket.pipe(decoder);
    try {
      if (abort.aborted) cancel();
      socket.once("connect", () => { if (!abort.aborted) socket.write(frame); });
      let count = 0, value: unknown;
      for await (const reply of decoder) { if (++count !== 1) throw new Error(); value = reply; }
      if (count !== 1) throw new Error();
      return value;
    } catch { throw new Error("Worker link lost or cancelled; request outcome unconfirmed; not replayed"); }
    finally { abort.removeEventListener("abort", cancel); socket.destroy(); decoder.destroy(); }
  };
}
