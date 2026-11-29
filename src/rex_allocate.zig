//! A worker's bound Rex allocation: adopt the prepared task-creation terminal a
//! bootstrap plan names, or launch a fresh one. Adoption claims an existing exact
//! block/process; it never starts a second terminal or retargets a task. Native
//! operation receipts retain the resulting allocation evidence.
const std = @import("std");
const Native = @import("native.zig");
const wire = @import("generated/contracts.zig");
const storage = @import("private_store.zig");
const shell = @import("shell.zig");
const rex = @import("rex.zig");
const bootstrap_record = @import("rex_bootstrap.zig");
const rex_inspect = @import("rex_inspect.zig");
const rex_here = @import("rex_here.zig");

pub fn allocate(native: Native, a: std.mem.Allocator, cwd: []const u8, machine: []const u8, encoded: []const u8, cancelled: *std.atomic.Value(bool), approved: ?wire.WorkerRexClient) !shell.Result {
    const parsed = rex.parse(a, encoded) orelse return rex.refuse("invalid");
    defer parsed.deinit();
    const plan = parsed.value;
    const client = switch (try rex.check(native, a, cwd, plan, cancelled, approved, false)) {
        .refused => |result| return result,
        .client => |path| path,
    };
    if (plan.bootstrap == null) return rex.launch(native, a, cwd, plan, client, cancelled, false);
    return adopt(native, a, cwd, machine, plan, cancelled) catch |err| switch (err) {
        error.InvalidBootstrap, error.BootstrapAlreadyClaimed => rex.refuse("invalid"),
        error.BootstrapNotRunning => rex.refuse("server_unavailable"),
        else => rex.refuse("effect_uncertain"),
    };
}
pub fn adopt(native: Native, a: std.mem.Allocator, cwd: []const u8, machine: []const u8, plan: wire.RexAllocationPlan, cancelled: *std.atomic.Value(bool)) !shell.Result {
    const bootstrap = plan.bootstrap orelse return error.InvalidBootstrap;
    const root = try bootstrap_record.path(native, a, bootstrap.root, bootstrap.id);
    var dir = try storage.openDirectory(native, root, false);
    defer dir.close(native.io);
    const held = try storage.lock(native, dir, "claim.lock");
    defer held.close(native.io);
    var record = try bootstrap_record.load(native, a, bootstrap.root, bootstrap.id);
    const binding = record.binding orelse return error.BootstrapLaunchUnconfirmed;
    try bootstrap_record.mode(record, bootstrap);
    if (record.here) |here| if (!std.mem.eql(u8, here.chatId, plan.chatId)) return error.InvalidBootstrap;
    if (plan.allocationId == null or plan.clientState == null or !std.mem.eql(u8, plan.clientState.?, record.draftRoot) or !std.mem.eql(u8, record.hubId, plan.hubId) or !std.mem.eql(u8, record.machineId, machine) or !std.mem.eql(u8, record.cwd, cwd) or !std.mem.eql(u8, record.client, plan.client) or record.port != plan.port or
        !std.mem.eql(u8, record.target.executable, plan.executable) or !std.mem.eql(u8, record.target.server, plan.server) or !std.mem.eql(u8, record.target.hostId, plan.hostId) or !std.mem.eql(u8, record.target.instanceId, plan.instanceId) or !std.mem.eql(u8, binding.blockId, bootstrap.blockId)) return error.InvalidBootstrap;
    if ((record.workerSocket == null) != (plan.workerSocket == null)) return error.InvalidBootstrap;
    if (record.workerSocket) |socket| if (!std.mem.eql(u8, socket, plan.workerSocket.?)) return error.InvalidBootstrap;
    if (plan.sessionId) |sid| if (!std.mem.eql(u8, sid, binding.sessionId)) return error.InvalidBootstrap;
    if (record.claim) |claim| if (!std.mem.eql(u8, claim.chatId, plan.chatId) or !std.mem.eql(u8, claim.allocationId, plan.allocationId.?)) return error.BootstrapAlreadyClaimed;
    try bootstrap_record.identity(native, a, record.target, cancelled);
    if (record.here == null and try bootstrap_record.process(native, a, record, binding, cancelled) != binding.pid) return error.BootstrapNotRunning;
    const query: wire.RexInspectionQuery = .{ .executable = plan.executable, .scope = .{ .server = plan.server, .hostId = plan.hostId, .instanceId = plan.instanceId, .sessionId = binding.sessionId, .windowId = binding.windowId, .blockId = binding.blockId } };
    const inspected = try rex_inspect.inspect(native, a, cwd, try std.json.Stringify.valueAlloc(a, query, .{}), cancelled);
    if (!inspected.ok or (try wire.parseRexInspectionObservation(a, inspected.output)).value.state != .running or cancelled.load(.acquire)) return error.BootstrapNotRunning;
    // The ordinary sample proves coherent Rex membership. Here mode must ALSO
    // prove the old Deck client, not merely the shell which survives its detach.
    // No inspection claim is sent yet: admission is what creates that claim.
    if (record.here != null and try rex_here.verify(native, a, record, cancelled) != .running) return error.BootstrapNotRunning;
    record.claim = .{ .chatId = plan.chatId, .allocationId = plan.allocationId.? };
    try storage.save(native, a, dir, "record.json", record);
    const creation: wire.RexCreation = .{ .version = 1, .server = plan.server, .hostId = plan.hostId, .instanceId = plan.instanceId, .sessionId = binding.sessionId, .windowId = binding.windowId, .blockId = binding.blockId, .chatId = plan.chatId, .hubId = plan.hubId, .allocationId = plan.allocationId, .readiness = "not_checked" };
    return .{ .ok = true, .code = "allocated", .output = try std.json.Stringify.valueAlloc(a, creation, .{}) };
}

test "native bootstrap proof refuses wrong host/root/cwd/claim and unsafe records before any Rex invocation" {
    const native: Native = .{ .io = std.testing.io, .environ = .empty };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // fchmod needs a readable directory handle, not Linux's default O_PATH.
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(native.io, .fromMode(0o700));
    const root = try tmp.dir.realPathFileAlloc(native.io, ".", a);
    var starts = try storage.directory(native, try std.fs.path.join(a, &.{ root, "startups" }));
    defer starts.close(native.io);
    const id = "00000000-0000-4000-8000-000000000001";
    const machine = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    var dir = try storage.directory(native, try bootstrap_record.path(native, a, root, id));
    defer dir.close(native.io);
    const record: wire.RexBootstrapRecord = .{ .version = 1, .id = id, .hubId = id, .machineId = machine, .cwd = "/saved", .client = "/no-deck", .draftRoot = root, .port = 52800, .target = .{ .executable = "/no-rex", .server = "unix:///tmp/test.sock", .hostId = id, .instanceId = id }, .binding = .{ .sessionId = "session:00000000-0000-4000-8000-000000000001", .windowId = "window:00000000-0000-4000-8000-000000000001", .blockId = "block:00000000-0000-4000-8000-000000000001", .pid = 1 }, .claim = .{ .chatId = "2", .allocationId = id } };
    try storage.save(native, a, dir, "record.json", record);
    var plan: wire.RexAllocationPlan = .{ .executable = record.target.executable, .server = record.target.server, .hostId = id, .instanceId = id, .client = record.client, .port = 52800, .hubId = id, .chatId = "3", .allocationId = "00000000-0000-4000-8000-000000000002", .label = "task", .bootstrap = .{ .id = id, .root = root, .blockId = record.binding.?.blockId }, .clientState = root };
    var cancelled = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.InvalidBootstrap, adopt(native, a, "/saved", "other", plan, &cancelled));
    try std.testing.expectError(error.InvalidBootstrap, adopt(native, a, "/changed", machine, plan, &cancelled));
    try std.testing.expectError(error.BootstrapAlreadyClaimed, adopt(native, a, "/saved", machine, plan, &cancelled));
    plan.clientState = "/another-cache";
    try std.testing.expectError(error.InvalidBootstrap, adopt(native, a, "/saved", machine, plan, &cancelled));
    plan.clientState = root;
    const file = try dir.openFile(native.io, "record.json", .{});
    defer file.close(native.io);
    try file.setPermissions(native.io, .fromMode(0o644));
    try std.testing.expectError(error.UnsafePrivateFile, bootstrap_record.load(native, a, root, id));
    const absent = try std.fs.path.join(a, &.{ root, "never-created" });
    try std.testing.expectError(error.FileNotFound, bootstrap_record.path(native, a, absent, id));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(native.io, absent, .{}));
}
