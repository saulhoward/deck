import * as wire from "./generated/contracts.js";
import { validCatalog } from "./mcp-contracts.js";
import type { ReplyContext } from "./mutation-contracts.js";
import { validArgs } from "./command-semantics.js";
const unique = (profiles: wire.McpGrant[]) => new Set(profiles.map(g=>`${g.machineId}/${g.profileId}`)).size===profiles.length;
export function validMcpReply(request: ReplyContext,result: unknown): boolean {
  if(request.command==="mcp_catalog") return validCatalog(result) && Buffer.byteLength(JSON.stringify(result))<=256*1024;
  if(request.command!=="tool_profiles" && request.command!=="set_tool_profiles") return true;
  if(!validArgs(request.command,request.args) || !wire.validMcpGrantSnapshot(result) || !wire.validPiId(result.chatId) || !unique(result.profiles)) return false;
  const args=request.args as wire.McpGrantArgs;
  if(result.chatId!==args.chatId) return false;
  return request.command!=="set_tool_profiles" || (result.revision===args.expectedRevision || result.revision===args.expectedRevision+1) && result.profiles.length===args.profiles.length && result.profiles.every((g,i)=>g.machineId===args.profiles[i]!.machineId && g.profileId===args.profiles[i]!.profileId && g.revision===args.profiles[i]!.revision);
}
