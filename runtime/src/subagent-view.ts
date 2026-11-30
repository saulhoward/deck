import type { DeckRuntime } from "./deck.js";
import { DeckError } from "./deck-error.js";
import type { SubagentViewArgs, SubagentViewOperation, SubagentViewReply } from "./generated/contracts.js";

// No tx.doc calls: even failed lookup must not initialize metadata/claims. Pi
// ownership is immutable; Deck hints alone are never read authority. Recheck on
// EVERY read request, including polls using a previously resolved child ID.
export async function subagentView(runtime: DeckRuntime, args: SubagentViewArgs, read: (operation: SubagentViewOperation, childId: string) => Promise<unknown>): Promise<SubagentViewReply> {
  const refuse = () => new DeckError("not_found", "No coherent direct subagent with that name/ID for this parent");
  const parent = await runtime.chat(args.chatId);
  const id = args.name === undefined ? args.childId : await runtime.agentNamed(args.name);
  if (id === undefined) throw refuse();
  const child = await runtime.chat(String(id));
  const verify = async () => {
    const owned = await runtime.ownedBy(child.id, parent.id);
    if (!owned) throw refuse();
    const [{ binding: saved, agent }, { binding, agent: parentAgent }] = await Promise.all([runtime.savedChat(child.id), runtime.savedChat(parent.id)]);
    if (!saved || !binding || saved.kind !== "subagent" || saved.parentChatId !== args.chatId || saved.ownerTaskId !== String(owned.taskId) || saved.machineId !== binding.machineId || saved.cwd !== binding.cwd || agent?.cwd !== saved.cwd || parentAgent?.cwd !== binding.cwd) throw refuse();
  };
  const childId = String(child.id);
  await verify();
  const result = await read(args.operation, childId);
  // Suppress even a completed read if the saved binding became incoherent while
  // sampling. Never release private data under a stale child-scope check.
  await verify();
  return { hubId: runtime.hubId, parentChatId: args.chatId, childId, operation: args.operation, ...(args.name === undefined ? {} : { name: args.name }), result };
}
