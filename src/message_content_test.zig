const std = @import("std");
const relay = @import("hub_test_support.zig");
const semantics = @import("command_semantics.zig");
const V = std.json.Value;

test "message content requests parse as TypeScript does and accepted replies are relayed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixtures = (try std.json.parseFromSlice(V, a, @embedFile("message_content.test.json"), .{})).value;
    for (fixtures.array.items) |original| {
        var fixture = original;
        if (fixture.object.get("repeat")) |repeat| {
            var target = &fixture;
            for (repeat.object.get("path").?.array.items) |key| {
                target = if (key == .integer) &target.array.items[@intCast(key.integer)] else target.object.getPtr(key.string).?;
            }
            const text = repeat.object.get("text").?.string;
            const count: usize = @intCast(repeat.object.get("count").?.integer);
            const repeated = try a.alloc(u8, count * text.len);
            for (0..count) |i| @memcpy(repeated[i * text.len ..][0..text.len], text);
            target.* = .{ .string = repeated };
        }
        const request = fixture.object.get("request").?;
        const name = fixture.object.get("name").?.string;
        const valid = fixture.object.get("valid").?.bool;
        if (fixture.object.get("reply")) |reply| {
            try relay.expectRelayedWhenAccepted(name, valid, relay.relayed(request, reply));
        } else if (semantics.validRequest(request) != valid) {
            std.debug.print("message content request fixture failed: {s}\n", .{name});
            return error.InvalidMessageContentContract;
        }
    }
}
