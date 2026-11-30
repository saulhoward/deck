import assert from "node:assert/strict";
import { readFileSync, mkdtempSync, writeFileSync, rmSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { tmpdir } from "node:os";
import { join } from "node:path";
import ts from "typescript";
import test from "node:test";
import { compileSchema, patternTokens } from "./generate-contracts.mjs";
import { churn, edits } from "./contract-churn.mjs";

const schema = JSON.parse(readFileSync(new URL("../contracts/wire.schema.json", import.meta.url), "utf8"));
test("contract generation is deterministic and independent of object identity", () => {
  const first = compileSchema(schema); const second = compileSchema(structuredClone(schema));
  assert.deepEqual(second, first);
  assert.match(first.ts, /export type RequestEnvelope/);
  assert.match(first.zig, /pub fn parseRexAllocationPlan/);
});

const helpers = (output) => ({
  ts: new Map([...output.ts.matchAll(/^function (v_\w+)\(x: unknown\): boolean \{ return (.*); \}$/gm)].map(([, name, body]) => [name, body])),
  zig: new Map([...output.zig.matchAll(/^fn (v_\w+)\(x: std\.json\.Value\) bool \{\n([\s\S]*?)\n\}$/gm)].map(([, name, body]) => [name, body.trim()])),
});

test("schema edits rename no existing validator and leave unrelated lines untouched", () => {
  const before = helpers(compileSchema(schema));
  for (const [name, edit] of Object.entries(edits)) {
    const copy = structuredClone(schema); edit(copy); const after = helpers(compileSchema(copy));
    for (const language of ["ts", "zig"]) for (const [helper, body] of before[language]) assert.equal(after[language].get(helper), body, `${name}: ${language} ${helper}`);
  }
  const added = churn(schema)["new definition"];
  assert.deepEqual([added.zig.removed, added.ts.removed], [0, 0]);
});

test("each distinct validator body is emitted once and references call the definition validator", () => {
  const output = compileSchema(schema); const found = helpers(output);
  assert.equal(found.ts.size, found.zig.size);
  for (const [language, forward] of [["ts", /^(valid|v_)\w+\(x\)$/], ["zig", /^return (valid|v_)\w+\(x\);$/]]) {
    const bodies = [...found[language].values()];
    assert.equal(new Set(bodies).size, bodies.length, language);
    assert.equal(bodies.filter((body) => forward.test(body)).length, 0, language);
  }
  assert.match(output.ts, /export const validStatusArgs = .*validPiId\(x\.chatId\)/);
  assert.match(output.zig, /pub fn validStatusArgs\(x: std\.json\.Value\) bool \{\n[^}]*validPiId\(value\)/);
});

test("unsupported schemas fail generation instead of dropping constraints", () => {
  const mutations = [
    (s) => { s.$schema = "future"; },
    (s) => { s.$ref = "https://example.invalid/remote"; },
    (s) => { s.$defs.TransportId.format = "uuid"; },
    (s) => { s.$defs.TransportId.minLength = -1; },
    (s) => { s.$defs.TransportId.maxLength = 0; },
    (s) => { s.$defs.TransportId.type = "array"; },
    (s) => { s.$defs.RequestEnvelope.additionalProperties = {}; },
    (s) => { s.$defs.RequestEnvelope.required.push("absent"); },
    (s) => { s.$defs.TransportId.$ref = "#/$defs/ChatId"; },
    (s) => { s.$defs.ChatId = { $ref: "#/$defs/ChatId" }; },
    (s) => { s.$defs.ChatId = { $ref: "#/$defs/Missing" }; },
    (s) => { s.$defs.ChatId = { enum: ["ᚠ", "ᚠ"] }; },
    (s) => { s.$defs.ChatId = { type: "integer", minimum: 0, maximum: 9007199254740992 }; },
    (s) => { s.$defs.NullableRexUuid.anyOf[1].type = "boolean"; },
  ];
  for (const mutation of mutations) {
    const copy = structuredClone(schema); mutation(copy);
    assert.throws(() => compileSchema(copy), /^Error: Contract schema:/);
  }
});

test("object oneOf variants must exclude each other by a required constant or a forbidden required property", () => {
  const output = compileSchema(schema);
  assert.match(output.ts, /export type ResponseEnvelope = SuccessResponse \| ErrorResponse/);
  assert.match(output.zig, /pub const ResponseEnvelope = union\(enum\)/);
  assert.match(output.zig, /pub fn jsonParseFromValue/);
  // Both TuiResponse successes have `ok: true`. Each requires a property the other forbids.
  assert.match(output.ts, /\| \{ version: 1; id: TransportId; ok: true; unchanged: true \}/);
  // With open objects, only the `ok` constant keeps the envelope's variants apart.
  const open = (s) => { s.$defs.SuccessResponse.additionalProperties = true; s.$defs.ErrorResponse.additionalProperties = true; };
  for (const mutation of [
    (s) => { open(s); s.$defs.ErrorResponse.properties.ok.const = true; },
    (s) => { s.$defs.ErrorResponse.properties.ok.const = true; s.$defs.ErrorResponse.additionalProperties = true; s.$defs.SuccessResponse.properties.error = {}; },
    (s) => { open(s); s.$defs.ErrorResponse.required = s.$defs.ErrorResponse.required.filter((key) => key !== "ok"); },
    (s) => { open(s); s.$defs.ErrorResponse.properties.ok = { type: "boolean" }; },
    (s) => { s.$defs.ResponseEnvelope.oneOf.push({ type: "null" }); },
    (s) => { s.$defs.ResponseEnvelope.oneOf.length = 1; },
    (s) => { s.$defs.ResponseEnvelope.oneOf = Array(9).fill({ $ref: "#/$defs/SuccessResponse" }); },
    (s) => { s.$defs.ResponseEnvelope.oneOf[0] = { $ref: "#/$defs/ResponseEnvelope" }; },
  ]) { const copy = structuredClone(schema); mutation(copy); assert.throws(() => compileSchema(copy), /^Error: Contract schema:/); }
});

test("identifier string enums generate native enums and closed executable guards", () => {
  const output = compileSchema(schema);
  assert.match(output.ts, /export type RexPresenceState = "unavailable" \| "identity_changed"/);
  assert.match(output.zig, /pub const RexPresenceState = enum/);
  assert.match(output.ts, /export type AdmissionMode = "steer" \| "followUp"/);
  assert.match(output.zig, /@"followUp"/);
  assert.match(output.zig, /pub const AgentRune = \[\]const u8/);
  assert.match(output.ts, /export type AgentRune = "ᚠ"/);
  for (const values of [[], ["pending", "pending"], ["pending", 1], ["\ud800"], ["pending\n"]]) {
    const copy = structuredClone(schema); copy.$defs.RexPresenceState.enum = values;
    assert.throws(() => compileSchema(copy), /^Error: Contract schema:/);
  }
});

test("bounded homogeneous arrays require supported items/limits and reject unsupported constraints", () => {
  for (const change of [
    { maxItems: undefined }, { maxItems: -1 }, { maxItems: 4097 }, { maxItems: 1.5 },
    { minItems: -1 }, { minItems: 101 }, { minItems: 0.5 },
    { items: undefined }, { items: false }, { items: [] }, { items: { $ref: "#/$defs/ChatListItems" } },
    { uniqueItems: true }, { prefixItems: [] }, { contains: {} },
  ]) {
    const copy = structuredClone(schema); Object.assign(copy.$defs.ChatListItems, change);
    // Undefined is not valid authored JSON: remove it to exercise missing keys.
    const encoded = JSON.parse(JSON.stringify(copy));
    assert.throws(() => compileSchema(encoded), /^Error: Contract schema:/);
  }
});

test("arrays, nullable elements and optional fields inside discriminated union codecs execute in both languages", async () => {
  const probe = {
    $schema: schema.$schema, $id: "https://deck.invalid/compiler-array-test", $ref: "#/$defs/BoundedArray",
    $defs: {
      Variant: { oneOf: [
        { type: "object", properties: { kind: { const: "pending" }, values: { $ref: "#/$defs/BoundedArray" } }, required: ["kind"], additionalProperties: false },
        { type: "object", properties: { kind: { const: "done" } }, required: ["kind"], additionalProperties: false },
      ] },
      BoundedArray: { type: "array", items: { anyOf: [{ type: "integer", minimum: -2, maximum: 2 }, { type: "null" }] }, minItems: 1, maxItems: 3 },
      Wrapper: { type: "object", properties: { values: { $ref: "#/$defs/BoundedArray" }, legacy: { anyOf: [{ type: "string" }, { type: "null" }] } }, required: [], additionalProperties: false },
    },
  };
  const output = compileSchema(probe);
  const javascript = ts.transpileModule(output.ts, { compilerOptions: { module: ts.ModuleKind.ESNext } }).outputText;
  const guards = await import(`data:text/javascript;base64,${Buffer.from(javascript).toString("base64")}`);
  for (const value of [[1], [null, 2, -2]]) assert.equal(guards.validBoundedArray(value), true);
  for (const value of [[], [1, 2, 1, 2], [3], [1.5], ["1"], new Array(2)]) assert.equal(guards.validBoundedArray(value), false);
  for (const value of [{ kind: "pending" }, { kind: "pending", values: [1, null] }, { kind: "done" }]) assert.equal(guards.validVariant(value), true);
  for (const value of [{ kind: "pending", values: null }, { kind: "done", values: [1] }]) assert.equal(guards.validVariant(value), false);
  assert.equal(guards.validWrapper({}), true); assert.equal(guards.validWrapper({ values: null }), false);
  const directory = mkdtempSync(join(tmpdir(), "deck-array-compiler-"));
  try {
    writeFileSync(join(directory, "contracts.zig"), output.zig);
    writeFileSync(join(directory, "probe.zig"), `const std = @import("std"); const c = @import("contracts.zig");
      test "bounded array and optional field projections" {
        const a = std.testing.allocator;
        for ([_][]const u8{"[1]", "[null,2,-2]"}) |encoded| {
          const parsed = try c.parseBoundedArray(a, encoded); defer parsed.deinit();
          const bytes = try std.json.Stringify.valueAlloc(a, parsed.value, .{}); defer a.free(bytes);
          const again = try c.parseBoundedArray(a, bytes); defer again.deinit();
        }
        for ([_][]const u8{"[]", "[1,2,1,2]", "[3]", "[1.5]", "[\\\"1\\\"]"}) |encoded| {
          try std.testing.expectError(error.InvalidContract, c.parseBoundedArray(a, encoded));
        }
        for ([_][]const u8{"{\\\"kind\\\":\\\"pending\\\"}", "{\\\"kind\\\":\\\"pending\\\",\\\"values\\\":[1,null]}", "{\\\"kind\\\":\\\"done\\\"}"}) |encoded| {
          const variant = try c.parseVariant(a, encoded); defer variant.deinit();
          const rendered = try std.json.Stringify.valueAlloc(a, variant.value, .{}); defer a.free(rendered);
          try std.testing.expectEqualStrings(encoded, rendered);
          const roundtrip = try c.parseVariant(a, rendered); defer roundtrip.deinit();
        }
        const parsed = try c.parseWrapper(a, "{}"); defer parsed.deinit();
        const bytes = try std.json.Stringify.valueAlloc(a, parsed.value, .{}); defer a.free(bytes);
        try std.testing.expectEqualStrings("{\\\"legacy\\\":null}", bytes);
        const again = try c.parseWrapper(a, bytes); defer again.deinit();
        try std.testing.expectError(error.InvalidContract, c.parseWrapper(a, "{\\\"values\\\":null}"));
      }`);
    execFileSync("zig", ["test", "probe.zig"], { cwd: directory, stdio: "pipe", timeout: 60_000 });
  } finally { rmSync(directory, { recursive: true, force: true }); }
});

test("pattern subset is anchored, bounded and unambiguous in both languages", () => {
  assert.deepEqual(patternTokens("^[a-c]{2}x[0-9]{0,2}$(?![\\s\\S])"), [
    { chars: "abc", min: 2, max: 2 }, { chars: "x", min: 1, max: 1 }, { chars: "0123456789", min: 0, max: 2 },
  ]);
  for (const pattern of ["uuid", "^x$", "^.*$(?![\\s\\S])", "^[a-z]{0,2}x$(?![\\s\\S])", "^[^x]$(?![\\s\\S])", "^x{4097}$(?![\\s\\S])", "^[z-a]$(?![\\s\\S])"]) assert.throws(() => patternTokens(pattern));
});

test("bounded string unions preserve nonnullable aliases and canonical child-name guards in TS and Zig", async () => {
  const probe = { $schema: schema.$schema, $id: "https://deck.invalid/string-union", $ref: "#/$defs/AgentName", $defs: {
    AgentName: schema.$defs.AgentName,
    Wrapper: { type: "object", properties: { name: { $ref: "#/$defs/AgentName" } }, required: [], additionalProperties: false },
  } };
  const output = compileSchema(probe);
  const javascript = ts.transpileModule(output.ts, { compilerOptions: { module: ts.ModuleKind.ESNext } }).outputText;
  const guards = await import(`data:text/javascript;base64,${Buffer.from(javascript).toString("base64")}`);
  const good = ["wintermute", "parent-initials-v1", "HU001", "DS010", "WW099", "AB100", "XX1000", "AZ" + "9".repeat(62)];
  const bad = [null, "Wintermute", "HU000", "HU01", "HU0001", "DS0a1", "hu 001", "AB100\n", "AA" + "9".repeat(63)];
  for (const value of good) assert.equal(guards.validAgentName(value), true, value);
  for (const value of bad) assert.equal(guards.validAgentName(value), false, String(value));
  assert.equal(guards.validWrapper({}), true); assert.equal(guards.validWrapper({ name: null }), false);
  const directory = mkdtempSync(join(tmpdir(), "deck-string-union-"));
  try {
    writeFileSync(join(directory, "contracts.zig"), output.zig);
    const literals = values => values.map(value => JSON.stringify(JSON.stringify(value))).join(", ");
    writeFileSync(join(directory, "probe.zig"), `const std = @import("std"); const c = @import("contracts.zig");
      test "canonical child names and optional nonnullable strings" {
        const a = std.testing.allocator;
        for ([_][]const u8{${literals(good)}}) |encoded| {
          const parsed = try c.parseAgentName(a, encoded); defer parsed.deinit();
        }
        for ([_][]const u8{${literals(bad)}}) |encoded| {
          try std.testing.expectError(error.InvalidContract, c.parseAgentName(a, encoded));
        }
        const parsed = try c.parseWrapper(a, "{}"); defer parsed.deinit();
        const encoded = try std.json.Stringify.valueAlloc(a, parsed.value, .{}); defer a.free(encoded);
        try std.testing.expectEqualStrings("{}", encoded);
        try std.testing.expectError(error.InvalidContract, c.parseWrapper(a, "{\\\"name\\\":null}"));
      }`);
    execFileSync("zig", ["test", "probe.zig"], { cwd: directory, stdio: "pipe", timeout: 60_000 });
  } finally { rmSync(directory, { recursive: true, force: true }); }
});

test("safe-integer strings stop at 2^53-1 identically in TS and Zig", async () => {
  const probe = { $schema: schema.$schema, $id: "https://deck.invalid/safe-integer", $ref: "#/$defs/PiId", $defs: {
    ChatId: schema.$defs.ChatId, PiId: schema.$defs.PiId, Digits: { type: "string", format: "safe-integer" },
  } };
  const output = compileSchema(probe);
  const javascript = ts.transpileModule(output.ts, { compilerOptions: { module: ts.ModuleKind.ESNext } }).outputText;
  const guards = await import(`data:text/javascript;base64,${Buffer.from(javascript).toString("base64")}`);
  const cases = {
    PiId: { good: ["1", "10", "9007199254740990", "9007199254740991"], bad: ["0", "01", "9007199254740992", "9007199254740993", "9999999999999999", "18446744073709551616", "-1", "1e3", " 1", "", 1, null] },
    Digits: { good: ["0", "007", "9007199254740991", "0009007199254740991"], bad: ["9007199254740992", "+1", "-1", "1_000", "1.0", "１", ""] },
  };
  for (const [name, { good, bad }] of Object.entries(cases)) {
    for (const value of good) assert.equal(guards[`valid${name}`](value), true, `${name} ${value}`);
    for (const value of bad) assert.equal(guards[`valid${name}`](value), false, `${name} ${value}`);
  }
  for (const mutation of [(s) => { s.$defs.Digits.format = "int64"; }, (s) => { s.$defs.Digits = { type: "integer", minimum: 0, maximum: 1, format: "safe-integer" }; }]) {
    const copy = structuredClone(probe); mutation(copy); assert.throws(() => compileSchema(copy), /^Error: Contract schema:/);
  }
  const directory = mkdtempSync(join(tmpdir(), "deck-safe-integer-"));
  try {
    writeFileSync(join(directory, "contracts.zig"), output.zig);
    const literals = (values) => values.map((value) => JSON.stringify(JSON.stringify(value))).join(", ");
    writeFileSync(join(directory, "probe.zig"), `const std = @import("std"); const c = @import("contracts.zig");
      test "safe-integer bound" {
        const a = std.testing.allocator;
        for ([_][]const u8{${literals(cases.PiId.good)}}) |encoded| { const parsed = try c.parsePiId(a, encoded); defer parsed.deinit(); }
        for ([_][]const u8{${literals(cases.PiId.bad)}}) |encoded| try std.testing.expectError(error.InvalidContract, c.parsePiId(a, encoded));
        for ([_][]const u8{${literals(cases.Digits.good)}}) |encoded| { const parsed = try c.parseDigits(a, encoded); defer parsed.deinit(); }
        for ([_][]const u8{${literals(cases.Digits.bad)}}) |encoded| try std.testing.expectError(error.InvalidContract, c.parseDigits(a, encoded));
      }`);
    execFileSync("zig", ["test", "probe.zig"], { cwd: directory, stdio: "pipe", timeout: 60_000 });
  } finally { rmSync(directory, { recursive: true, force: true }); }
});

test("the command table generates the command and subagent-read enums and typed rows", async () => {
  const names = Object.keys(schema.commands);
  const output = compileSchema(schema);
  assert.match(output.ts, new RegExp(`export type HubCommand = ${names.map((name) => `"${name}"`).join(" \\| ")};`));
  assert.match(output.ts, new RegExp(`export type SubagentViewOperation = ${names.filter((name) => schema.commands[name].subagent).map((name) => `"${name}"`).join(" \\| ")};`));
  const probe = {
    $schema: schema.$schema, $id: "https://deck.invalid/command-table", $ref: "#/$defs/RequestEnvelope",
    commands: {
      read: { args: { $ref: "#/$defs/ReadArgs" }, result: { $ref: "#/$defs/Ack" }, failure: "read", hub: "optional", task: "any", attachment: true, subagent: true, scope: "chatId" },
      spawn: { args: { $ref: "#/$defs/SpawnArgs" }, result: { $ref: "#/$defs/Ack" }, failure: "saved", hub: "required", task: "started", attachment: false, subagent: false, scope: "parentChatId" },
      reset: { args: { $ref: "#/$defs/Empty" }, result: { $ref: "#/$defs/Ack" }, failure: "explicit", hub: "required", task: "never", attachment: false, subagent: false },
    },
    $defs: {
      RequestEnvelope: { type: "object", properties: { version: { const: 1 }, id: { type: "string", minLength: 1, maxLength: 8 }, hubId: { type: "string", minLength: 1, maxLength: 8 }, command: { $ref: "#/$defs/HubCommand" }, args: {} }, required: ["version", "id", "command", "args"], additionalProperties: false },
      ReadArgs: { type: "object", properties: { chatId: { type: "string", maxLength: 8 } }, required: [], additionalProperties: false },
      SpawnArgs: { type: "object", properties: { parentChatId: { type: "string", maxLength: 8 } }, required: ["parentChatId"], additionalProperties: false },
      Empty: { type: "object", properties: {}, required: [], additionalProperties: false },
      Ack: { type: "object", properties: { ok: { const: true } }, required: ["ok"], additionalProperties: false },
    },
  };
  const compiled = compileSchema(probe);
  const javascript = ts.transpileModule(compiled.ts, { compilerOptions: { module: ts.ModuleKind.ESNext } }).outputText;
  const generated = await import(`data:text/javascript;base64,${Buffer.from(javascript).toString("base64")}`);
  assert.deepEqual(Object.keys(generated.commands), ["read", "spawn", "reset"]);
  assert.equal(generated.validHubCommand("spawn"), true); assert.equal(generated.validHubCommand("future"), false);
  assert.equal(generated.validSubagentViewOperation("read"), true); assert.equal(generated.validSubagentViewOperation("spawn"), false);
  assert.equal(generated.commands.spawn.args({ parentChatId: "1" }), true); assert.equal(generated.commands.spawn.args({ chatId: "1" }), false);
  assert.equal(generated.commands.reset.result({ ok: true }), true);
  assert.deepEqual([generated.commands.read.scope({ chatId: "4" }), generated.commands.spawn.scope({ parentChatId: "5" }), generated.commands.reset.scope], ["4", "5", undefined]);
  assert.deepEqual(Object.fromEntries(Object.entries(generated.commands.spawn).filter(([, value]) => typeof value !== "function")), { failure: "saved", hub: "required", task: "started", attachment: false, subagent: false });
  const request = (command, args, extra = {}) => ({ version: 1, id: "r", command, args, ...extra });
  for (const value of [request("read", {}), request("read", { chatId: "1" }, { hubId: "h" }), request("spawn", { parentChatId: "1" }, { hubId: "h" })]) assert.equal(generated.validHubRequest(value), true, JSON.stringify(value));
  for (const value of [request("spawn", { parentChatId: "1" }), request("read", { parentChatId: "1" }), request("future", {}), { version: 1, id: "r", command: "read" }, request("read", {}, { extra: 1 })]) assert.equal(generated.validHubRequest(value), false, JSON.stringify(value));
  const directory = mkdtempSync(join(tmpdir(), "deck-command-table-"));
  try {
    writeFileSync(join(directory, "contracts.zig"), compiled.zig);
    writeFileSync(join(directory, "probe.zig"), `const std = @import("std"); const c = @import("contracts.zig");
      fn parse(arena: std.mem.Allocator, text: []const u8) !c.ParsedRequest {
        return c.parseHubRequest(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}));
      }
      test "typed hub requests and table rows" {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
        const spawn = try parse(a, "{\\"version\\":1,\\"id\\":\\"r\\",\\"hubId\\":\\"h\\",\\"command\\":\\"spawn\\",\\"args\\":{\\"parentChatId\\":\\"7\\"}}");
        try std.testing.expectEqualStrings("7", spawn.request.spawn.parentChatId);
        try std.testing.expectEqualStrings("h", spawn.hubId.?);
        const read = try parse(a, "{\\"version\\":1,\\"id\\":\\"r\\",\\"command\\":\\"read\\",\\"args\\":{}}");
        try std.testing.expect(read.request == .read and read.request.read.chatId == null and read.hubId == null);
        for ([_][]const u8{
          "{\\"version\\":1,\\"id\\":\\"r\\",\\"command\\":\\"spawn\\",\\"args\\":{\\"parentChatId\\":\\"7\\"}}",
          "{\\"version\\":1,\\"id\\":\\"r\\",\\"command\\":\\"read\\",\\"args\\":{\\"parentChatId\\":\\"7\\"}}",
          "{\\"version\\":1,\\"id\\":\\"r\\",\\"command\\":\\"future\\",\\"args\\":{}}",
          "{\\"version\\":1,\\"id\\":\\"r\\",\\"command\\":\\"read\\"}",
        }) |text| try std.testing.expectError(error.InvalidContract, parse(a, text));
        try std.testing.expect(c.command_info.get(.spawn).hub == .required and c.command_info.get(.spawn).scope.? == .parentChatId and c.command_info.get(.reset).scope == null);
        try std.testing.expect(c.CommandArgs(.reset) == c.Empty and c.CommandResult(.spawn) == c.Ack);
        try std.testing.expect(c.validCommandResult(.reset, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\\"ok\\":true}", .{})));
      }`);
    execFileSync("zig", ["test", "probe.zig"], { cwd: directory, stdio: "pipe", timeout: 60_000 });
  } finally { rmSync(directory, { recursive: true, force: true }); }
  const mutations = [
    (s) => { s.$defs.HubCommand = { enum: ["read"] }; },
    (s) => { s.$defs.SubagentViewOperation = { enum: ["read"] }; },
    (s) => { s.commands.read.priority = 1; },
    (s) => { s.commands.read.failure = "retry"; },
    (s) => { s.commands.read.hub = "maybe"; },
    (s) => { s.commands.read.task = "sometimes"; },
    (s) => { s.commands.read.attachment = "yes"; },
    (s) => { delete s.commands.read.subagent; },
    (s) => { s.commands.read.args = { $ref: "#/$defs/Missing" }; },
    (s) => { s.commands.read.result = { type: "object", properties: {}, required: [], additionalProperties: false }; },
    (s) => { s.commands.read.args = { $ref: "#/$defs/Ack" }; s.commands.read.scope = "ok"; },
    (s) => { s.commands.spawn.scope = "chatId"; },
    (s) => { delete s.commands.read.scope; },
    (s) => { s.commands.reset.scope = "chatId"; },
    (s) => { s.commands.Reset = s.commands.reset; delete s.commands.reset; },
    (s) => { for (const row of Object.values(s.commands)) row.subagent = false; },
    (s) => { s.$defs.RequestEnvelope.properties.command = { type: "string" }; },
    (s) => { s.$defs.RequestEnvelope.properties.args = { type: "object", properties: {}, required: [], additionalProperties: true }; },
  ];
  for (const mutation of mutations) {
    const copy = structuredClone(probe); mutation(copy);
    assert.throws(() => compileSchema(copy), /^Error: Contract schema:/, mutation.toString());
  }
});

test("a string union may name a string enum or constant by reference, identically in TS and Zig", async () => {
  const probe = { $schema: schema.$schema, $id: "https://deck.invalid/string-union", $ref: "#/$defs/Observed", $defs: {
    State: { enum: ["pending", "allocated"] },
    Observed: { anyOf: [{ $ref: "#/$defs/State" }, { const: "unknown" }] },
  } };
  const output = compileSchema(probe);
  assert.match(output.ts, /export type Observed = State \| "unknown";/);
  const javascript = ts.transpileModule(output.ts, { compilerOptions: { module: ts.ModuleKind.ESNext } }).outputText;
  const guards = await import(`data:text/javascript;base64,${Buffer.from(javascript).toString("base64")}`);
  const good = ["pending", "allocated", "unknown"], bad = ["", "Unknown", "aborted", 1, null];
  for (const value of good) assert.equal(guards.validObserved(value), true, String(value));
  for (const value of bad) assert.equal(guards.validObserved(value), false, String(value));
  for (const mutation of [(s) => { s.$defs.State = { enum: ["a"] }; s.$defs.Observed.anyOf[1] = { const: 1 }; }, (s) => { s.$defs.Observed.anyOf[0] = { type: "integer", minimum: 0, maximum: 1 }; }]) {
    const copy = structuredClone(probe); mutation(copy); assert.throws(() => compileSchema(copy), /^Error: Contract schema:/);
  }
  const directory = mkdtempSync(join(tmpdir(), "deck-string-union-"));
  try {
    writeFileSync(join(directory, "contracts.zig"), output.zig);
    const literals = (values) => values.map((value) => JSON.stringify(JSON.stringify(value))).join(", ");
    writeFileSync(join(directory, "probe.zig"), `const std = @import("std"); const c = @import("contracts.zig");
      test "string union" {
        const a = std.testing.allocator;
        for ([_][]const u8{${literals(good)}}) |encoded| { const parsed = try c.parseObserved(a, encoded); defer parsed.deinit(); }
        for ([_][]const u8{${literals(bad)}}) |encoded| try std.testing.expectError(error.InvalidContract, c.parseObserved(a, encoded));
      }`);
    execFileSync("zig", ["test", "probe.zig"], { cwd: directory, stdio: "pipe", timeout: 60_000 });
  } finally { rmSync(directory, { recursive: true, force: true }); }
});
