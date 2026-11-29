import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { ModelSettingsSnapshot } from "./generated/contracts.js";
export async function clientEnv() {
  const directory = await mkdtemp(join(tmpdir(), "deck-client-state-"));
  return { env: { ...process.env, DECK_CLIENT_STATE_DIRECTORY: directory }, close: () => rm(directory, { recursive: true, force: true }) };
}
export function modelSettings(hubId: string, chatId: string): ModelSettingsSnapshot {
  return { hubId, chatId, selection: { provider: "mock", modelId: "echo", thinkingLevel: "medium" }, defaultModel: { provider: "mock", modelId: "echo" },
    models: [{ provider: "mock", modelId: "echo", name: "echo", thinkingLevels: ["off", "medium", "high"], defaultThinkingLevel: "medium" }] };
}
