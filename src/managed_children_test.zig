const std = @import("std");
const relay = @import("hub_test_support.zig");
const V = std.json.Value;

fn parse(allocator: std.mem.Allocator, value: anytype) !V {
    const encoded = try std.json.Stringify.valueAlloc(allocator, value, .{});
    return (try std.json.parseFromSlice(V, allocator, encoded, .{})).value;
}

test "managed child requests and forms agree with TypeScript and accepted replies are relayed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixtures = (try std.json.parseFromSlice(V, a, @embedFile("managed_children.test.json"), .{})).value;
    for (fixtures.array.items) |fixture| {
        const kind = fixture.object.get("kind").?.string;
        const name = fixture.object.get("name").?.string;
        const expected = fixture.object.get("valid").?.bool;
        if (std.mem.eql(u8, kind, "reply")) {
            try relay.expectRelayedWhenAccepted(name, expected, relay.relayed(fixture.object.get("request").?, fixture.object.get("reply").?));
        } else if (std.mem.eql(u8, kind, "metadata")) {
            const row = fixture.object.get("value").?;
            const request = try parse(a, .{ .version = 1, .id = "managed", .command = "list_chats", .args = .{ .limit = 50 } });
            const reply = try parse(a, .{ .version = 1, .id = "managed", .ok = true, .result = .{ .items = [_]V{row} } });
            try relay.expectRelayedWhenAccepted(name, expected, relay.relayed(request, reply));
            // Keep status shape closed: selected chat identity is on the outer
            // snapshot, not duplicated inside its saved metadata binding.
            var binding = try parse(a, row);
            _ = binding.object.swapRemove("chatId");
            const chat_id = row.object.get("chatId").?;
            const status_request = try parse(a, .{ .version = 1, .id = "managed", .hubId = "00000000-0000-4000-8000-000000000001", .command = "status", .args = .{ .chatId = chat_id } });
            const status_reply = try parse(a, .{ .version = 1, .id = "managed", .ok = true, .result = .{ .hubId = "00000000-0000-4000-8000-000000000001", .mainChatId = "1", .chatId = chat_id, .tools = "offline", .toolInventoryStatus = "unavailable", .managedChildren = 1, .binding = binding } });
            try relay.expectRelayedWhenAccepted(name, expected, relay.relayed(status_request, status_reply));
        } else {
            const actual = if (std.mem.eql(u8, kind, "request"))
                @import("command_semantics.zig").validRequest(fixture.object.get("request").?)
            else if (std.mem.eql(u8, kind, "form"))
                @import("task_brief.zig").form(fixture.object.get("value").?)
            else
                return error.UnknownManagedFixture;
            if (actual != expected) {
                std.debug.print("managed fixture failed: {s}\n", .{name});
                return error.InvalidManagedContract;
            }
        }
    }
}
