const std = @import("std");
const semantics = @import("command_semantics.zig");
const contracts = @import("generated/contracts.zig");
const V = std.json.Value;
fn field(value: V, key: []const u8) V {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}
fn equal(a: V, b: V) bool {
    return a == .string and b == .string and std.mem.eql(u8, a.string, b.string);
}
fn is(value: V, text: []const u8) bool {
    return equal(value, .{ .string = text });
}
fn number(value: V) f64 {
    return if (value == .integer) @floatFromInt(value.integer) else value.float;
}
pub fn validInspectionQuery(value: V) bool {
    if (!contracts.validRexInspectionQuery(value)) return false;
    const bootstrap = field(value, "bootstrap");
    return bootstrap == .null or (is(field(bootstrap, "kind"), "here") and @import("native.zig").absolute(field(bootstrap, "root").string) and equal(field(bootstrap, "blockId"), field(field(value, "scope"), "blockId")));
}
// The TUI bridge's checks of the Rex status and inspection it shows. Hub
// replies are bound to their request by the client, not here.
fn sameChat(args: V, hub_id: V, result: V) bool {
    return contracts.validRexUuid(hub_id) and equal(field(args, "chatId"), field(result, "chatId")) and equal(field(result, "hubId"), hub_id);
}
pub fn validStatus(args: V, hub_id: V, result: V) bool {
    if (!semantics.validArgs(.rex_status, args) or !contracts.validRexStatusSnapshot(result) or !sameChat(args, hub_id, result)) return false;
    const task_id = field(result, "taskId");
    if (is(field(result, "status"), "unallocated") != (task_id == .null)) return false;
    const binding = field(result, "binding");
    if (is(field(result, "status"), "allocated") and binding == .null) return false;
    for ([_]V{ binding, field(result, "previousBinding") }) |item| {
        if (item != .null and (!equal(field(item, "chatId"), field(args, "chatId")) or !equal(field(item, "hubId"), hub_id))) return false;
    }
    return binding == .null or equal(field(binding, "taskId"), task_id);
}
pub fn validInspection(args: V, hub_id: V, result: V) bool {
    if (!semantics.validArgs(.rex_inspect, args) or !contracts.validRexInspectionSnapshot(result) or !sameChat(args, hub_id, result)) return false;
    if (number(field(result, "finishedAtMs")) < number(field(result, "startedAtMs"))) return false;
    const observation = field(result, "observation");
    return is(field(result, "status"), "sampled") == (observation != .null) and (observation == .null or is(field(observation, "state"), "exited") == (field(observation, "exitCode") != .null));
}

test "Rex status and inspection fixtures agree with TypeScript" {
    const parsed = try std.json.parseFromSlice(V, std.testing.allocator, @embedFile("rex_open.test.json"), .{ .allocate = .alloc_always });
    defer parsed.deinit();
    for (parsed.value.array.items) |fixture| {
        const command = field(fixture, "command").string;
        const check = if (std.mem.eql(u8, command, "rex_status")) &validStatus else if (std.mem.eql(u8, command, "rex_inspect")) &validInspection else continue;
        const actual = check(field(fixture, "args"), field(fixture, "hubId"), field(fixture, "result"));
        if (actual != field(fixture, "valid").bool) std.debug.print("Rex fixture: {s}\n", .{field(fixture, "name").string});
        try std.testing.expectEqual(field(fixture, "valid").bool, actual);
    }
}
