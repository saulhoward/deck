// Registration and relay frame claims. Rex authenticates the forwarded tunnel;
// native enrollment pins the registration before any link is served.
import { isAbsolute } from "node:path";
import { validRexWorkerRegistration, type RexWorkerRegistration } from "./generated/contracts.js";
export function validRexRegistration(value: unknown): value is RexWorkerRegistration {
  return validRexWorkerRegistration(value) && validRexClient(value.rexClient) && /^files,bash,rex(,mcp)?,launcher$/.test(value.capabilities.join(",")) &&
    ((value.upgradeId === undefined) === (value.upgradeHash === undefined)) && (value.previousClients ?? []).every(client => validRexClient(client) && client.socket === value.rexClient.socket && client.executable !== value.rexClient.executable) &&
    new Set((value.previousClients ?? []).map(client => client.executable)).size === (value.previousClients ?? []).length;
}
export function sameRexRegistration(left: RexWorkerRegistration, right: RexWorkerRegistration): boolean {
  return left.machineId === right.machineId && left.implementation === right.implementation && left.capabilities.join(",") === right.capabilities.join(",") && left.rexClient.executable === right.rexClient.executable && left.rexClient.socket === right.rexClient.socket && left.upgradeId === right.upgradeId && left.upgradeHash === right.upgradeHash && JSON.stringify(left.previousClients ?? []) === JSON.stringify(right.previousClients ?? []);
}
import { validTaskRelayFrame, type TaskRelayFrame, validWorkerRexClient, type WorkerRexClient } from "./generated/contracts.js";
export function validRexClient(value: unknown): value is WorkerRexClient {
  return validWorkerRexClient(value) && [value.executable, value.socket].every(s => isAbsolute(s) && !/[\0\r\n]/.test(s)) && Buffer.byteLength(value.executable) <= 4096 && Buffer.byteLength(value.socket) <= 100;
}
export function validWorkerFrame(value: unknown): value is TaskRelayFrame {
  return validTaskRelayFrame(value) && (value.scope !== undefined) !== (value.launcher !== undefined);
}
