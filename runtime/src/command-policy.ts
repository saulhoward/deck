import { commands, type FailureClass, type FailurePolicy, type FailureSource, type HubCommand } from "./generated/contracts.js";

// Guidance only. Neither a named remote error nor an HTTP/network failure proves
// rollback. Reads can be repeated; mutations require the indicated explicit act.
// The command's failure class in the table picks the row.
const actions: { readonly [C in FailureClass]: (code: string, remote: boolean) => FailurePolicy["action"] } = {
  read: () => "retry_read",
  read_paged: (code, remote) => remote && code === "too_large" ? "reduce_page" : "retry_read",
  saved: (code, remote) => remote && ["conflict", "invalid", "settings_changed"].includes(code) ? "review_saved" : "retry_saved",
  terminal: () => "inspect_terminal",
  login: () => "observe_login",
  login_answer: (code, remote) => remote && code === "conflict" ? "poll_login" : "observe_login",
  explicit: () => "explicit_action",
};
export function failurePolicy(command: HubCommand, code = "", source: FailureSource = "transport"): FailurePolicy {
  if (source === "local") return { outcome: "not_sent", action: "fix_request", preserveDrafts: true, automaticMutationRetry: false };
  const failure = commands[command].failure;
  return { outcome: failure === "read" || failure === "read_paged" ? "read_only" : "unconfirmed", action: actions[failure](code, source === "remote"), preserveDrafts: true, automaticMutationRetry: false };
}
