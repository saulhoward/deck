//! Private provenance for a managed task-creation terminal: its record and its
//! launch. rex_allocate.zig adopts the launched terminal for a task.
const std = @import("std");
const Native = @import("native.zig");
const wire = @import("generated/contracts.zig");
const storage = @import("private_store.zig");
const shell = @import("shell.zig");
pub fn path(native: Native, a: std.mem.Allocator, client_root: []const u8, id: []const u8) ![]const u8 {
    if (!wire.validRexUuid(.{ .string = id }) or !Native.absolute(client_root)) return error.InvalidBootstrap;
    var client = try storage.openDirectory(native, client_root, false);
    client.close(native.io);
    const root = try std.fs.path.join(a, &.{ client_root, "startups" });
    var parent = try storage.openDirectory(native, root, false);
    parent.close(native.io);
    return std.fs.path.join(a, &.{ root, id });
}
pub fn load(native: Native, a: std.mem.Allocator, client_root: []const u8, id: []const u8) !wire.RexBootstrapRecord {
    const root = try path(native, a, client_root, id);
    var dir = try storage.openDirectory(native, root, false);
    defer dir.close(native.io);
    const bytes = try storage.readPrivate(native, a, try std.fs.path.join(a, &.{ root, "record.json" }), 16 * 1024);
    const value = (try wire.parseRexBootstrapRecord(a, bytes)).value;
    if (!std.mem.eql(u8, value.id, id) or !std.mem.eql(u8, value.draftRoot, client_root) or !Native.absolute(value.cwd) or !Native.absolute(value.client) or !Native.absolute(value.draftRoot) or !Native.absolute(value.target.executable) or !@import("rex_endpoint.zig").valid(value.target.server)) return error.InvalidBootstrap;
    if (value.workerSocket) |socket| if (!Native.absolute(socket) or socket.len > 100) return error.InvalidBootstrap;
    if (value.here) |here| {
        const binding = value.binding orelse return error.InvalidBootstrap;
        if (binding.pid != here.process.pid) return error.InvalidBootstrap;
        if (value.claim) |claim| if (!std.mem.eql(u8, claim.chatId, here.chatId)) return error.InvalidBootstrap;
    }
    return value;
}
pub fn identity(native: Native, a: std.mem.Allocator, target: wire.RexOpenTarget, cancelled: *std.atomic.Value(bool)) !void {
    const observed = try @import("rex_forward.zig").identity(native, a, target.executable, target.server, cancelled);
    if (!std.mem.eql(u8, observed.value.host_id, target.hostId) or !std.mem.eql(u8, observed.value.instance_id, target.instanceId)) return error.RexIdentityChanged;
}
pub fn process(native: Native, a: std.mem.Allocator, record: wire.RexBootstrapRecord, binding: wire.RexBootstrapBinding, cancelled: *std.atomic.Value(bool)) !i64 {
    const result = try @import("rex_cli.zig").run(native, a, record.cwd, record.target, &.{ "block", "call", "process", "--session", binding.sessionId, "--block", binding.blockId }, cancelled);
    if (!result.result.ok or result.stderr.len != 0) return error.BootstrapNotRunning;
    const value = (try std.json.parseFromSlice(struct { child: ?struct { pid: i64 } = null }, a, result.stdout, .{ .ignore_unknown_fields = true })).value;
    const child = value.child orelse return error.BootstrapNotRunning;
    if (child.pid < 1 or child.pid > 2147483647) return error.BootstrapNotRunning;
    return child.pid;
}
pub fn launch(native: Native, a: std.mem.Allocator, record: wire.RexBootstrapRecord, cancelled: *std.atomic.Value(bool)) !wire.RexBootstrapBinding {
    if (record.binding != null or record.claim != null or record.here != null) return error.InvalidBootstrap;
    const root = try path(native, a, record.draftRoot, record.id);
    var dir = try storage.directory(native, root);
    defer dir.close(native.io);
    const held = try storage.lock(native, dir, "launcher.lock");
    defer held.close(native.io);
    if (dir.access(native.io, "record.json", .{})) |_| return error.BootstrapLaunchUnconfirmed else |err| if (err != error.FileNotFound) return err;
    // Resolve the actual packaged wrapper, not a caller-selected process.
    const actual = try @import("rex.zig").clientPath(native, a);
    const expected = try std.Io.Dir.cwd().realPathFileAlloc(native.io, actual, a);
    if (!std.mem.eql(u8, expected, try std.Io.Dir.cwd().realPathFileAlloc(native.io, record.client, a))) return error.InvalidBootstrap;
    try identity(native, a, record.target, cancelled);
    try storage.save(native, a, dir, "record.json", record); // Unbound intent fences lost creation ACKs.
    const result = try @import("rex_cli.zig").run(native, a, record.cwd, record.target, &.{ "new", "deck-agent-new", "--json", "--cwd", record.cwd, "--shell=none", "--keep-open", "--", record.client, "agent", "--wizard", record.id, "--client-state", record.draftRoot }, cancelled);
    if (!result.result.ok or result.stderr.len != 0 or cancelled.load(.acquire)) return error.BootstrapLaunchUnconfirmed;
    const created = (try std.json.parseFromSlice(struct { session_id: []const u8, initial_windows: []struct { window_id: []const u8, block_ids: [][]const u8 } }, a, result.stdout, .{ .ignore_unknown_fields = true })).value;
    if (!wire.validRexSessionId(.{ .string = created.session_id }) or created.initial_windows.len != 1) return error.BootstrapLaunchUnconfirmed;
    const window = created.initial_windows[0];
    if (!wire.validRexWindowId(.{ .string = window.window_id }) or window.block_ids.len != 1 or !wire.validRexBlockId(.{ .string = window.block_ids[0] })) return error.BootstrapLaunchUnconfirmed;
    var binding: wire.RexBootstrapBinding = .{ .sessionId = created.session_id, .windowId = window.window_id, .blockId = window.block_ids[0], .pid = 1 };
    binding.pid = try process(native, a, record, binding, cancelled);
    try identity(native, a, record.target, cancelled);
    var saved = record;
    saved.binding = binding;
    try storage.save(native, a, dir, "record.json", saved);
    return binding;
}
/// Never interpret an unfamiliar/stripped mode as the legacy wizard path.
pub fn mode(record: wire.RexBootstrapRecord, claim: wire.RexBootstrapClaim) !void {
    if (claim.kind) |kind| if (!std.mem.eql(u8, kind, "here")) return error.InvalidBootstrap;
    if ((claim.kind != null) != (record.here != null)) return error.InvalidBootstrap;
}
