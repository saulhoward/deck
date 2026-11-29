//! The one Rex CLI preamble: never autostart a server, a 2 s Rex request
//! timeout, the caller's pinned server if any, and a 4 s process budget.
const std = @import("std");
const Native = @import("native.zig");
const shell = @import("shell.zig");

pub const seconds = 4;

/// `target` is any value with `executable: []const u8` and a `server` that is
/// `[]const u8` or `?[]const u8`. A null server is Rex's local account socket.
pub fn argv(a: std.mem.Allocator, target: anytype, args: []const []const u8) ![]const []const u8 {
    const server: ?[]const u8 = target.server;
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(a);
    try list.appendSlice(a, &.{ target.executable, "--autostart=false", "--timeout", "2s" });
    if (server) |value| try list.appendSlice(a, &.{ "--server", value });
    try list.appendSlice(a, args);
    return list.toOwnedSlice(a);
}

pub fn run(native: Native, a: std.mem.Allocator, cwd: []const u8, target: anytype, args: []const []const u8, cancelled: *std.atomic.Value(bool)) !shell.Captured {
    const full = try argv(a, target, args);
    defer a.free(full);
    return shell.runArgvCaptured(native, a, cwd, full, seconds, cancelled);
}

test "every Rex call disables autostart and pins its server only when given" {
    const a = std.testing.allocator;
    const pinned = try argv(a, .{ .executable = "/bin/rex", .server = "unix:///run/rex.sock" }, &.{ "whoami", "--json" });
    defer a.free(pinned);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/rex", "--autostart=false", "--timeout", "2s", "--server", "unix:///run/rex.sock", "whoami", "--json" }), pinned);
    const local = try argv(a, .{ .executable = "/bin/rex", .server = @as(?[]const u8, null) }, &.{ "server", "status" });
    defer a.free(local);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/rex", "--autostart=false", "--timeout", "2s", "server", "status" }), local);
}
