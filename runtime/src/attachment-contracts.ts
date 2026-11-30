// Explicit launcher-owned task attachment, never an impersonated Rex block.
import { parseRequest, permitted } from "./command-semantics.js";
import { validPiId, type HubRequest } from "./generated/contracts.js";
export function attachedRequest(body: string, chatId: string, hubId?: string): HubRequest | undefined {
  try {
    if (!validPiId(chatId) || Buffer.byteLength(body) > 128 * 1024) return;
    const request = parseRequest(JSON.parse(body));
    if (!request || !permitted(request, { kind: "attachment", chatId }) || !request.hubId || (hubId !== undefined && request.hubId !== hubId)) return;
    return request;
  } catch { return; }
}

