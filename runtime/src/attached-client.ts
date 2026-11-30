// Client-only current-terminal attachment over the approved worker launcher.
// No terminal allocation, startup registration, new task, or effect retry.
import { randomUUID } from "node:crypto";
import { launcherCommand, type LauncherTarget } from "./launcher-client.js";
import { attachedRequest } from "./attachment-contracts.js";
import { NotSent, type Send } from "./hub-client.js";
import { validLauncherTaskReply } from "./generated/contracts.js";
export function attachedSend(target: LauncherTarget, chatId: string): Send {
  return async (body, signal) => {
    if (!attachedRequest(body, chatId, target.hubId)) throw new NotSent("Invalid attached task request; not sent");
    const result = await launcherCommand(target, { version: 1, id: randomUUID(), command: "launch_task", args: { chatId, body } }, signal);
    if (!validLauncherTaskReply(result)) throw new Error("Invalid task attachment response; outcome unconfirmed");
    return JSON.parse(result.body);
  };
}
