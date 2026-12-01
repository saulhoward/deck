import assert from "node:assert/strict";
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { chmod, mkdir, mkdtemp, readdir, readFile, rm, writeFile } from "node:fs/promises";
import { Agent, request as httpRequest } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";
import { pathToFileURL } from "node:url";
import { call, httpSend, type Send } from "./hub-client.js";
import { freeHubPort } from "./hub-port.test.support.js";

const binary = process.env.DECK_TEST_BINARY;
const sleep = (ms: number) => new Promise((done) => setTimeout(done, ms));
async function until(check: () => Promise<boolean>, failure: () => string): Promise<void> {
  for (let i = 0; i < 500; i++) { if (await check()) return; await sleep(10); }
  throw new Error(failure());
}

// A scratch hub with a fake `rex` first on PATH. Each Rex call leaves a file
// in `calls`, sleeps, then fails, so a rex_open spends that long in Rex.
async function startHub(t: { after: (fn: () => Promise<void>) => void }, options: { rexSeconds?: number; runtime?: (root: string) => Promise<string> } = {}) {
  const root = await mkdtemp(join(tmpdir(), "deck-pipes-"));
  assert.equal(spawnSync(binary!, ["init", "--directory", root]).status, 0);
  const bin = join(root, "bin"), calls = join(root, "calls");
  await mkdir(bin); await mkdir(calls);
  await writeFile(join(bin, "rex"), `#!/bin/sh\n: > '${calls}/'$$\nsleep ${options.rexSeconds ?? 0}\nexit 1\n`);
  await chmod(join(bin, "rex"), 0o755);
  const runtime = options.runtime ? await options.runtime(root) : resolve("runtime/dist/main.js");
  const port = await freeHubPort();
  const hub = spawn(binary!, ["serve", "--mock", "--port", String(port), "--directory", root, "--workspace", root, "--runtime", runtime], { env: { ...process.env, PATH: `${bin}:${process.env.PATH}` } });
  const closed = once(hub, "close") as Promise<[number | null, string | null]>;
  let errors = ""; hub.stderr.on("data", (chunk) => { errors += String(chunk); }); hub.stdout.resume();
  t.after(async () => {
    if (hub.exitCode === null && hub.signalCode === null) hub.kill("SIGKILL");
    await closed; await rm(root, { recursive: true, force: true });
  });
  await until(async () => errors.includes("hub listening") || hub.exitCode !== null, () => `Hub did not listen: ${errors}`);
  return { root, calls, hub, closed, port, send: httpSend(port), errors: () => errors };
}
async function ready(send: Send) {
  for (let i = 0; ; i++) {
    try { return await call(send, "status", {}); }
    catch (error) { if (i > 300) throw error; await sleep(20); }
  }
}
const failure = (promise: Promise<unknown>) => promise.then(() => "resolved", (error: Error) => error.message);

test("status polls stay fast beside a slow Rex open on another connection", { skip: !binary, timeout: 30_000 }, async (t) => {
  const { calls, send, port } = await startHub(t, { rexSeconds: 3 });
  const status = await ready(send);
  const task = await call(send, "create_task", { requestId: "slow", title: "Slow Rex", machineId: status.binding!.machineId, cwd: status.binding!.cwd }, status.hubId);
  const began = performance.now();
  let settled = false;
  const opening = failure(call(send, "rex_open", { chatId: task.chatId, requestId: randomUUID(), port }, status.hubId)).finally(() => { settled = true; });
  await until(async () => (await readdir(calls)).length > 0, () => "Rex was never called");
  const polls: number[] = [];
  while (!settled) {
    const start = performance.now();
    await call(send, "status", {});
    if (!settled) polls.push(performance.now() - start);
    await sleep(50);
  }
  assert.notEqual(await opening, "resolved"); // The fake Rex fails by design.
  assert.ok(performance.now() - began >= 2500, "The slow command did not stay in Rex");
  assert.ok(polls.length >= 10, `Only ${polls.length} polls overlapped the Rex open`);
  assert.ok(Math.max(...polls) < 500, `Slowest poll took ${Math.round(Math.max(...polls))} ms`);
});

test("a runtime exit fails every waiting command as unconfirmed and stops the hub", { skip: !binary, timeout: 30_000 }, async (t) => {
  // The wrapper records the runtime's PID, then runs the real runtime.
  const wrapper = async (root: string) => {
    const path = join(root, "runtime.mjs");
    await writeFile(path, `import {writeFileSync} from 'node:fs'; writeFileSync(${JSON.stringify(join(root, "runtime.pid"))}, String(process.pid)); await import(${JSON.stringify(pathToFileURL(resolve("runtime/dist/main.js")).href)});`);
    return path;
  };
  const { root, calls, send, port, hub, closed, errors } = await startHub(t, { rexSeconds: 3, runtime: wrapper });
  const status = await ready(send);
  const tasks = [];
  for (const name of ["one", "two", "three"]) tasks.push(await call(send, "create_task", { requestId: name, title: name, machineId: status.binding!.machineId, cwd: status.binding!.cwd }, status.hubId));
  const opens = tasks.map((task) => failure(call(send, "rex_open", { chatId: task.chatId, requestId: randomUUID(), port }, status.hubId)));
  await until(async () => (await readdir(calls)).length === tasks.length, () => "The Rex opens did not all reach Rex");
  process.kill(Number(await readFile(join(root, "runtime.pid"), "utf8")), "SIGKILL");
  for (const message of await Promise.all(opens)) assert.match(message, /unconfirmed/);
  const [code] = await closed;
  assert.notEqual(code, 0); assert.equal(hub.exitCode, code);
  assert.match(errors(), /runtime unavailable/);
});

test("a malformed reply on one command pipe fails every waiting command and stops the hub", { skip: !binary, timeout: 20_000 }, async (t) => {
  // Serves stdin and every inherited command pipe. It holds each request
  // until four are in flight, then answers the first with a malformed frame.
  const fixture = async (root: string) => {
    const path = join(root, "runtime.mjs");
    await writeFile(path, `import {Socket} from 'node:net'; import {writeFileSync} from 'node:fs';
      const fds = process.argv.slice(2)[12].split(',').map(Number), held = [];
      const pipes = [[process.stdin, process.stdout]];
      for (let i = 0; i < fds.length; i += 2) pipes.push([new Socket({fd: fds[i], readable: true, writable: false}), new Socket({fd: fds[i + 1], readable: false, writable: true})]);
      pipes.forEach(([input, output], index) => {
        let buffer = Buffer.alloc(0);
        input.on('data', (chunk) => {
          buffer = Buffer.concat([buffer, chunk]);
          if (buffer.length < 4 || buffer.length < 4 + buffer.readUInt32BE(0)) return;
          held.push({index, output});
          writeFileSync(${JSON.stringify(join(root, "pipes.json"))}, JSON.stringify(held.map((h) => h.index)));
          if (held.length === 4) { const body = Buffer.from('not json'), head = Buffer.alloc(4); head.writeUInt32BE(body.length); held[0].output.write(Buffer.concat([head, body])); }
        });
      });
      process.stdin.on('end', () => process.exit(0));`);
    return path;
  };
  const { root, send, closed, errors } = await startHub(t, { runtime: fixture });
  const results = await Promise.all([0, 1, 2, 3].map(() => failure(call(send, "status", {}))));
  for (const message of results) assert.match(message, /unconfirmed/);
  const pipes = JSON.parse(await readFile(join(root, "pipes.json"), "utf8")) as number[];
  assert.equal(new Set(pipes).size, 4, `Requests shared a pipe: ${pipes}`);
  const [code] = await closed;
  assert.notEqual(code, 0); assert.match(errors(), /runtime unavailable/);
});

test("one kept-alive connection carries a client's requests until a refusal closes it", { skip: !binary, timeout: 20_000 }, async (t) => {
  const { send, port } = await startHub(t);
  await ready(send);
  const agent = new Agent({ keepAlive: true, maxSockets: 1 });
  t.after(() => agent.destroy());
  const post = (body: string) => new Promise<{ status: number; reused: boolean; connection: string | undefined }>((done, reject) => {
    const request = httpRequest({ host: "127.0.0.1", port, path: "/v1/command", method: "POST", agent, headers: { "content-type": "application/json", "content-length": Buffer.byteLength(body) } }, (response) => {
      response.resume();
      response.on("end", () => done({ status: response.statusCode!, reused: request.reusedSocket, connection: response.headers.connection }));
    });
    request.on("error", reject); request.end(body);
  });
  const status = JSON.stringify({ version: 1, id: "reuse", command: "status", args: {} });
  const replies = [];
  for (let i = 0; i < 3; i++) replies.push(await post(status));
  assert.deepEqual(replies.map((reply) => [reply.status, reply.reused, reply.connection]), [[200, false, undefined], [200, true, undefined], [200, true, undefined]]);
  assert.deepEqual(await post("not json"), { status: 400, reused: true, connection: "close" });
  assert.deepEqual(await post(status), { status: 200, reused: false, connection: undefined });
});
