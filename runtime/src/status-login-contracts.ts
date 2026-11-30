import * as wire from "./generated/contracts.js";

export function validLoginSnapshot(value: unknown): value is wire.LoginSnapshot {
  if (!wire.validLoginSnapshot(value)) return false;
  if ("id" in value && value.id.length > 200_000) return false;
  if (value.status === "pending" && value.prompt) {
    if (value.prompt.id.length > 200_000) return false;
    if (value.prompt.type === "select" && (new Set(value.prompt.options.map((option) => option.id)).size !== value.prompt.options.length || value.prompt.options.some((option) => option.id.length > 200_000))) return false;
  }
  return true;
}
