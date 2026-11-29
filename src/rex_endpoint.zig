//! Rex server endpoints and API revisions. A leaf: every Rex module may import it.
const std = @import("std");

// No host aliases, TCP routing or URI query/fragment. Raw paths remain accepted
// for legacy records; percent encoding changes spelling, not socket identity.
pub fn socketPath(server: []const u8, buffer: *[100]u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, server, "unix:///") or server.len > 307 or std.mem.indexOfAny(u8, server, "?#\x00\r\n") != null) return null;
    var i: usize = 7;
    var n: usize = 0;
    while (i < server.len) : (i += 1) {
        var byte = server[i];
        if (byte == '%') {
            if (i + 2 >= server.len or !std.ascii.isHex(server[i + 1]) or !std.ascii.isHex(server[i + 2])) return null;
            byte = std.fmt.parseInt(u8, server[i + 1 ..][0..2], 16) catch return null;
            i += 2;
        }
        if (n == buffer.len or byte == 0 or byte == '\r' or byte == '\n') return null;
        buffer[n] = byte;
        n += 1;
    }
    return if (std.unicode.utf8ValidateSlice(buffer[0..n])) buffer[0..n] else null;
}
pub fn valid(server: []const u8) bool {
    var buffer: [100]u8 = undefined;
    return socketPath(server, &buffer) != null;
}
pub fn same(a: []const u8, b: []const u8) bool {
    var left: [100]u8 = undefined;
    var right: [100]u8 = undefined;
    return std.mem.eql(u8, socketPath(a, &left) orelse return false, socketPath(b, &right) orelse return false);
}
test "local Rex endpoint fixtures" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("rex_endpoint.test.json"), .{});
    defer parsed.deinit();
    for (parsed.value.array.items) |fixture| {
        const server = fixture.object.get("server").?.string;
        try std.testing.expectEqual(fixture.object.get("valid").?.bool, valid(server));
        if (fixture.object.get("same")) |other| try std.testing.expect(same(server, other.string));
    }
}
// Rex revision N supports APIs 0..N. Gate on the oldest API needed by each
// surface, not an allowlist of releases. Keep the reported revision in the
// same unsigned-32-bit domain used by discovery/identity JSON decoding.
pub const allocation_api_minimum = 8;
pub const automatic_api_minimum = 14;
// std.json's ordinary integer decoder also accepts numeric strings. A claimed
// API maximum must be an actual integer, not a coerced/malformed status field.
pub const ApiRevision = struct {
    value: u32,
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
        const value = try std.json.Value.jsonParse(allocator, source, options);
        if (value != .integer or value.integer < 0 or value.integer > std.math.maxInt(u32)) return error.InvalidNumber;
        return .{ .value = @intCast(value.integer) };
    }
    pub fn jsonStringify(self: @This(), writer: anytype) !void {
        try writer.write(self.value);
    }
};
pub fn supportedApi(revision: i64) bool {
    return revision >= allocation_api_minimum and revision <= std.math.maxInt(u32);
}
pub fn supportedAutomaticApi(revision: i64) bool {
    return supportedApi(revision) and revision >= automatic_api_minimum;
}
test "Rex backwards compatibility uses feature minimums, not release allowlists" {
    for ([_]i64{ 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 99, std.math.maxInt(u32) }) |revision| {
        try std.testing.expect(supportedApi(revision));
        try std.testing.expectEqual(revision >= automatic_api_minimum, supportedAutomaticApi(revision));
    }
    for ([_]i64{ -1, 0, 7, @as(i64, std.math.maxInt(u32)) + 1, 9007199254740991 }) |revision| {
        try std.testing.expect(!supportedApi(revision));
        try std.testing.expect(!supportedAutomaticApi(revision));
    }
}
test "Rex API revision requires an unsigned JSON integer without coercion" {
    const Status = struct { api_revision: ApiRevision };
    for ([_][]const u8{ "0", "8", "14", "16", "99", "4294967295" }) |number| {
        const bytes = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_revision\":{s}}}", .{number});
        defer std.testing.allocator.free(bytes);
        const parsed = try std.json.parseFromSlice(Status, std.testing.allocator, bytes, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(try std.fmt.parseInt(u32, number, 10), parsed.value.api_revision.value);
        const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, parsed.value, .{});
        defer std.testing.allocator.free(encoded);
        try std.testing.expectEqualStrings(bytes, encoded);
    }
    for ([_][]const u8{ "{}", "{\"api_revision\":\"16\"}", "{\"api_revision\":-1}", "{\"api_revision\":16.5}", "{\"api_revision\":4294967296}", "{\"api_revision\":null}", "{\"api_revision\":true}", "{\"api_revision\":{}}" }) |bytes| {
        if (std.json.parseFromSlice(Status, std.testing.allocator, bytes, .{})) |parsed| {
            parsed.deinit();
            return error.TestExpectedInvalidRevision;
        } else |_| {}
    }
}
