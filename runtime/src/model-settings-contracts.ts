import * as wire from "./generated/contracts.js";

export const thinkingLevels: readonly wire.ThinkingLevel[] = ["off", "minimal", "low", "medium", "high", "xhigh", "max"];
export function sameSelection(a: wire.ModelSelection, b: wire.ModelSelection): boolean {
  return a.provider === b.provider && a.modelId === b.modelId && a.thinkingLevel === b.thinkingLevel;
}
export function validModelSettingsSnapshot(value: unknown): value is wire.ModelSettingsSnapshot {
  if (!wire.validModelSettingsSnapshot(value) || !wire.validPiId(value.chatId)) return false;
  const ids = new Set<string>();
  return value.models.every((m) => {
    const id = JSON.stringify([m.provider, m.modelId]);
    if (ids.has(id) || !m.thinkingLevels.includes(m.defaultThinkingLevel)) return false;
    ids.add(id);
    return m.thinkingLevels.every((level, i) => i === 0 || thinkingLevels.indexOf(level) > thinkingLevels.indexOf(m.thinkingLevels[i - 1]!));
  });
}
