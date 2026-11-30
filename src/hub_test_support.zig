//! The hub's half of the shared reply fixtures. A reply the TypeScript client
//! accepts answers a request the hub parses, and the hub forwards it. Whether
//! the result echoes its request is the client's check, not the hub's.
const std = @import("std");
const contracts = @import("generated/contracts.zig");
const hub = @import("hub.zig");
const semantics = @import("command_semantics.zig");
const V = std.json.Value;

pub fn relayed(request: V, reply: V) bool {
    if (!semantics.validRequest(request)) return false;
    const command = std.meta.stringToEnum(contracts.HubCommand, request.object.get("command").?.string).?;
    return hub.forwardable(request.object.get("id").?.string, command, reply);
}

// Mirrors fixtureRequest in runtime/src/hub-request.test.support.ts.
pub fn relayedResult(a: std.mem.Allocator, command: []const u8, args: ?V, hub_id: ?V, result: V) !bool {
    var request: V = .{ .object = .empty };
    try request.object.put(a, "version", .{ .integer = 1 });
    try request.object.put(a, "id", .{ .string = "test" });
    try request.object.put(a, "command", .{ .string = command });
    const present = args orelse .null;
    try request.object.put(a, "args", if (present == .null) .{ .object = .empty } else present);
    if (hub_id) |id| try request.object.put(a, "hubId", id);
    var reply: V = .{ .object = .empty };
    try reply.object.put(a, "version", .{ .integer = 1 });
    try reply.object.put(a, "id", .{ .string = "test" });
    try reply.object.put(a, "ok", .{ .bool = true });
    try reply.object.put(a, "result", result);
    return relayed(request, reply);
}

// A fixture the client accepts must be relayed. A rejected one may still be
// relayed: the hub does not check correlation.
pub fn expectRelayedWhenAccepted(name: []const u8, accepted: bool, actual: bool) !void {
    if (accepted and !actual) {
        std.debug.print("hub fences a reply the client accepts: {s}\n", .{name});
        return error.AcceptedReplyFenced;
    }
}
