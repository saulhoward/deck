// Test-only: send an unparsed request the way serveIpc receives one. Use the
// typed dispatch for valid requests; this is for inputs that must be refused.
import { DeckError } from "./deck-error.js";
import { parseRequest } from "./command-semantics.js";
import { dispatch, type Session } from "./ipc.js";

export function dispatchRaw(raw: unknown, session: Session): Promise<unknown> {
  const request = parseRequest(raw);
  if (!request) return Promise.reject(new DeckError("invalid", "Invalid arguments or hub identity"));
  return dispatch(request, session);
}
