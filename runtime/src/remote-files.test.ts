import assert from "node:assert/strict";
import test from "node:test";
import { spawn } from "node:child_process";
import { RoutedFiles } from "./remote-files.js";
import { PipeFiles } from "./host-files.js";
import { FrameDecoder, encodeFrame } from "./protocol.js";
const local = "a".repeat(32), remote = "b".repeat(32);
test("routing never falls back from an unavailable saved host or enables remote Rex", async () => {
  let calls = 0, closed = false;
  const native = { call: async () => { calls++; return { ok: true, output: "local" }; }, close: async () => { closed = true; } } as unknown as PipeFiles;
  const files = new RoutedFiles(local, native, { hubId: "hub", hosts: [] });
  assert.equal((await files.call({ machineId: remote, cwd: "/remote" }, "1", "write", { path: "file", content: "never local" })).code, "offline");
  assert.equal((await files.call({ machineId: remote, cwd: "/remote" }, "2", "rex_allocate", { plan: "{}" })).code, "offline");
  assert.equal(calls, 0);
  assert.equal((await files.call({ machineId: local, cwd: "/local" }, "3", "read", { path: "file" })).output, "local");
  assert.equal(calls, 1); await files.close(); assert.equal(closed, true);
});
// Exercise evented inherited descriptors with more readers than libuv's default
// threadpool. The child is only a client adapter; it never opens a Pi store.
test("evented remote pipes do not starve filesystem work and fence only their own host", { timeout: 10_000 }, async () => {
  const script = `
    import { PipeFiles } from ${JSON.stringify(new URL("./host-files.js", import.meta.url).href)};
    import { readFile } from 'node:fs/promises';
    const hosts = Array.from({length: 5}, (_, i) => new PipeFiles(3+i*3, 4+i*3, 5+i*3));
    await readFile(process.argv[1]);
    const binding = {machineId:'${remote}',cwd:'/remote'};
    console.log(JSON.stringify(await Promise.all(hosts.map((host, i) => host.call(binding, String(i+1), 'read', {path:'x'}).catch(e=>({error:e.message}))))));
    console.log(JSON.stringify(await hosts[4].call(binding,'20','read',{path:'x'})));
    await Promise.all(hosts.map(h=>h.close()));
  `;
  const child = spawn(process.execPath, ["--input-type=module", "-e", script, new URL("./remote-files.test.js", import.meta.url).pathname], { stdio: ["ignore", "pipe", "pipe", ...Array.from({ length: 15 }, () => "pipe" as const)] });
  let output = "", errors = ""; child.stdout!.on("data", b => { output += b; }); child.stderr!.on("data", b => { errors += b; });
  const completion = new Promise<number | null>(r => child.on("exit", r));
  try {
    for (let i = 0; i < 5; i++) {
      const decoder = new FrameDecoder(); const requests = child.stdio[4 + i * 3]!, results = child.stdio[3 + i * 3]!;
      (requests as import("node:stream").Readable).pipe(decoder).on("data", (request: { id: string }) => {
        if (i === 0) results.destroy();
        else (results as import("node:stream").Writable).write(encodeFrame({version: 1, id: request.id, result: {ok:true,output:`host-${i}`}}));
      });
    }
    assert.equal(await completion, 0, errors);
    const [first, second] = output.trim().split("\n").map(line => JSON.parse(line));
    assert.match(first[0].error, /effect_uncertain/);
    for (let i = 1; i < 5; i++) assert.equal(first[i].output, `host-${i}`);
    assert.equal(second.output, "host-4");
  } finally { child.kill("SIGKILL"); }
});
