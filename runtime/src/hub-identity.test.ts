import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { PassThrough } from "node:stream";
import test from "node:test";
import { DeckRuntime } from "./deck.js";
import { serveIpc } from "./ipc.js";
import { parseRequest } from "./command-semantics.js";
import { FrameDecoder, encodeFrame } from "./protocol.js";
import { IMPLEMENTATION, model, provider } from "./instructions.test.support.js";

test("expected hub guard rejects reads, admissions and stop before dispatch; legacy envelopes remain accepted", async () => {
  const directory = await mkdtemp(join(tmpdir(), "deck-hub-guard-")); const { models } = provider(); let admissions = 0;
  const runtime = await DeckRuntime.open(join(directory, "pi.sqlite"), { models, model, binding: { machineId: "host", cwd: "/saved" }, implementation: IMPLEMENTATION, environment: () => undefined, admissionGuard: async () => { admissions++; } });
  const input = new PassThrough(); const output = new PassThrough(); const decoder = output.pipe(new FrameDecoder()); const frames = decoder[Symbol.asyncIterator](); const serving = serveIpc(runtime, input, output);
  const request = async (command: string, hubId?: unknown, args = {}) => { input.write(encodeFrame({ version: 1, id: "guard", command, args, ...(hubId === undefined ? {} : { hubId }) })); return (await frames.next()).value as { ok: boolean; result: { hubId: string }; error: { code: string } }; };
  try {
    assert.equal((await request("status")).result.hubId, runtime.hubId);
    const chatId = String(runtime.main.id), binding = { machineId: "host", cwd: "/saved" };
    const valid = { status: { chatId }, history: { chatId }, admit: { chatId, requestId: "guard", text: "DO_NOT_ADMIT", mode: "steer" }, create_task: { requestId: "guard", title: "Guard", ...binding }, import_instructions: { chatId, requestId: "guard", ...binding }, stop: { chatId }, login_start: { requestId: "guard" } };
    for (const [command, args] of Object.entries(valid)) {
      const result = await request(command, "00000000-0000-4000-8000-000000000009", args); assert.equal(result.ok, false); assert.equal(result.error.code, "conflict", command);
    }
    // A malformed expected identity is not an envelope; the private IPC never sees one past parsing.
    for (const value of [0, "", "wrong-hub", "x".repeat(201)]) assert.equal(parseRequest({ version: 1, id: "guard", command: "status", args: {}, hubId: value }), undefined);
    assert.equal((await request("status", runtime.hubId)).ok, true); assert.equal(admissions, 0); assert.equal((await runtime.listChats()).items.length, 1);
  } finally { input.end(); await serving; decoder.destroy(); output.destroy(); await runtime.close(); await rm(directory, { recursive: true, force: true }); }
});

test("native remote registry is pinned before runtime work resumes", async () => {
  const directory = await mkdtemp(join(tmpdir(), "deck-registry-hub-")); const { models } = provider();
  const options = { models, model, binding: { machineId: "host", cwd: "/saved" }, implementation: IMPLEMENTATION, environment: () => undefined };
  const path = join(directory, "pi.sqlite");
  try {
    const first = await DeckRuntime.open(path, options); const hubId = first.hubId, main = first.main.id; await first.close();
    await assert.rejects(DeckRuntime.open(path, { ...options, expectedHubId: "wrong-hub" }), /different hub; work was not resumed/);
    const resumed = await DeckRuntime.open(path, { ...options, expectedHubId: hubId });
    try { assert.equal(resumed.hubId, hubId); assert.equal(resumed.main.id, main); assert.equal((await resumed.listChats()).items.length, 1); }
    finally { await resumed.close(); }
  } finally { await rm(directory, { recursive: true, force: true }); }
});
