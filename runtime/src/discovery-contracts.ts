// Read-only semantic checks, not a conversation/ownership/health catalog.
import { validPiId, type ChatListPage, type ListChatsArgs } from "./generated/contracts.js";
import { validBrief } from "./task-brief.js";
import { validManagedParent } from "./mutation-contracts.js";

export function validDiscoveryPage(value: ChatListPage, request: ListChatsArgs): boolean {
  if (value.items.length > (request.limit ?? 50)) return false;
  let previous = request.after === undefined ? 0 : Number(request.after);
  for (const item of value.items) {
    if (!validPiId(item.chatId) || Number(item.chatId) <= previous) return false;
    previous = Number(item.chatId);
    if (!validManagedParent(item.chatId, item)) return false;
    if (item.brief !== undefined && !validBrief(item.brief)) return false;
    if ((item.parentChatId === undefined) !== (item.ownerTaskId === undefined)) return false;
    if (item.parentChatId !== undefined && (!validPiId(item.parentChatId) || !validPiId(item.ownerTaskId))) return false;
  }
  // next is the last *scanned* ID, not necessarily the last visible metadata row.
  // Sparse/empty filtered pages are valid, but no cursor may go backwards/stall.
  return value.next === undefined || (validPiId(value.next) && Number(value.next) > Number(request.after ?? 0) && Number(value.next) >= previous);
}
