import assert from "node:assert/strict";
import { PassThrough } from "node:stream";
import test from "node:test";
import type { DeckRuntime } from "./deck.js";
import { validRexStartupAck } from "./generated/contracts.js";
import { serveIpc } from "./ipc.js";
import { within } from "./instructions.test.support.js";
import { validArgs, validResult } from "./command-semantics.js";
import { validFixtureReply } from "./hub-request.test.support.js";
import { encodeFrame, FrameDecoder } from "./protocol.js";
import { responseFrame, responseResult } from "./responses.js";

const hubId = "00000000-0000-4000-8000-000000000001", otherHub = "00000000-0000-4000-8000-000000000002";
const allocation = "11111111-1111-4111-8111-111111111111", other = "22222222-2222-4222-8222-222222222222";
const startup = { chatId: "2", allocationId: allocation, blockId: `block:${allocation}` };
const ack = { version: 1, ...startup, taskId: "9", registered: true, observation: "unbound", historical: true, live: "not_checked" };

test("generated administrative ACKs preserve requested-vs-drained and historical-vs-live distinctions", () => {
  const stop = { version: 1, id: "stop", command: "stop", args: { chatId: "2" } } as const;
  assert.equal(validArgs("stop", stop.args), true); assert.equal(validArgs("stop", { ...stop.args, extension: true }), false); assert.equal(validResult("stop", stop.args, { requested: true }, undefined), true);
  for (const value of [{}, { requested: false }, { requested: 1 }, { requested: true, drained: true }]) {
    assert.equal(validResult("stop", stop.args, value, undefined), false);
    assert.throws(() => responseResult({ version: 1, id: "stop", ok: true, result: value }, "stop", stop.command, stop.args, undefined), /^Error: Invalid stop response; request outcome unconfirmed$/);
  }
  const request = { version: 1, id: "startup", command: "rex_startup", hubId, args: startup } as const;
  assert.equal(validArgs("rex_startup", startup), true); assert.equal(validResult("rex_startup", startup, ack, hubId), true);
  for (const args of [{ ...startup, label: "not-provenance" }, { ...startup, chatId: "9007199254740992" }, { ...startup, allocationId: `${allocation}\n` }, { ...startup, blockId: "block:short" }]) assert.equal(validArgs("rex_startup", args), false);
  for (const hubId of [undefined, "", 7, "x".repeat(201), "🤖".repeat(101), "\ud800"]) assert.equal(validFixtureReply({ ...request, hubId }, ack), false);
  for (const change of [{ chatId: "3" }, { allocationId: other }, { blockId: `block:${other}` }]) {
    const value = { ...ack, ...change }; assert.equal(validRexStartupAck(value), true); assert.equal(validResult("rex_startup", startup, value, hubId), false);
  }
  for (const change of [{ taskId: "9007199254740992" }, { taskId: 9 }, { historical: false }, { live: "running" }, { observation: "conflict" }, { private: "PRIVATE" }]) {
    const value = { ...ack, ...change }; assert.equal(validResult("rex_startup", startup, value, hubId), false);
    assert.throws(() => responseResult({ version: 1, id: "startup", ok: true, result: value }, "startup", request.command, request.args, request.hubId), /^Error: Invalid rex_startup response; request outcome unconfirmed$/);
    const frame = responseFrame({ version: 1, id: "startup", ok: true, result: value }, request);
    assert.equal(JSON.parse(frame.subarray(4).toString()).error.code, "invalid_response"); assert.doesNotMatch(frame.toString(), /PRIVATE/);
  }
});

test("IPC validates admin args before mutation, stop ACK does not wait for drain, and startup post-commit failure never retries", async () => {
  const lookups: string[] = []; let stops = 0, registrations = 0, recorded: unknown;
  let release!: () => void; const draining = new Promise<void>((resolve) => { release = resolve; }); let drained = false;
  let invalidAck = false;
  const runtime = {
    hubId,
    chat: async (id: string) => { lookups.push(id); return { abort: async () => { stops++; await draining; drained = true; } }; },
    registerTerminalStartup: async (...args: unknown[]) => { registrations++; recorded = args; return invalidAck ? { ...ack, private: "PRIVATE" } : ack; },
  } as unknown as DeckRuntime;
  const input = new PassThrough(), output = new PassThrough(), decoder = output.pipe(new FrameDecoder()); const frames = decoder[Symbol.asyncIterator](); const serving = serveIpc(runtime, input, output); let count = 0;
  const command = async (command: string, args: unknown, hubId?: string) => {
    const id = String(++count); input.write(encodeFrame({ version: 1, id, command, args, ...(hubId === undefined ? {} : { hubId }) }));
    const response = (await within(frames.next())).value as { id: string; ok: boolean; result: unknown; error: { code: string } }; assert.equal(response.id, id); return response;
  };
  try {
    for (const args of [{}, { chatId: 2 }, { chatId: "2\n" }, { chatId: "9007199254740992" }]) assert.equal((await command("stop", args)).error.code, "invalid");
    assert.equal(stops, 0); assert.deepEqual(lookups, []);
    assert.equal((await command("stop", { chatId: "2", ignored: "PRIVATE" })).error.code, "invalid");
    assert.deepEqual((await command("stop", { chatId: "2" })).result, { requested: true });
    assert.equal(stops, 1); assert.equal(drained, false); assert.deepEqual(lookups, ["2"]);
    for (const args of [{}, { ...startup, label: "not-provenance" }, { ...startup, blockId: "block:short" }]) assert.equal((await command("rex_startup", args, hubId)).error.code, "invalid");
    assert.equal((await command("rex_startup", startup)).error.code, "invalid");
    assert.equal((await command("rex_startup", startup, otherHub)).error.code, "conflict"); assert.equal(registrations, 0);
    assert.deepEqual((await command("rex_startup", startup, hubId)).result, ack); assert.deepEqual(recorded, ["2", allocation, startup.blockId]);
    invalidAck = true;
    const response = await command("rex_startup", startup, hubId);
    assert.equal(response.error.code, "invalid_response"); assert.equal(registrations, 2); assert.deepEqual(recorded, ["2", allocation, startup.blockId]); assert.doesNotMatch(JSON.stringify(response), /PRIVATE/);
    assert.equal(stops, 1); assert.equal(drained, false);
  } finally { release(); input.end(); await serving; decoder.destroy(); output.destroy(); }
  assert.equal(drained, true); assert.equal(stops, 1); // EOF did not request another stop.
});
