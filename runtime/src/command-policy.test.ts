import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import { failurePolicy } from "./command-policy.js";
import { parseRequest, validArgs } from "./command-semantics.js";
import { commands, type HubCommand } from "./generated/contracts.js";
import { HubError, responseResult } from "./responses.js";
const load = async (name: string) => JSON.parse(await readFile(new URL(`../../src/${name}.test.json`, import.meta.url), "utf8"));
const policies = await load("command_policy"), args = await load("command_args");
const { bases } = await load("contracts");
const known = (command: string): command is HubCommand => Object.hasOwn(commands, command);
test("client failure policies follow each command's failure class, including unknown codes", () => {
  for (const { command, code, source, outcome, action } of policies) {
    assert.deepEqual(failurePolicy(command, code, source), { outcome, action, preserveDrafts: true, automaticMutationRetry: false });
  }
  for (const command of ["admit", "create_task", "import_instructions", "rex_open", "rex_adopt", "open_managed_child", "stop", "login_start", "login_reply", "login_cancel", "rex_startup"] satisfies HubCommand[]) {
    for (const code of ["invalid", "offline", "busy", "auth_required", "conflict", "too_large", "invalid_response", "runtime_failed", "settings_changed", "future_error"]) {
      const error = new HubError(code, "uncertain", command);
      assert.equal(error.policy.outcome, "unconfirmed"); assert.equal(error.policy.preserveDrafts, true); assert.equal(error.policy.automaticMutationRetry, false);
    }
  }
  // An error reply never reads args; it carries the command's policy.
  assert.throws(() => responseResult({ version: 1, id: "t", ok: false, error: { code: "conflict", message: "uncertain" } }, "t", "rex_adopt", { chatId: "1", requestId: "00000000-0000-4000-8000-000000000001", port: 1, target: { executable: "/rex", server: "/rex.sock", hostId: "00000000-0000-4000-8000-000000000002", instanceId: "00000000-0000-4000-8000-000000000003" }, bootstrap: { id: "00000000-0000-4000-8000-000000000004", root: "/root", blockId: "b" } }, undefined),
    (error: unknown) => error instanceof HubError && error.code === "conflict" && error.policy.action === "inspect_terminal");
});
test("launcher errors outside the command table keep inspect-outcome guidance", () => {
  assert.deepEqual(new HubError("conflict", "uncertain").policy, { outcome: "unconfirmed", action: "inspect_outcome", preserveDrafts: true, automaticMutationRetry: false });
});
test("client command argument fixtures agree with Zig, including legacy UTF-16 budgets", () => {
  for (const fixture of args) {
    const value = structuredClone(fixture.schema ? bases[fixture.schema] : fixture.args);
    if (fixture.repeat) value[fixture.repeat.field] = fixture.repeat.text.repeat(fixture.repeat.count);
    assert.equal(known(fixture.command) && validArgs(fixture.command, value), fixture.valid, fixture.command);
  }
  const request = { version: 1, id: "t", command: "stop", args: { chatId: "1" } };
  assert.equal(parseRequest(request), request);
  assert.ok(parseRequest({ ...request, hubId: "00000000-0000-4000-8000-000000000001" }));
  for (const hubId of [null, {}, "", "hub", "🌍".repeat(101)]) assert.equal(parseRequest({ ...request, hubId }), undefined);
  assert.equal(parseRequest({ ...request, command: "future_command" }), undefined);
});
