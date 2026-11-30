import assert from "node:assert/strict";
import test from "node:test";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { PassThrough } from "node:stream";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { defineDocFamily } from "@earendil-works/pi-durable";
import { serveIpc } from "./ipc.js";
import { encodeFrame, FrameDecoder } from "./protocol.js";
import { ManagedChildRequest } from "./managed-child.js";
import { setup } from "./managed-child.test.support.js";

// Durable request hashes key every saved creation receipt. These values were
// recorded through the IPC boundary before requests were parsed against the
// command table; a parse that dropped or normalized a field would change them.
const TaskRequest = defineDocFamily<{ hash: string; chatId: number }, string>({ kind: "deck.task-request", version: 1, scope: "session", family: true, initial: (hash) => ({ hash, chatId: 0 }), checkpointWhen: () => true });
const pinned = {
  "task-empty-problem": "57a12769c1c4879b95b4a258b6ba421a2c69ddf00fdefdc43acc5f6a01b080b7",
  "task-no-brief": "35f38aeea4e2817852fc0513500510b2a3b1813215a7763c0c341d624b035d24",
  "child-empty-problem": "7a28abe8d376082a0b398509c6d416b864fe2a27bdfddf9cf04232fe4fe21397",
  "child-problem-only": "2f3209719a21b63f064c15d92a6129370517438887f6f2dc3cd86e36f5c2bee9",
};

test("creation receipts keep their pre-table hashes through the IPC parse, and a present empty brief field stays distinct from an absent one", async () => {
  const root = await mkdtemp(join(tmpdir(), "deck-receipt-hash-")), f = setup();
  const runtime = await f.open(join(root, "pi.sqlite"));
  const input = new PassThrough(), output = new PassThrough(), replies = output.pipe(new FrameDecoder())[Symbol.asyncIterator]();
  const served = serveIpc(runtime, input, output);
  try {
    const parentId = String((await runtime.createTask("Parent", f.options.binding, "parent")).id);
    const send = async (id: string, command: string, args: object) => {
      input.write(encodeFrame({ version: 1, id, hubId: runtime.hubId, command, args }));
      const reply = (await replies.next()).value as { id: string; ok: boolean };
      assert.equal(reply.id, id); assert.equal(reply.ok, true, JSON.stringify(reply));
    };
    const binding = { machineId: f.options.binding.machineId, cwd: f.options.binding.cwd };
    await send("1", "create_task", { requestId: "task-empty-problem", title: "Task", ...binding, problem: "" });
    await send("2", "create_task", { requestId: "task-no-brief", title: "Task", ...binding });
    await send("3", "create_managed_child", { requestId: "child-empty-problem", parentChatId: parentId, title: "Child", problem: "" });
    await send("4", "create_managed_child", { requestId: "child-problem-only", parentChatId: parentId, problem: "Fix the thing", description: "" });
    const hashes = {
      "task-empty-problem": (await runtime.testHarness.snapshot(TaskRequest, "task-empty-problem", context))?.hash,
      "task-no-brief": (await runtime.testHarness.snapshot(TaskRequest, "task-no-brief", context))?.hash,
      "child-empty-problem": (await runtime.testHarness.snapshot(ManagedChildRequest, "child-empty-problem", context))?.hash,
      "child-problem-only": (await runtime.testHarness.snapshot(ManagedChildRequest, "child-problem-only", context))?.hash,
    };
    assert.deepEqual(hashes, pinned);
    assert.notEqual(hashes["task-empty-problem"], hashes["task-no-brief"]);
  } finally {
    input.end(); await served; await runtime.close(); await rm(root, { recursive: true, force: true });
  }
});
