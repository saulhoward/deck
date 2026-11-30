import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { createServer } from "node:http";
import { fileURLToPath } from "node:url";
import test from "node:test";
const login = fileURLToPath(new URL("./login-main.js", import.meta.url));
const machineId = "a".repeat(32);
const status = { hubId: "00000000-0000-4000-8000-000000000001", machineId, mainChatId: "1", chatId: "1", tools: "offline", toolInventoryStatus: "unavailable" };
async function until(check: () => boolean) { for (let i = 0; i < 600; i++) { if (check()) return; await new Promise((r) => setTimeout(r, 10)); } throw new Error("Login client condition timed out"); }
for (const mode of ["wrong_start", "malformed_status", "wrong_login", "secret", "bad_reply", "lost_reply", "done"]) test(`login client ${mode}: pinned identity, bounded views and no automatic answer retry`, { timeout: 10_000 }, async () => {
  let loginId = "", replies = 0, starts = 0, cancels = 0;
  const server = createServer(async (request, response) => {
    const chunks = []; for await (const chunk of request) chunks.push(chunk);
    const { id, command, args, hubId } = JSON.parse(Buffer.concat(chunks).toString()); let result: unknown;
    if (command === "status") result = status;
    else {
      assert.equal(hubId, status.hubId);
      switch (command) {
        case "login_start": starts++; loginId = args.requestId; result = { status: "pending", id: mode === "wrong_start" ? "other" : loginId, events: [] }; break;
        case "login_status": result = mode === "done" && replies > 0 ? { status: "done", id: loginId, events: [] } : {
          status: "pending", id: mode === "wrong_login" ? "other" : loginId,
          events: mode === "malformed_status" ? [{ type: "progress", message: "PRIVATE", token: "PRIVATE" }] : [{ type: "progress", message: mode === "wrong_login" ? "PRIVATE" : "SIGN_IN_EVENT\u009b" }],
          prompt: { type: mode === "secret" ? "secret" : "manual_code", id: "prompt", message: mode === "secret" ? "PRIVATE_SECRET" : "Code" },
        }; break;
        case "login_reply": replies++; assert.equal(args.answer, "PRIVATE_ANSWER"); assert.equal(args.loginId, loginId); assert.equal(args.promptId, "prompt");
          if (mode === "lost_reply") return response.destroy(); result = mode === "bad_reply" ? { accepted: true, token: "PRIVATE" } : { accepted: true }; break;
        case "login_cancel": cancels++; assert.equal(args.loginId, loginId); result = { cancelled: true }; break;
        default: assert.fail(`Unexpected login command ${command}`);
      }
    }
    response.end(JSON.stringify({ version: 1, id, ok: true, result }));
  });
  server.listen(0, "127.0.0.1"); await once(server, "listening"); const address = server.address(); assert.ok(address && typeof address !== "string");
  const child = spawn(process.execPath, [login, "online", "/unused-state", machineId, "-1", String(address.port)]); const closed = once(child, "close"); let output = "", errors = "";
  child.stdout.on("data", (b) => { output += String(b); }); child.stderr.on("data", (b) => { errors += String(b); });
  try {
    if (["bad_reply", "lost_reply", "done"].includes(mode)) { await until(() => output.includes('"Code"')); child.stdin.write("PRIVATE_ANSWER\n"); }
    assert.equal((await closed)[0], mode === "done" ? 0 : 1, errors); assert.equal(starts, 1);
    assert.equal(replies, ["bad_reply", "lost_reply", "done"].includes(mode) ? 1 : 0);
    assert.equal(cancels, ["done", "wrong_start"].includes(mode) ? 0 : 1);
    if (mode === "done") assert.match(output, /sign-in saved on the hub/); else assert.doesNotMatch(output, /sign-in saved/);
    assert.doesNotMatch(output + errors, /PRIVATE|[\x7f-\x9f]/);
  } finally { if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL"); await closed; server.closeAllConnections(); await new Promise<void>((r) => server.close(() => r())); }
});
