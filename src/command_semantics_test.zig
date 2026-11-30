const std = @import("std");
const wire = @import("generated/contracts.zig");
const relay = @import("hub_test_support.zig");
const semantics = @import("command_semantics.zig");
const V = std.json.Value;
test "Zig client command args agree with TypeScript without execution or storage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixtures = (try std.json.parseFromSlice(V, a, @embedFile("command_args.test.json"), .{})).value;
    const bases = (try std.json.parseFromSlice(V, a, @embedFile("contracts.test.json"), .{})).value.object.get("bases").?;
    for (fixtures.array.items) |fixture| {
        const base = if (fixture.object.get("schema")) |schema| bases.object.get(schema.string).? else fixture.object.get("args").?;
        const encoded = try std.json.Stringify.valueAlloc(a, base, .{});
        var args = (try std.json.parseFromSlice(V, a, encoded, .{})).value;
        if (fixture.object.get("repeat")) |repeat| {
            const text = repeat.object.get("text").?.string;
            const count: usize = @intCast(repeat.object.get("count").?.integer);
            const repeated = try a.alloc(u8, count * text.len);
            for (0..count) |i| @memcpy(repeated[i * text.len ..][0..text.len], text);
            try args.object.put(a, repeat.object.get("field").?.string, .{ .string = repeated });
        }
        const command = fixture.object.get("command").?.string;
        const expected = fixture.object.get("valid").?.bool;
        if ((if (std.meta.stringToEnum(wire.HubCommand, command)) |tag| semantics.validArgs(tag, args) else false) != expected) {
            std.debug.print("command args mismatch: {s}\n", .{command});
            return error.CommandContractMismatch;
        }
    }
    const request = (try std.json.parseFromSlice(V, a, "{\"version\":1,\"id\":\"t\",\"command\":\"stop\",\"args\":{\"chatId\":\"1\"}}", .{})).value;
    const ok = (try std.json.parseFromSlice(V, a, "{\"version\":1,\"id\":\"t\",\"ok\":true,\"result\":{\"requested\":true}}", .{})).value;
    try std.testing.expect(relay.relayed(request, ok));
    var wrong = ok;
    try wrong.object.put(a, "id", .{ .string = "other" });
    try std.testing.expect(!relay.relayed(request, wrong));
    const malformed = (try std.json.parseFromSlice(V, a, "{\"version\":1,\"id\":\"t\",\"ok\":true,\"result\":{\"requested\":\"yes\"}}", .{})).value;
    try std.testing.expect(!relay.relayed(request, malformed));
    const future_error = (try std.json.parseFromSlice(V, a, "{\"version\":1,\"id\":\"t\",\"ok\":false,\"error\":{\"code\":\"future_error\",\"message\":\"uncertain\"}}", .{})).value;
    try std.testing.expect(relay.relayed(request, future_error));
    try std.testing.expect(semantics.validRequest(request));
    var scoped = request;
    try scoped.object.put(a, "hubId", .{ .string = "00000000-0000-4000-8000-000000000001" });
    try std.testing.expect(semantics.validRequest(scoped));
    var astral: [404]u8 = undefined;
    for (0..101) |i| @memcpy(astral[i * 4 ..][0..4], "🌍");
    for ([_]V{ .null, .{ .object = .empty }, .{ .string = "" }, .{ .string = "hub" }, .{ .string = &astral } }) |invalid_hub| {
        try scoped.object.put(a, "hubId", invalid_hub);
        try std.testing.expect(!semantics.validRequest(scoped));
        // A request the hub refuses never reaches the runtime, so no reply to it is relayed.
        try std.testing.expect(!relay.relayed(scoped, ok));
    }
}
test "login arguments preserve UTF-16 bounds separately from schema code points" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]usize{ 100000, 100001 }) |count| {
        const text = try allocator.alloc(u8, 4 * count);
        for (0..count) |i| @memcpy(text[i * 4 ..][0..4], "🌍");
        const encoded = try std.json.Stringify.valueAlloc(allocator, .{ .requestId = text }, .{});
        const parsed = try std.json.parseFromSlice(V, allocator, encoded, .{});
        try std.testing.expect(wire.validLoginStartArgs(parsed.value));
        try std.testing.expectEqual(count == 100000, semantics.validArgs(.login_start, parsed.value));
    }
}
// The fixtures below carry bare results; their correlation is checked only
// by TypeScript, so the hub must relay every result the client accepts.
test "the hub relays every shared fixture result the TypeScript client accepts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ @embedFile("views.test.json"), @embedFile("status_login.test.json"), @embedFile("rex_open.test.json") }) |bytes| {
        for ((try std.json.parseFromSlice(V, a, bytes, .{})).value.array.items) |fixture| {
            var result = fixture.object.get("result").?;
            if (fixture.object.get("repeat")) |repeat| {
                const path = repeat.object.get("path").?.array.items;
                var target = &result;
                for (path[0 .. path.len - 1]) |key| target = target.object.getPtr(key.string).?;
                const text = repeat.object.get("text").?.string;
                const count: usize = @intCast(repeat.object.get("count").?.integer);
                const repeated = try a.alloc(u8, text.len * count);
                for (0..count) |i| @memcpy(repeated[i * text.len ..][0..text.len], text);
                try target.object.put(a, path[path.len - 1].string, .{ .string = repeated });
            }
            const relayed = try relay.relayedResult(a, fixture.object.get("command").?.string, fixture.object.get("args"), fixture.object.get("hubId"), result);
            try relay.expectRelayedWhenAccepted(fixture.object.get("name").?.string, fixture.object.get("valid").?.bool, relayed);
        }
    }
    for ((try std.json.parseFromSlice(V, a, @embedFile("history.test.json"), .{})).value.array.items) |fixture| {
        const relayed = try relay.relayedResult(a, "history", fixture.object.get("args"), null, fixture.object.get("page").?);
        try relay.expectRelayedWhenAccepted(fixture.object.get("name").?.string, fixture.object.get("valid").?.bool, relayed);
    }
    const settings = (try std.json.parseFromSlice(V, a, @embedFile("model_settings.test.json"), .{})).value;
    for (settings.object.get("cases").?.array.items) |fixture| {
        const encoded = try std.json.Stringify.valueAlloc(a, settings.object.get(fixture.object.get("base").?.string).?, .{});
        var base = (try std.json.parseFromSlice(V, a, encoded, .{})).value;
        if (fixture.object.get("set")) |patch| {
            var it = patch.object.iterator();
            while (it.next()) |entry| try base.object.put(a, entry.key_ptr.*, entry.value_ptr.*);
        }
        if (fixture.object.get("result")) |patch| {
            var it = patch.object.iterator();
            while (it.next()) |entry| try base.object.getPtr("result").?.object.put(a, entry.key_ptr.*, entry.value_ptr.*);
        }
        const relayed = try relay.relayedResult(a, base.object.get("command").?.string, base.object.get("args"), base.object.get("hubId"), base.object.get("result").?);
        try relay.expectRelayedWhenAccepted(fixture.object.get("name").?.string, fixture.object.get("valid").?.bool, relayed);
    }
}
