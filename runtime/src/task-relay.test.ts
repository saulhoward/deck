import assert from "node:assert/strict";
import test from "node:test";
import { randomUUID } from "node:crypto";
import { createServer, type Socket } from "node:net";
import { chmod, mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { fauxAssistantMessage } from "@earendil-works/pi-ai/providers/faux";
import type { TaskId } from "@earendil-works/pi-durable";
import { ChatDoc, DeckRuntime } from "./deck.js";
import { setup } from "./managed-child.test.support.js";
import { RexDoc, type RexPlan } from "./rex-allocation.js";
import { taskClientResponse } from "./remote-clients.js";
import { taskSend, taskScope } from "./task-client.js";
import { call } from "./hub-client.js";
import { TuiSession, validRequest } from "./tui-session.js";
import { dispatch } from "./ipc.js";
import { dispatchRaw, fakeCall } from "./hub-request.test.support.js";
import { validTaskTarget } from "./task-target.js";
import { FrameDecoder, encodeFrame } from "./protocol.js";
import { IMPLEMENTATION, model, provider, gate, within } from "./instructions.test.support.js";
import type { CommandArgs, HubCommand, TaskClientScope } from "./generated/contracts.js";
const machine = "b".repeat(32), uuid = "12345678-1234-1234-1234-123456789abc";
const target = { executable: "/tools/rex", server: "unix:///tmp/private-rex.sock", hostId: uuid, instanceId: uuid };
async function fixture(managed = false) {
  const root = await mkdtemp(join(tmpdir(), "dcr-")); const client = { executable: "/tools/deck", socket: join(root, "client.sock") };
  const managedSetup = managed ? setup() : undefined;
  const { models, faux } = managedSetup ? { models: managedSetup.options.models, faux: managedSetup.faux } : provider(); faux.setResponses(Array.from({ length: 8 }, () => fauxAssistantMessage("task reply")));
  const binding = { machineId: machine, cwd: "/remote workspace" }; let admission: Promise<void> | undefined;
  const plans: RexPlan[] = []; let discoveries = 0;
  const runtime = await DeckRuntime.open(join(root, "pi.sqlite"), { models, model, implementation: IMPLEMENTATION, rexClient: "/hub/deck", binding: { machineId: "a".repeat(32), cwd: root }, environment: () => undefined, admissionGuard: async () => { await admission; }, hostFiles: {
    rexClientFor: m => m === machine ? client : undefined,
    call: async (saved, _id, op, args) => {
      assert.deepEqual(saved, binding);
      if (op === "rex_resolve") { discoveries++; return { ok: true, code: "rex_resolved", output: JSON.stringify(target) }; }
      if (op === "rex_inspect") return { ok: true, code: "rex_inspected", output: JSON.stringify({ version: 1, scope: JSON.parse(args.plan!).scope, state: "exited", exitCode: 0, revision: 1 }) };
      assert.equal(op, "rex_allocate"); const plan = JSON.parse(args.plan!) as RexPlan; plans.push(plan);
      return { ok: true, code: "allocated", output: JSON.stringify({ version: 1, ...plan, sessionId: plan.sessionId ?? `session:${randomUUID()}`, windowId: `window:${randomUUID()}`, blockId: `block:${randomUUID()}`, readiness: "not_checked" }) };
    },
  } });
  const parent = await runtime.createTask("remote", binding);
  const chat = managed ? await runtime.createManagedChild(String(parent.id), "Managed remote child", randomUUID()) : parent, chatId = String(chat.id);
  const open = async (id = chatId) => {
    const selected = await runtime.chat(id);
    const ack = await runtime.openTerminal({ chatId: id, requestId: randomUUID(), port: 52800 });
    await runtime.testHarness.waitForTask(Number(ack.taskId) as TaskId, context);
    const doc = (await runtime.testHarness.snapshot(RexDoc, selected.id, context))!;
    return taskScope(runtime.hubId, id, doc.allocationId, doc.binding!.blockId);
  };
  const scope = await open();
  const direct = async (name: string, args: object, s: TaskClientScope = scope, assigned = machine, hubId = runtime.hubId) => JSON.parse(await taskClientResponse(runtime, assigned, client, { connectionId: "a".repeat(64), id: "b".repeat(64), scope: s, body: JSON.stringify({ version: 1, id: randomUUID(), command: name, args, hubId }) }));
  return { root, client, runtime, parent, chat, chatId, scope, plans, open, direct, discoveries: () => discoveries, blockAdmission: (p?: Promise<void>) => { admission = p; }, close: async () => { await runtime.close(); await rm(root, { recursive: true, force: true }); } };
}
test("assigned-host Rex launch pins its approved client/socket; remote commands are allocation/task scoped", async () => {
  const f = await fixture();
  try {
    assert.equal(f.discoveries(), 1); assert.equal(f.plans[0]!.client, f.client.executable); assert.equal(f.plans[0]!.workerSocket, f.client.socket);
    const status = await f.direct("status", { chatId: f.chatId }); assert.ok(status.ok); assert.equal(status.result.activity, undefined); assert.equal(status.result.binding.machineId, machine);
    assert.equal((await f.direct("admit", { chatId: f.chatId, requestId: randomUUID(), text: "before startup", mode: "steer" })).ok, false);
    assert.ok((await f.direct("rex_startup", { chatId: f.chatId, allocationId: f.scope.allocationId, blockId: f.scope.blockId })).ok);
    for (const [command, args] of [
      ["list_chats", {}], ["list_hosts", {}], ["create_task", { title: "forbidden", machineId: machine, cwd: "/", requestId: randomUUID(), problem: "brief" }], ["create_task", { title: "forbidden", machineId: machine, cwd: "/", requestId: randomUUID() }],
      ["login_start", { requestId: randomUUID() }], ["rex_open", { chatId: f.chatId, port: 52800, requestId: randomUUID() }],
      ["status", {}], ["history", { chatId: String(f.runtime.main.id) }],
      ["rex_startup", { chatId: f.chatId, allocationId: randomUUID(), blockId: f.scope.blockId }],
    ] as const) assert.equal((await f.direct(command, args)).ok, false, command);
    for (const scope of [{ ...f.scope, allocationId: randomUUID() }, { ...f.scope, blockId: `block:${randomUUID()}` }, { ...f.scope, chatId: String(f.runtime.main.id) }, { ...f.scope, hubId: randomUUID() }]) assert.equal((await f.direct("status", { chatId: scope.chatId }, scope)).ok, false);
    assert.equal((await f.direct("status", { chatId: f.chatId }, f.scope, "c".repeat(32))).ok, false);
    assert.equal((await f.direct("status", { chatId: f.chatId }, f.scope, machine, randomUUID())).ok, false);
    assert.ok((await f.direct("model_settings", { chatId: f.chatId })).ok);
    const lookup = f.runtime.chat.bind(f.runtime), draining = gate(); let drained = false, stops = 0;
    f.runtime.chat = async id => new Proxy(await lookup(id), { get(target, property) {
      if (property === "abort") return async () => { stops++; await draining.promise; drained = true; };
      return Reflect.get(target, property, target);
    } });
    try { assert.deepEqual((await within(f.direct("stop", { chatId: f.chatId }))).result, { requested: true }); assert.equal(stops, 1); assert.equal(drained, false); }
    finally { f.runtime.chat = lookup; draining.release(); }
    const replacement = await f.open(); assert.notEqual(replacement.allocationId, f.scope.allocationId); assert.equal(f.discoveries(), 1);
    assert.equal((await f.direct("status", { chatId: f.chatId })).ok, false, "replacement revokes old terminal scope");
    assert.ok((await f.direct("status", { chatId: f.chatId }, replacement)).ok);
  } finally { await f.close(); }
});
test("offline-approved predecessor clients retain only their original allocation authority after a worker upgrade", async () => {
  const f = await fixture();
  try {
    const current = { ...f.client, executable: "/tools/new-deck" };
    const frame = { connectionId: "a".repeat(64), id: "b".repeat(64), scope: f.scope, body: JSON.stringify({ version: 1, id: randomUUID(), command: "status", args: { chatId: f.chatId }, hubId: f.runtime.hubId }) };
    const call = async (previous = [f.client], scope = f.scope, assigned = machine) => JSON.parse(await taskClientResponse(f.runtime, assigned, current, { ...frame, scope }, previous));
    assert.equal((await call([])).ok, false, "new client path alone cannot claim an old allocation");
    assert.equal((await call()).ok, true);
    assert.equal((await call([{ ...f.client, socket: "/wrong.sock" }])).ok, false);
    assert.equal((await call([f.client], { ...f.scope, allocationId: randomUUID() })).ok, false);
    assert.equal((await call([f.client], f.scope, "c".repeat(32))).ok, false);
    const count = f.plans.length;
    await f.open();
    assert.equal((await call()).ok, false, "explicit reallocation still revokes predecessor scope");
    assert.equal(f.plans.length, count + 1, "upgrade authority checks themselves never allocate");
  } finally { await f.close(); }
});
test("explicit task targets keep exact host/cwd/title and create once before separate Rex opening", async () => {
  const f = await fixture();
  try {
    const target = { machineId: machine, cwd: "/remote workspace", title: " exact 🧪 title " };
    assert.equal(validTaskTarget(target), true);
    for (const invalid of [{ ...target, cwd: "relative" }, { ...target, cwd: "/bad\0path" }, { ...target, machineId: "label" }, { ...target, title: "🧪".repeat(51) }, { ...target, title: " " }, { ...target, extra: true }]) assert.equal(validTaskTarget(invalid), false);
    assert.ok(validRequest({ version: 1, id: "1", action: "create", taskTarget: target }));
    for (const action of ["poll", "send", "configure", "select"]) assert.equal(validRequest({ version: 1, id: "1", action, taskTarget: target }), false);
    assert.equal(validRequest({ version: 1, id: "1", action: "create", text: "other title", taskTarget: target }), false);
    const calls: string[] = [];
    const session = new TuiSession(fakeCall(async (command, args, hubId) => { calls.push(command); return dispatchRaw({ version: 1, id: randomUUID(), command, args, hubId }, { runtime: f.runtime, caller: { kind: "hub" } }); }), undefined, f.runtime.hubId, join(f.root, "drafts"));
    await session.handle({ version: 1, id: "1", action: "poll" });
    const state = await session.handle({ version: 1, id: "2", action: "create", taskTarget: target });
    assert.equal(state.chatId, String(f.runtime.main.id)); assert.equal(state.draft, null);
    assert.ok(calls.indexOf("create_task") < calls.indexOf("rex_open"));
    const row = (await f.runtime.listChats()).items.find(c => c.title === target.title)!;
    assert.equal(row.machineId, target.machineId); assert.equal(row.cwd, target.cwd);
    const readonly = await session.handle({ version: 1, id: "3", action: "select", chatId: row.chatId }); assert.equal(readonly.clientMode, "hub");
    await assert.rejects(session.handle({ version: 1, id: "4", action: "send", text: "no local fallback" }), /Read-only/);
  } finally { await f.close(); }
});
test("remote mutation scope is rechecked at serialized admission, not only at socket ingress", async () => {
  const f = await fixture(); const blocked = gate();
  try {
    await f.direct("rex_startup", { chatId: f.chatId, allocationId: f.scope.allocationId, blockId: f.scope.blockId });
    f.blockAdmission(blocked.promise);
    const occupying = f.runtime.admit(String(f.runtime.main.id), { requestId: randomUUID(), text: "hub", mode: "steer" });
    const checked = gate(); const original = f.runtime.guardedCommand.bind(f.runtime);
    f.runtime.guardedCommand = (guard, fn) => original(async () => { await guard(); checked.release(); }, fn);
    const selection = (await f.runtime.modelSettings(f.chatId)).selection;
    const mutation = f.direct("set_model_settings", { chatId: f.chatId, expected: selection, selection: { ...selection, thinkingLevel: "off" } });
    await within(checked.promise);
    await f.chat.commit(async tx => { (await tx.doc(RexDoc, f.chat.id)).allocationId = randomUUID(); }, context);
    blocked.release(); await occupying;
    assert.equal((await mutation).ok, false);
    assert.deepEqual((await f.runtime.modelSettings(f.chatId)).selection, selection);
  } finally { blocked.release(); await f.close(); }
});
for (const managed of [false, true]) test(`${managed ? "managed child" : "ordinary task"} private socket TUI keeps exact draft on lost admission ACK; reconnect is read-only, explicit retry deduplicates`, async () => {
  const f = await fixture(managed); const peers = new Set<Socket>(); const requests: any[] = [], admissions: any[] = []; let drop = true;
  const server = createServer(socket => {
    peers.add(socket); socket.on("close", () => peers.delete(socket)); socket.on("error", () => {});
    socket.pipe(new FrameDecoder()).on("data", (message: any) => {
      const request = JSON.parse(message.body); requests.push(request);
      void taskClientResponse(f.runtime, machine, f.client, { ...message, connectionId: "a".repeat(64), id: "b".repeat(64) }).then(body => {
        const reply = JSON.parse(body);
        if (request.command === "admit") { admissions.push(reply); if (drop) { drop = false; socket.destroy(); return; } }
        socket.end(encodeFrame(reply));
      }).catch(() => socket.destroy());
    }).on("error", () => socket.destroy());
  });
  await new Promise<void>(r => server.listen(f.client.socket, r)); await chmod(f.client.socket, 0o600);
  const session = new TuiSession((name, args, hub) => call(taskSend(f.client.socket, f.scope), name, args, hub), f.chatId, f.runtime.hubId, join(f.root, "drafts"));
  let id = 0; const act = (action: "poll" | "send" | "retry", text?: string) => session.handle({ version: 1, id: String(++id), action, ...(text === undefined ? {} : { text }) });
  try {
    await session.registerStartup(f.scope.allocationId, f.scope.blockId);
    assert.deepEqual(requests.slice(0, 3).map(r => r.command), ["status", "history", "rex_startup"]);
    assert.equal((await act("poll")).clientMode, "task");
    const text = "  exact remote bytes 🧪\nsecond line  ";
    await assert.rejects(act("send", text), /outcome unconfirmed/);
    const saved = (await act("poll")).draft; assert.ok(saved?.saved); assert.equal(saved.text, text);
    assert.equal(requests.filter(r => r.command === "admit").length, 1);
    const recovered = await act("retry"); assert.equal(recovered.draft, null);
    assert.deepEqual(admissions[0], { ...admissions[1], id: admissions[0].id });
    const sends = requests.filter(r => r.command === "admit"); assert.deepEqual(sends[0].args, sends[1].args);
    assert.equal(sends[0].args.text, text); assert.equal(requests.filter(r => r.command === "rex_startup").length, 1);
    assert.equal((await f.runtime.history(f.chatId)).items.filter(e => e.kind === "deck.input").length, 1);
    if (managed) assert.deepEqual((await f.runtime.history(String(f.parent.id))).items, [], "human input is not forwarded to the managed parent");
    assert.equal(f.plans.length, 1, "participation never allocates another terminal");
    await assert.rejects(session.handle({ version: 1, id: "nav", action: "tasks" }), /locked/);
    await assert.rejects(call(taskSend(f.client.socket, f.scope), "status", { chatId: String(f.runtime.main.id) }, f.runtime.hubId), /not sent/);
  } finally { for (const peer of peers) peer.destroy(); await new Promise<void>(r => server.close(() => r())); await f.close(); }
});

for (const managed of [false, true]) test(`${managed ? "managed child" : "ordinary task"} worker TUI inspects named children through parent-pinned relay, never broadens ordinary chat scope`, async () => {
  const f = await fixture(managed), peers = new Set<Socket>(), requests: any[] = [];
  const { namedChildren } = await import("./subagent-view.test.support.js");
  const children = await namedChildren(f.runtime, f.chatId, 18), child = children[0]!;
  const other = await f.runtime.createTask("Other parent", { machineId: machine, cwd: "/remote workspace" });
  const outsider = (await namedChildren(f.runtime, String(other.id)))[0]!;
  const server = createServer(socket => {
    peers.add(socket); socket.on("close", () => peers.delete(socket)); socket.on("error", () => {});
    socket.pipe(new FrameDecoder()).on("data", (frame: any) => {
      requests.push(JSON.parse(frame.body));
      void taskClientResponse(f.runtime, machine, f.client, { ...frame, connectionId: "a".repeat(64), id: "b".repeat(64) })
        .then(body => socket.end(encodeFrame(JSON.parse(body)))).catch(() => socket.destroy());
    }).on("error", () => socket.destroy());
  });
  await new Promise<void>(resolve => server.listen(f.client.socket, resolve)); await chmod(f.client.socket, 0o600);
  const session = new TuiSession((name, args, hub) => call(taskSend(f.client.socket, f.scope), name, args, hub), f.chatId, f.runtime.hubId, join(f.root, "drafts"));
  const act = (action: import("./generated/contracts.js").TuiRequest["action"], fields = {}) => session.handle({ version: 1, id: randomUUID(), action, ...fields });
  try {
    await session.registerStartup(f.scope.allocationId, f.scope.blockId); await act("poll");
    const view = await act("subagent", { text: child.name.toLowerCase() });
    assert.equal(view.chatId, child.chatId); assert.equal(view.inspectParentChatId, f.chatId); assert.equal(view.clientMode, "task");
    await act("poll"); await act("poll", { hold: true }); await act("models");
    for (const action of ["send", "stop", "rexOpen", "discard", "retry", "agentsmd"] as const) await assert.rejects(act(action, action === "send" ? { text: "forbidden" } : {}), /Read-only/);
    assert.ok(requests.every(r => r.args.chatId === f.chatId));
    for (const command of ["status", "history", "activity", "progress", "model_settings", "stop"]) assert.equal((await f.direct(command, { chatId: child.chatId })).ok, false, command);
    for (const selector of [{ name: outsider.name }, { childId: outsider.chatId }, { childId: String(other.id) }]) assert.equal((await f.direct("subagent_view", { chatId: f.chatId, ...selector, operation: "status" })).ok, false);
    await assert.rejects(act("subagent", { text: outsider.name }));
    assert.equal((await act("poll")).chatId, child.chatId);
    assert.equal((await act("subagent", { text: children[1]!.name })).inspectParentChatId, f.chatId);
    assert.equal((await act("parent")).chatId, f.chatId);
    await act("poll");
    await act("subagent", { text: child.name });
    await f.open(); // Replacement revokes the parent allocation, including derived reads.
    await assert.rejects(act("poll")); await assert.rejects(act("parent"));
    assert.equal(requests.some(r => ["admit", "stop", "set_model_settings", "create_task", "rex_open"].includes(r.command)), false);
  } finally { for (const peer of peers) peer.destroy(); await new Promise<void>(resolve => server.close(() => resolve())); await f.close(); }
});

test("managed child Rex participation changes only its own settings and cannot use its relationship as generic task authority", async () => {
  const f = await fixture(true);
  try {
    const parentId = String(f.parent.id), parentSelection = (await f.runtime.modelSettings(parentId)).selection;
    const sibling = await f.runtime.createManagedChild(parentId, "Sibling", randomUUID()), siblingId = String(sibling.id);
    const status = await f.direct("status", { chatId: f.chatId }); assert.ok(status.ok);
    assert.equal(status.result.binding.kind, "task"); assert.equal(status.result.binding.managedParentChatId, parentId);
    assert.equal(status.result.managedChildren, 1); assert.equal(status.result.activity, undefined);
    const initial = (await f.runtime.modelSettings(f.chatId)).selection;
    const settings = { chatId: f.chatId, expected: initial, selection: { ...initial, thinkingLevel: "high" } };
    assert.notDeepEqual(settings.selection, initial);
    assert.equal((await f.direct("set_model_settings", settings)).ok, false, "startup is required even for managed children");
    assert.ok((await f.direct("rex_startup", { chatId: f.chatId, allocationId: f.scope.allocationId, blockId: f.scope.blockId })).ok);
    for (const worker of ["c".repeat(32), "a".repeat(32)]) {
      assert.equal((await f.direct("status", { chatId: f.chatId }, f.scope, worker)).ok, false);
      assert.equal((await f.direct("set_model_settings", settings, f.scope, worker)).ok, false);
      assert.equal((await f.direct("admit", { chatId: f.chatId, requestId: randomUUID(), text: "wrong worker", mode: "followUp" }, f.scope, worker)).ok, false);
    }
    assert.deepEqual((await f.direct("model_settings", { chatId: f.chatId })).result.selection, initial);
    const changed = await f.direct("set_model_settings", settings); assert.ok(changed.ok); assert.deepEqual(changed.result.selection, settings.selection);
    assert.deepEqual((await f.runtime.modelSettings(parentId)).selection, parentSelection);
    assert.deepEqual((await f.runtime.modelSettings(siblingId)).selection, parentSelection);
    const parentScope = await f.open(parentId);
    assert.ok((await f.direct("rex_startup", { chatId: parentId, allocationId: parentScope.allocationId, blockId: parentScope.blockId }, parentScope)).ok);
    assert.ok((await f.direct("status", { chatId: parentId }, parentScope)).ok);
    assert.equal((await f.direct("status", { chatId: f.chatId }, parentScope)).ok, false, "parent allocation does not authorize even reads of its managed child");
    for (const id of [parentId, siblingId, String(f.runtime.main.id), "999999"]) {
      for (const [command, args] of [
        ["status", { chatId: id }], ["history", { chatId: id }], ["model_settings", { chatId: id }], ["stop", { chatId: id }],
        ["admit", { chatId: id, requestId: randomUUID(), text: "cross-task", mode: "followUp" }], ["set_model_settings", { ...settings, chatId: id }],
      ] as const) {
        const refused = await f.direct(command, args); assert.equal(refused.ok, false, `${command}: ${id}`);
        assert.deepEqual(refused.error, { code: "conflict", message: "Remote task scope unavailable; earlier requests may have applied" }); assert.equal(refused.result, undefined);
      }
    }
    for (const [command, args] of [
      ["create_managed_child", { parentChatId: parentId, requestId: randomUUID(), title: "Forbidden sibling" }],
      ["create_task", { requestId: randomUUID(), title: "Forbidden", machineId: machine, cwd: "/remote workspace" }],
      ["list_chats", {}], ["list_hosts", {}], ["status", {}],
      ["rex_open", { chatId: f.chatId, requestId: randomUUID(), port: 52800 }],
    ] as const) {
      const refused = await f.direct(command, args); assert.equal(refused.ok, false, command); assert.equal(refused.error.code, "conflict");
    }
    assert.equal((await f.runtime.listChats()).items.length, 4); assert.equal(f.plans.length, 2);
    assert.deepEqual((await f.runtime.modelSettings(f.chatId)).selection, settings.selection);
    for (const id of [f.chatId, parentId, siblingId]) assert.deepEqual((await f.runtime.history(id)).items.filter(item => item.kind === "deck.input"), []);
  } finally { await f.close(); }
});

test("forged managed relationship cannot grant Rex authority when Pi canonical ownership is still captured", async () => {
  const f = await fixture(true);
  const { namedChildren } = await import("./subagent-view.test.support.js");
  try {
    const captured = (await namedChildren(f.runtime, f.chatId))[0]!, owned = await f.runtime.chat(captured.chatId);
    await owned.commit(async tx => {
      const saved = await tx.doc(ChatDoc, owned.id);
      saved.kind = "task"; saved.managedParentChatId = String(f.parent.id);
      delete saved.parentChatId; delete saved.ownerTaskId;
    }, context);
    assert.ok((await f.runtime.testHarness.commit(tx => tx.conversation(owned.id), context))!.owner);
    const discoveries = f.discoveries(), allocations = f.plans.length;
    await assert.rejects(dispatch({ version: 1, id: randomUUID(), command: "rex_open", hubId: f.runtime.hubId, args: { chatId: captured.chatId, requestId: randomUUID(), port: 52800 } }, { runtime: f.runtime, caller: { kind: "hub" } }), { code: "invalid" });
    assert.equal(f.discoveries(), discoveries); assert.equal(f.plans.length, allocations);
    assert.equal(await f.runtime.testHarness.snapshot(RexDoc, owned.id, context), undefined);
    const forgedScope = { ...f.scope, chatId: captured.chatId };
    for (const command of ["status", "model_settings", "stop"]) assert.equal((await f.direct(command, { chatId: captured.chatId }, forgedScope)).ok, false);
    assert.equal((await f.direct("rex_startup", { chatId: captured.chatId, allocationId: forgedScope.allocationId, blockId: forgedScope.blockId }, forgedScope)).ok, false);
    assert.equal((await f.runtime.history(captured.chatId)).items.filter(item => item.kind === "deck.input").length, 0);
  } finally { await f.close(); }
});

test("parent-pinned real task socket creates/opens a managed child in the same session; lost open ACK never retries implicitly or duplicates", async () => {
  const f = await fixture(), peers = new Set<Socket>(), requests: any[] = []; let drop = true;
  const server = createServer(socket => {
    peers.add(socket); socket.on("error", () => {}); socket.on("close", () => peers.delete(socket));
    socket.pipe(new FrameDecoder()).on("data", (frame: any) => {
      const request = JSON.parse(frame.body); requests.push(request);
      void taskClientResponse(f.runtime, machine, f.client, { ...frame, connectionId: "a".repeat(64), id: "b".repeat(64) }).then(body => {
        if (request.command === "open_managed_child" && drop) { drop = false; socket.destroy(); return; }
        socket.end(encodeFrame(JSON.parse(body)));
      }).catch(() => socket.destroy());
    }).on("error", () => socket.destroy());
  });
  await new Promise<void>(resolve => server.listen(f.client.socket, resolve)); await chmod(f.client.socket, 0o600);
  const relay = <K extends HubCommand>(command: K, args: CommandArgs[K]) => call(taskSend(f.client.socket, f.scope), command, args, f.runtime.hubId);
  try {
    const parentRex = await f.runtime.testHarness.snapshot(RexDoc, f.chat.id, context);
    const args = { parentChatId: f.chatId, title: "Socket child", requestId: randomUUID() };
    assert.equal((await f.direct("create_managed_child", args)).ok, false, "startup still required");
    await relay("rex_startup", { chatId: f.chatId, allocationId: f.scope.allocationId, blockId: f.scope.blockId });
    const child = await relay("create_managed_child", args);
    assert.equal(child.parentChatId, f.chatId);
    assert.deepEqual(await relay("create_managed_child", args), { ...child, brief: {} });
    await assert.rejects(relay("create_managed_child", { ...args, parentChatId: String(f.runtime.main.id) }), /not sent/);
    assert.equal((await f.direct("create_managed_child", { ...args, parentChatId: String(f.runtime.main.id) })).ok, false);
    const open = { chatId: f.chatId, childId: child.chatId, requestId: randomUUID(), port: 52800 };
    await assert.rejects(relay("open_managed_child", open), /unconfirmed/);
    await relay("status", { chatId: f.chatId });
    assert.equal(requests.filter(r => r.command === "open_managed_child").length, 1);
    const recovered = await relay("open_managed_child", open);
    await f.runtime.testHarness.waitForTask(Number(recovered.ack.taskId) as TaskId, context);
    assert.equal(recovered.ack.chatId, child.chatId); assert.equal(f.plans.length, 2);
    assert.equal(f.plans[1]!.sessionId, parentRex!.binding!.sessionId); assert.notEqual(f.plans[1]!.allocationId, parentRex!.allocationId);
    assert.equal((await f.runtime.terminalStatus(f.chatId)).binding!.taskId, parentRex!.binding!.taskId);
    assert.deepEqual((await f.runtime.history(child.chatId)).items, []); assert.deepEqual((await f.runtime.history(f.chatId)).items, []);
    // A relationship never grants ordinary foreign-target task operations.
    assert.equal((await f.direct("history", { chatId: child.chatId })).ok, false);
    assert.equal((await f.direct("rex_open", { chatId: child.chatId, requestId: randomUUID(), port: 52800 })).ok, false);
  } finally { for (const peer of peers) peer.destroy(); await new Promise<void>(resolve => server.close(() => resolve())); await f.close(); }
});

test("revoked parent allocation fences queued managed creation/opening before a child task or allocation is admitted", async () => {
  for (const command of ["create_managed_child", "open_managed_child"] as const) {
    const f = await fixture(), release = gate(), entered = gate();
    try {
      await f.direct("rex_startup", { chatId: f.chatId, allocationId: f.scope.allocationId, blockId: f.scope.blockId });
      const child = await f.runtime.createManagedChild(f.chatId, "Waiting", randomUUID());
      f.blockAdmission(release.promise);
      const occupying = f.runtime.admit(String(f.runtime.main.id), { requestId: randomUUID(), text: "blocking", mode: "steer" });
      const guarded = f.runtime.guardedCommand.bind(f.runtime);
      f.runtime.guardedCommand = (guard, fn) => guarded(async () => { await guard(); entered.release(); }, fn);
      const args = command === "create_managed_child" ? { parentChatId: f.chatId, title: "Denied", requestId: randomUUID() } : { chatId: f.chatId, childId: String(child.id), requestId: randomUUID(), port: 52800 };
      const pending = f.direct(command, args); await within(entered.promise);
      await f.chat.commit(async tx => { (await tx.doc(RexDoc, f.chat.id)).allocationId = randomUUID(); }, context);
      release.release(); await occupying;
      assert.equal((await pending).ok, false); assert.equal(f.plans.length, 1);
      assert.equal((await f.runtime.listChats()).items.length, 3); assert.equal((await f.runtime.terminalStatus(String(child.id))).status, "unallocated");
    } finally { release.release(); await f.close(); }
  }
});
