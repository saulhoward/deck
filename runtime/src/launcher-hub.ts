// Narrow hub-side launcher authority, distinct from allocation-bound task RPC.
// The route is trusted native configuration; nothing in the body can select a
// machine, client executable, MCP grant or general hub command. Adoption names a
// target only to match an existing native-owned bootstrap record; it cannot
// select an arbitrary process or create a replacement terminal.
import type { ConversationId } from "@earendil-works/pi-durable";
import { DeckError } from "./deck-error.js";
import type { DeckRuntime } from "./deck.js";
import { briefFields } from "./task-brief.js";
import { agentNameFields } from "./agent-names.js";
import { prefixUnits } from "./view-text.js";
import { attachedRequest } from "./attachment-contracts.js";
import { dispatch } from "./ipc.js";
import { responseFrame } from "./responses.js";
import { validWorkerFrame } from "./remote-contracts.js";
import { validLaunchRequest, validLaunchResponse, launcherBodyLimit } from "./launcher-contracts.js";
import { type LauncherRequest, type LauncherList, type TaskRelayFrame, type ResponseEnvelope, validPiId } from "./generated/contracts.js";
export async function launcherResponse(runtime: DeckRuntime, machineId: string, approved: boolean, frame: TaskRelayFrame): Promise<string> {
  if (!validWorkerFrame(frame) || !frame.launcher || frame.scope || Buffer.byteLength(frame.body)>launcherBodyLimit) throw new Error("Invalid launcher envelope");
  const raw: unknown=JSON.parse(frame.body);
  if (!validLaunchRequest(raw)) throw new Error("Invalid launcher request");
  const request: LauncherRequest=raw;
  const refused=()=>{throw new DeckError("conflict","Launcher scope unavailable; earlier requests may have applied");};
  const task=async(id:string)=>{
    if(!validPiId(id) || id===String(runtime.main.id)) return refused();
    return await runtime.machineTask(Number(id) as ConversationId,machineId) ?? refused();
  };
  const guard=async()=>{
    if(!approved || frame.launcher?.hubId!==runtime.hubId)refused();
    if(request.command==="launch_open" || request.command==="launch_inspect" || request.command==="launch_adopt" || request.command==="launch_task") {
      try{await task(request.args.chatId);}catch{refused();}
    }
  };
  const identity={hubId:runtime.hubId,machineId};
  let response:ResponseEnvelope;
  try {
    const result=await runtime.guardedCommand(guard,async()=>{
      switch(request.command){
        case "launch_task": {
          const inner = attachedRequest(request.args.body, request.args.chatId, runtime.hubId);
          if (!inner) return refused();
          // The outer canonical guard is also rechecked at serialized mutation
          // admission and before releasing results. No Rex allocation is changed.
          let reply: ResponseEnvelope;
          try { reply = { version: 1, id: inner.id, ok: true, result: await dispatch(inner, { runtime, caller: { kind: "attachment", chatId: request.args.chatId } }) }; }
          catch (error) { reply = { version: 1, id: inner.id, ok: false, error: { code: error instanceof DeckError ? error.code : "runtime_failed", message: error instanceof DeckError ? error.message : "Attached task command failed; outcome unconfirmed" } }; }
          return { ...identity, chatId: request.args.chatId, body: responseFrame(reply, inner).subarray(4).toString("utf8") };
        }
        case "launch_list": {
          const page=await runtime.machineTasks(machineId,request.args.after);
          const items:LauncherList["items"]=page.items.map(({chatId,binding})=>({...agentNameFields(binding),chatId,title:prefixUnits(binding.title,200)||"Untitled task",cwd:binding.cwd,...(binding.managedParentChatId ? {managedParentChatId:binding.managedParentChatId}: {})}));
          return {...identity,items,...(page.next?{next:page.next}:{})};
        }
        case "launch_create": {
          const a=request.args,brief=briefFields(a);
          // Separate namespace from all historical hub/model task creation IDs.
          const created=await runtime.createTask(a.title,{machineId,cwd:a.cwd},`launcher:${machineId}:${a.requestId}`,undefined,brief);
          const chatId=String(created.id),saved=await task(chatId);
          if(saved.title!==a.title || saved.cwd!==a.cwd || JSON.stringify(briefFields(saved.brief??{}))!==JSON.stringify(brief))refused();
          return {...identity,...agentNameFields(saved),requestId:a.requestId,chatId,title:a.title,cwd:a.cwd,brief};
        }
        case "launch_adopt":
          return { ...identity, ack: await runtime.adoptTerminal(request.args) };
        case "launch_open":
          // Approved remote clients always use the worker Unix socket. The port
          // remains a stable legacy plan field, not an exposed remote HTTP route.
          return {...identity,ack:await runtime.openTerminal({...request.args,port:52800})};
        case "launch_inspect":
          return {...identity,status:await runtime.terminalStatus(request.args.chatId),inspection:await runtime.inspectTerminal(request.args.chatId)};
      }
    });
    response={version:1,id:request.id,ok:true,result};
    if(!validLaunchResponse(response,request,runtime.hubId,machineId))throw new DeckError("too_large","Launcher response unavailable or exceeds bounds; outcome unconfirmed");
  }catch(error){response={version:1,id:request.id,ok:false,error:{code:error instanceof DeckError?error.code:"runtime_failed",message:error instanceof DeckError?error.message:"Launcher command failed; outcome unconfirmed"}};}
  return JSON.stringify(response);
}
