import assert from "node:assert/strict";
import test from "node:test";
import { checkAny, checkRules, countAny, rules } from "./check-shared-helpers.mjs";

const errorsFor = (path, text) => checkRules([{ path, text }]).filter(error => error.startsWith(`${path}:`));

// One re-implementation per rule, in the shape an earlier copy had.
const violations = [
  ["pi-id-bound", "runtime/src/new-route.ts", "const safe = (id: string) => /^[1-9]\\d*$/.test(id) && Number.isSafeInteger(Number(id));"],
  ["pi-id-bound", "src/new_route.zig", "    return (std.fmt.parseInt(u64, id, 10) catch return false) <= 9007199254740991;"],
  ["atomic-write", "src/new_store.zig", "    const temporary = try std.fmt.allocPrint(a, \"{s}.tmp\", .{name});"],
  ["atomic-write", "runtime/src/new-store.ts", "const temporary = `${path}.${randomUUID()}.tmp`;"],
  ["frame", "src/new_link_test.zig", "    std.mem.writeInt(u32, &head, @intCast(body.len), .big);"],
  ["frame", "runtime/src/new-pipe.ts", "header.writeUInt32BE(body.length);"],
  ["rex-cli", "src/new_rex.zig", "    const argv = &.{ executable, \"--autostart=false\", \"whoami\" };"],
  ["writer-lock", "runtime/src/new-main.ts", "if (!fstatSync(lockFd).isFile()) throw new Error(\"Missing inherited writer lock\");"],
  ["writer-lock", "runtime/src/new-main.ts", "const expected = statSync(join(state, \"writer.lock\"));"],
  ["command-list", "runtime/src/new-access.ts", "const allowed = new Set([\"status\", \"history\", \"rex_startup\"]);"],
  ["command-list", "runtime/src/new-policy.ts", "else if (command === \"rex_open\" || command === \"open_managed_child\") action = \"inspect_terminal\";"],
  ["command-list", "runtime/src/new-login.ts", "type Login = \"login_start\" | \"login_reply\";"],
  ["command-list", "src/new_ingress.zig", "    if (std.mem.eql(u8, command, \"subagent_view\") or std.mem.eql(u8, command, \"message_content\")) return true;"],
  ["host-binary", "runtime/src/new.test.ts", "await invoke(\"/usr/bin/env\", [\"node\", script]);"],
  ["host-binary", "src/new_test.zig", "    const argv = &.{ \"/bin/cat\", path };"],
  ["host-binary", "scripts/new-pty-test.py", "os.execv('/bin/sleep', ['/bin/sleep', '60'])"],
  ["host-binary", "runtime/src/new.test.fixture.ts", "await writeFile(fake, `#!/usr/bin/env node\\nprocess.exit(0)`);"],
  ["test-harness", "runtime/src/new-route.ts", "const binding = await runtime.testHarness.snapshot(ChatDoc, id, context);"],
];

test("every rule fails a re-implementation with file, line and the owner", () => {
  for (const [name, path, line] of violations) {
    const errors = errorsFor(path, `// header\n${line}\n`);
    assert.equal(errors.length, 1, `${name}: ${line}`);
    assert.match(errors[0], new RegExp(`^${path.replaceAll(".", "\\.")}:2: \\[${name}\\] `));
  }
  assert.deepEqual(new Set(violations.map(([name]) => name)), new Set(rules.map(rule => rule.name)));
});

test("an allowlisted file may match, and an entry that stops matching fails", () => {
  assert.deepEqual(errorsFor("src/rex_cli.zig", "&.{ \"--autostart=false\" }"), []);
  const [stale] = checkRules([{ path: "src/rex_cli.zig", text: "" }]).filter(error => error.startsWith("src/rex_cli.zig"));
  assert.match(stale, /\[rex-cli\] allowlisted but no longer matches/);
});

test("rules without tests skip test files and Zig test blocks only", () => {
  assert.deepEqual(errorsFor("runtime/src/new.test.ts", "assert.ok(valid(String(Number.MAX_SAFE_INTEGER)));"), []);
  const zig = ["test \"boundary\" {", "    try check(\"9007199254740991\");", "}", "const bound = 9007199254740991;"].join("\n");
  assert.deepEqual(errorsFor("src/new_route.zig", zig).map(error => error.split(" ")[0]), ["src/new_route.zig:4:"]);
});

test("one command name, or names apart in code, is not a list", () => {
  assert.deepEqual(errorsFor("runtime/src/new-client.ts", "if (request.command === \"rex_startup\") refuse(); await call(send, \"status\", {});"), []);
  assert.deepEqual(errorsFor("runtime/src/new-client.ts", "validResult(\"rex_status\", args, status, hub) || validResult(\"rex_inspect\", args, inspection, hub)"), []);
  assert.deepEqual(errorsFor("src/new_bridge.zig", "    const status = s.object.get(\"status\"); if (std.mem.eql(u8, kind, \"history\")) return;"), []);
});

test("tests may run /bin/sh and tools from PATH", () => {
  assert.deepEqual(errorsFor("runtime/src/new.test.ts", "spawn(\"/bin/sh\", [\"-c\", \"ps -o pid=\"]); writeFile(fake, \"#!/bin/sh\\nexit 0\");"), []);
  assert.deepEqual(errorsFor("scripts/new-pty-test.py", "#!/usr/bin/env python3"), []);
});

test("countAny counts any as a type, outside strings and comments", () => {
  const text = [
    "const a: any = 1; const b = c as any; const d = <any>e;",
    "type F = Promise<any> | Record<string, any> | any[];",
    "// first: any failed refresh",
    "const g = \"note: any value\"; /* h as any */",
    "const anything: unknown = company;",
  ].join("\n");
  assert.equal(countAny(text), 6);
});

test("the any limits fail an increase or a new file and note a decrease", () => {
  const files = [
    { path: "runtime/src/kept.ts", text: "let a: any;" },
    { path: "runtime/src/grew.ts", text: "let a: any; let b: any;" },
    { path: "runtime/src/new.ts", text: "let a = b as any;" },
    { path: "runtime/src/new.test.ts", text: "let a = b as any;" },
  ];
  const { errors, notes } = checkAny(files, { "runtime/src/kept.ts": 1, "runtime/src/grew.ts": 1, "runtime/src/shrank.ts": 2 });
  assert.deepEqual(errors.map(error => error.split(" ")[0]), ["runtime/src/grew.ts:", "runtime/src/new.ts:"]);
  assert.deepEqual(notes.map(note => note.split(" ")[0]), ["runtime/src/shrank.ts:"]);
  assert.match(notes[0], /0 uses of any as a type, below the limit of 2\. Lower it in scripts\/any-allowlist\.json/);
});
