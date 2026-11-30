// Auth-only native entry logic. No Harness, generation, model call or op lookup.
import { join } from "node:path";
import { FileCredentials } from "./credentials.js";
import { oauthLogin } from "./providers.js";
import { loginClient, type LoginCommand } from "./login-client.js";
import { hubCommand } from "./hub-client.js";
import type { CommandArgs, CommandResult } from "./generated/contracts.js";
import { verifyWriterLock } from "./writer-lock.js";

const defaults = { command: hubCommand, client: loginClient, makeLogin: oauthLogin };
export async function runLogin(args: string[], dependencies: typeof defaults = defaults) {
  const [mode, directory, machineId, descriptor, rawPort] = args;
  if (!directory || !machineId || !/^[a-f0-9]{32}$/.test(machineId) || (mode !== "offline" && mode !== "online")) throw new Error("Invalid login launch");
  process.env.PI_OAUTH_CALLBACK_HOST = "127.0.0.1";
  if (mode === "online") {
    const port = Number(rawPort);
    const status = await dependencies.command(port, "status", {});
    if (status.machineId !== machineId) throw new Error("Wrong or incompatible hub; no login requested");
    process.stderr.write("deck: authenticating through the running hub; an existing API-key selection remains active until restart\n");
    await dependencies.client((name, args) => dependencies.command(port, name, args, status.hubId));
    return;
  }
  if (!verifyWriterLock(directory, Number(descriptor))) throw new Error("Offline login requires native writer lock");
  const login = dependencies.makeLogin(new FileCredentials(join(directory, "auth.json")), machineId);
  try {
    process.stderr.write("deck: offline ChatGPT OAuth login; no agent work is started\n");
    const offline: { [K in LoginCommand]: (args: CommandArgs[K]) => Promise<CommandResult[K]> } = {
      login_start: async args => login.start(args.requestId),
      login_status: async () => login.snapshot(),
      login_reply: async args => login.answer(args.loginId, args.promptId, args.answer),
      login_cancel: args => login.cancel(args.loginId),
    };
    await dependencies.client((name, args) => offline[name](args));
  } finally { await login.close(); }
  // Native inherited descriptor stays open until this process exits.
}
