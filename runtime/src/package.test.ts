import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import { cp, mkdir, mkdtemp, readFile, realpath, rm, symlink, writeFile } from "node:fs/promises";
import { freeHubPort } from "./hub-port.test.support.js";
import { encodeFrame } from "./protocol.js";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { pathToFileURL } from "node:url";

const binary = process.env.DECK_PACKAGE_BINARY;
// The Nix checks say whether the runtime must read the package's own record:
// "hashed" inside the package build, where $out is still writable, and "read"
// once it is a registered store path. Elsewhere the source is not asserted.
const expectRecord = process.env.DECK_PACKAGE_RECORD;
// Store paths with the package's native binary beside a missing, malformed or another package's record.
const variants = process.env.DECK_PACKAGE_RECORD_VARIANTS?.split(" ").filter(Boolean) ?? [];

test("the build record matches the digest the runtime hashes, and only an installed package's own record is read", { skip: !binary, timeout: 60_000 }, async () => {
  const pkg = dirname(dirname(await realpath(binary!)));
  const record = JSON.parse(await readFile(join(pkg, "share/deck/implementation.json"), "utf8")) as { paths: Record<string, string>; digests: Record<string, string> };
  assert.equal(record.paths.native, await realpath(join(pkg, "bin/.deck-wrapped")));
  assert.equal(record.paths.root, await realpath(join(pkg, "libexec/deck")));
  // The testkit has no node_modules, so bind with the installed package's own code.
  const { bindImplementation, startupImplementation } = await import(pathToFileURL(join(pkg, "libexec/deck/runtime/dist/compatibility.js")).href) as typeof import("./compatibility.js");
  const expected = bindImplementation(record.digests["--mock"]!, true);
  const scratch = await realpath(await mkdtemp(join(tmpdir(), "deck-record-")));
  const env = { HOME: scratch, PATH: "/missing-tools", DECK_CLIENT_STATE_DIRECTORY: join(scratch, "client"), DECK_RUNTIME_ROOT: join(pkg, "libexec/deck"), DECK_NODE: record.paths.node! };
  const state = join(scratch, "state");
  const serve = (executable: string, ...flags: string[]) => {
    const run = spawnSync(executable, ["serve", "--stdio", "--mock", "--directory", state, "--workspace", scratch, ...flags], { env, input: encodeFrame({ version: 1, id: "status", command: "status", args: {} }), timeout: 20_000 });
    assert.equal(run.status, 0, run.stderr.toString());
    const reply = JSON.parse(run.stdout.subarray(4).toString()) as { ok: boolean; result: { implementation: string } };
    assert.equal(reply.ok, true);
    assert.equal(reply.result.implementation, expected);
    return /deck: implementation (from the build record|hashed)\n/.exec(run.stderr.toString())?.[1];
  };
  const own = (source: string | undefined) => { if (expectRecord) assert.equal(source, expectRecord === "read" ? "from the build record" : "hashed"); };
  try {
    assert.equal(spawnSync(binary!, ["init", "--directory", state], { env }).status, 0);
    own(serve(binary!));
    // A writable root that links its packages from the store hashes every byte, and agrees.
    const copy = join(scratch, "copy");
    await mkdir(join(copy, "runtime"), { recursive: true });
    await cp(join(pkg, "libexec/deck/package.json"), join(copy, "package.json"));
    await cp(join(pkg, "libexec/deck/runtime/dist"), join(copy, "runtime/dist"), { recursive: true });
    assert.equal(spawnSync("chmod", ["-R", "u+w", copy]).status, 0); // Store modes are read-only.
    await symlink(join(pkg, "libexec/deck/node_modules"), join(copy, "node_modules"));
    assert.equal(serve(binary!, "--runtime", join(copy, "runtime/dist/main.js")), "hashed");
    // A writable directory that links the native binary from the store cannot plant a record beside the link.
    const planted = join(scratch, "planted");
    await mkdir(join(planted, "bin"), { recursive: true }); await mkdir(join(planted, "share/deck"), { recursive: true });
    await symlink(join(pkg, "bin/.deck-wrapped"), join(planted, "bin/.deck-wrapped"));
    await writeFile(join(planted, "share/deck/implementation.json"), JSON.stringify({ ...record, digests: { "--mock": "0".repeat(64), "--chatgpt": "0".repeat(64), "--api-key": "0".repeat(64) } }));
    own(serve(join(planted, "bin/.deck-wrapped")));
    // The native launcher passes its resolved path, so also ask with the link itself.
    const linked = await startupImplementation({ native: join(planted, "bin/.deck-wrapped"), entry: record.paths.entry!, node: record.paths.node!, mode: "--mock" });
    assert.equal(linked.code, record.digests["--mock"]); own(linked.recorded ? "from the build record" : "hashed");
    assert.ok(expectRecord !== "read" || variants.length, "The installed check must pass record variants");
    for (const variant of variants) assert.equal(serve(join(variant, "bin/.deck-wrapped")), "hashed", variant);
  } finally { await rm(scratch, { recursive: true, force: true }); }
});

test("installed package runs hub, lazy provider imports and native tools outside the checkout without Node on PATH", { skip: !binary, timeout: 20_000 }, async () => {
  const scratch = await mkdtemp(join(tmpdir(), "deck-package-"));
  let state = join(scratch, "state");
  const env = { ...process.env, HOME: scratch, DECK_CLIENT_STATE_DIRECTORY: join(scratch, "client"), PATH: "/missing-tools", DECK_NODE: "/missing-node", DECK_RUNTIME_ROOT: "/missing-runtime" };
  const invoke = (args: string[], input?: string) => spawnSync(binary!, args, { cwd: scratch, env, encoding: "utf8", timeout: 10_000, ...(input === undefined ? {} : { input }) });
  let hub: ReturnType<typeof spawn> | undefined;
  try {
    assert.equal(invoke(["init", "--directory", state]).status, 0);
    const fixture = join(scratch, "native-smoke.mjs");
    await writeFile(fixture, `
      import assert from 'node:assert/strict';
      import { pathToFileURL } from 'node:url';
      const root = process.env.DECK_RUNTIME_ROOT;
      // Load the pinned provider SDK asset without authenticating or making requests.
      await import(pathToFileURL(root+'/node_modules/@earendil-works/pi-ai/dist/api/openai-responses.js'));
      const { PipeFiles } = await import(pathToFileURL(root+'/runtime/dist/host-files.js'));
      const args = process.argv.slice(2);
      const tools = new PipeFiles(Number(args[6]),Number(args[7]),Number(args[8]));
      const binding = {machineId:args[1],cwd:args[2]};
      try {
        assert.equal((await tools.call(binding,'100','write',{path:'packaged.txt',content:'installed tools work'})).ok,true);
        let sampled=false;
        // Only Bash builtins: PATH deliberately contains no sleep/coreutils.
        // Resume the stopped shell only after observing its pre-settlement sample.
        const bash = await tools.call(binding,'101','bash',{command:'printf "packaged-shell:%s" "$$"; kill -STOP "$$"',timeout:5},undefined,sample=>{const pid=/^packaged-shell:([1-9][0-9]*)$/.exec(sample.output)?.[1]; if(pid){sampled=true; process.kill(Number(pid),'SIGCONT');}});
        assert.equal(bash.ok,true); assert.match(bash.output,/packaged-shell/); assert.equal(sampled,true);
        assert.equal((await tools.call(binding,'102','write',{path:'AGENTS.md',content:'PACKAGED_PROJECT_INSTRUCTIONS'})).ok,true);
      // Seed more than one retained page through the packaged adapter, with no inference.
      const { BACKGROUND_CONTEXT: context } = await import(pathToFileURL(root+'/node_modules/@earendil-works/chord/dist/context/index.js'));
      const { DeckRuntime } = await import(pathToFileURL(root+'/runtime/dist/deck.js'));
      const { providers } = await import(pathToFileURL(root+'/runtime/dist/providers.js'));
      const { fauxAssistantMessage, fauxToolCall } = await import(pathToFileURL(root+'/node_modules/@earendil-works/pi-ai/dist/providers/faux.js'));
      const provider = providers('--mock',args[0]+'.unused-auth',args[1]);
      const runtime = await DeckRuntime.open(args[0], {models:provider.models,model:provider.model,binding,hostFiles:tools,environment:()=>{throw new Error('No local fallback');}});
      try {
        const imported=await runtime.importInstructions(String(runtime.main.id),'package-import');
        const settled=await runtime.testHarness.waitForTask(imported,context);
        assert.equal(settled.state.outcome.status,'completed'); assert.equal(settled.state.outcome.result.status,'applied');
        assert.equal(await runtime.importInstructions(String(runtime.main.id),'package-import'),imported);
        assert.equal((await runtime.instructionSource(String(runtime.main.id))).path,'AGENTS.md');
        const agent = await runtime.main.agent(context);
        for (const name of ['host_list','task_list','task_history','task_activity','task_create','task_message','hub_message','subagent']) assert.ok(agent.tools.some(tool => tool.name === name));
        await runtime.main.commit(async tx => {
          for (let i=0;i<110;i++) await tx.appendEntry(runtime.main.id,{kind:'deck.input',data:{text:'packaged retained '+i}});
          // Seed a paired tool exchange that the packaged hub must serve back.
          await tx.appendEntry(runtime.main.id,{kind:'pi.assistant',model:[fauxAssistantMessage(fauxToolCall('bash',{command:'printf packaged-shell'},{id:'seeded-call'}),{stopReason:'toolUse'})]});
          await tx.appendEntry(runtime.main.id,{kind:'pi.tool-result',model:[{role:'toolResult',toolCallId:'seeded-call',toolName:'bash',content:[{type:'text',text:'seeded packaged tool result'}],isError:false,timestamp:Date.now(),details:{code:'ok',exitCode:0}}]});
        },context);
      } finally { await runtime.close(); }
      } finally { await tools.close(); }
    `);
    const native = invoke(["serve", "--stdio", "--mock", "--directory", state, "--runtime", fixture, "--workspace", scratch]);
    assert.equal(native.status, 0, native.stderr);
    assert.equal(await readFile(join(scratch, "packaged.txt"), "utf8"), "installed tools work");
    const snapshot = join(scratch, "backup");
    const backed = invoke(["backup", "--directory", state, "--output", snapshot]); assert.equal(backed.status, 0, backed.stderr);
    const restored = join(scratch, "restored");
    const recovery = invoke(["restore", "--from", snapshot, "--directory", restored]); assert.equal(recovery.status, 0, recovery.stderr);
    assert.match(recovery.stdout, /no work resumed/); state = restored; // Serve the restored canonical transcript/receipts below.
    const port = await freeHubPort();
    hub = spawn(binary!, ["serve", "--mock", "--directory", state, "--workspace", scratch, "--port", String(port)], { cwd: scratch, env, stdio: ["pipe", "pipe", "pipe"] });
    let errors = ""; hub.stderr!.on("data", (chunk) => { errors += String(chunk); });
    const command = async (name: string, args = {}) => {
      const response = await fetch(`http://127.0.0.1:${port}/v1/command`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ version: 1, id: "smoke", command: name, args }), signal: AbortSignal.timeout(2000) });
      assert.equal(response.status, 200);
      const value = await response.json() as { ok: boolean; result: Record<string, unknown> };
      assert.equal(value.ok, true); return value.result;
    };
    let status: Record<string, unknown> | undefined;
    for (let i = 0; i < 100; i++) {
      try { status = await command("status"); break; }
      catch { await new Promise((resolve) => setTimeout(resolve, 30)); }
    }
    assert.ok(status, errors);
    assert.match(String(status.implementation), /^[a-f0-9]{64}$/);
    const checkpoint = await command("history", { chatId: status.mainChatId, limit: 1 });
    const checkpointId = String((checkpoint.items as Record<string, unknown>[])[0]!.id);
    const message = await command("admit", { chatId: status.mainChatId, requestId: "packaged-message", text: "packaged chat", mode: "steer" });
    assert.equal(typeof message.submissionId, "string");
    for (let i = 0; i < 100; i++) {
      if (JSON.stringify(await command("history", { chatId: status.mainChatId })).includes("no inference performed")) break;
      await new Promise((resolve) => setTimeout(resolve, 20));
    }
    const caughtUp = await command("history", { chatId: status.mainChatId, after: checkpointId, limit: 100, includeProgress: true });
    assert.equal((caughtUp.progress as Record<string, unknown>).provisional, true);
    const preview = await command("progress", { chatId: status.mainChatId });
    assert.equal(preview.version, 1); assert.equal(preview.chatId, status.mainChatId);
    assert.match(JSON.stringify(caughtUp), /packaged chat/); assert.match(JSON.stringify(caughtUp), /no inference performed/);
    assert.ok((caughtUp.items as Record<string, unknown>[]).every((entry) => Number(entry.id) > Number(checkpointId)));
    const binding = status.binding as Record<string, unknown>;
    const task = await command("create_task", { requestId: "packaged-task", title: "Packaged task", machineId: binding.machineId, cwd: binding.cwd });
    await writeFile(join(scratch, "AGENTS.md"), "PACKAGED_RELOADED_INSTRUCTIONS");
    let retained = ""; let before: unknown;
    do {
      const page = await command("history", { chatId: status.mainChatId, limit: 100, ...(before === undefined ? {} : { before }) });
      retained += JSON.stringify(page.items); before = page.next;
    } while (before !== undefined);
    assert.match(retained, /"packaged retained 0"/); assert.match(retained, /seeded packaged tool result/);
    const chats = await command("list_chats");
    assert.ok((chats.items as Record<string, unknown>[]).some((chat) => chat.chatId === task.chatId && chat.title === "Packaged task"));
    const imported = await command("import_instructions", { chatId: status.mainChatId, requestId: "packaged-import", machineId: binding.machineId, cwd: binding.cwd });
    const importId = String(imported.taskId); assert.doesNotMatch(JSON.stringify(imported), /PACKAGED_RELOADED_INSTRUCTIONS/);
    let applied = false;
    for (let i = 0; i < 100; i++) {
      const receipt = await command("instruction_status", { chatId: status.mainChatId, taskId: importId });
      if ((receipt.import as Record<string, unknown>).state === "terminal") {
        assert.equal(((receipt.import as Record<string, unknown>).result as Record<string, unknown>).status, "applied");
        assert.equal((receipt.source as Record<string, unknown>).sha256, createHash("sha256").update("PACKAGED_RELOADED_INSTRUCTIONS").digest("hex")); applied = true; break;
      }
      await new Promise((resolve) => setTimeout(resolve, 20));
    }
    assert.ok(applied);
  } finally {
    if (hub && hub.exitCode === null && hub.signalCode === null) {
      const closed = once(hub, "close"); hub.kill("SIGTERM"); await closed;
    }
    await rm(scratch, { recursive: true, force: true });
  }
});
