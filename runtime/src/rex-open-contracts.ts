import * as wire from "./generated/contracts.js";
import { rexSocketPath } from "./rex-endpoint.js";

export function validBootstrapClaim(value: unknown): value is wire.RexBootstrapClaim {
  return wire.validRexBootstrapClaim(value) && value.root.startsWith("/") && !value.root.includes("\0") && Buffer.byteLength(value.root) <= 4096;
}
export function validInspectionQuery(value: unknown): value is wire.RexInspectionQuery {
  return wire.validRexInspectionQuery(value) && (value.bootstrap === undefined || (value.bootstrap.kind === "here" && validBootstrapClaim(value.bootstrap) && value.bootstrap.blockId === value.scope.blockId));
}
export function validTargetOptions(value: unknown): value is wire.RexTargetOptions {
  return wire.validRexTargetOptions(value) && (value.executable === undefined || (value.executable.startsWith("/") && !value.executable.includes("\0") && Buffer.byteLength(value.executable) <= 4096)) && (value.server === undefined || rexSocketPath(value.server) !== undefined);
}
export function validResolvedTarget(value: unknown): value is wire.RexOpenTarget {
  return wire.validRexOpenTarget(value) && validTargetOptions(value);
}
