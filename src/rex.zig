const std = @import("std");
const Native = @import("native.zig");
const process = @import("shell.zig");
const Result = process.Result;
const contracts = @import("generated/contracts.zig");
const endpoint = @import("rex_endpoint.zig");
const rex_cli = @import("rex_cli.zig");
pub const Plan = contracts.RexAllocationPlan;
pub fn refuse(code: []const u8) Result {
    // Never expose CLI stderr, session contents or authentication diagnostics.
    return .{ .ok = false, .output = code, .code = code };
}
fn valid(plan: Plan) bool {
    const absolute = Native.absolute;
    return absolute(plan.executable) and absolute(plan.client) and endpoint.valid(plan.server) and (plan.clientState == null or absolute(plan.clientState.?)) and (plan.bootstrap == null or absolute(plan.bootstrap.?.root));
}
fn cli(native: Native, allocator: std.mem.Allocator, cwd: []const u8, plan: Plan, suffix: []const []const u8, cancelled: *std.atomic.Value(bool)) !Result {
    const argv = try rex_cli.argv(allocator, plan, suffix);
    defer allocator.free(argv);
    return process.runArgv(native, allocator, cwd, argv, rex_cli.seconds, cancelled, null, true);
}
fn sameServer(native: Native, allocator: std.mem.Allocator, cwd: []const u8, plan: Plan, cancelled: *std.atomic.Value(bool)) !bool {
    const result = try cli(native, allocator, cwd, plan, &.{ "server", "status", "--json" }, cancelled);
    if (!result.ok) return false;
    const Status = struct { endpoint: []const u8, host_id: []const u8, instance_id: []const u8, api_revision: endpoint.ApiRevision };
    const parsed = std.json.parseFromSlice(Status, allocator, result.output, .{ .ignore_unknown_fields = true }) catch return false;
    return endpoint.supportedApi(parsed.value.api_revision.value) and endpoint.same(parsed.value.endpoint, plan.server) and std.mem.eql(u8, parsed.value.host_id, plan.hostId) and std.mem.eql(u8, parsed.value.instance_id, plan.instanceId);
}

pub fn clientPath(native: Native, allocator: std.mem.Allocator) ![]const u8 {
    const executable = try std.process.executablePathAlloc(native.io, allocator);
    if (std.mem.eql(u8, std.fs.path.basename(executable), ".deck-wrapped")) return std.fs.path.join(allocator, &.{ std.fs.path.dirname(executable).?, "deck" });
    return executable;
}
pub fn allocate(native: Native, allocator: std.mem.Allocator, cwd: []const u8, encoded: []const u8, cancelled: *std.atomic.Value(bool)) !Result {
    return allocateUsing(native, allocator, cwd, encoded, cancelled, null);
}
pub fn allocateUsing(native: Native, allocator: std.mem.Allocator, cwd: []const u8, encoded: []const u8, cancelled: *std.atomic.Value(bool), approved: ?contracts.WorkerRexClient) !Result {
    return allocateClient(native, allocator, cwd, encoded, cancelled, approved, false);
}
// Dedicated local hub launcher; never exposed as a native tool operation or a
// worker capability. Canonical hub terminals are not task allocations.
pub fn allocateHub(native: Native, allocator: std.mem.Allocator, cwd: []const u8, encoded: []const u8, cancelled: *std.atomic.Value(bool)) !Result {
    return allocateClient(native, allocator, cwd, encoded, cancelled, null, true);
}
fn allocateClient(native: Native, allocator: std.mem.Allocator, cwd: []const u8, encoded: []const u8, cancelled: *std.atomic.Value(bool), approved: ?contracts.WorkerRexClient, hub_client: bool) !Result {
    const parsed = parse(allocator, encoded) orelse return refuse("invalid");
    defer parsed.deinit();
    const client = switch (try check(native, allocator, cwd, parsed.value, cancelled, approved, hub_client)) {
        .refused => |result| return result,
        .client => |path| path,
    };
    // Only a worker's bound allocation adopts a prepared terminal (rex_allocate.zig).
    if (parsed.value.bootstrap != null) return refuse("invalid");
    return launch(native, allocator, cwd, parsed.value, client, cancelled, hub_client);
}
pub fn parse(allocator: std.mem.Allocator, encoded: []const u8) ?std.json.Parsed(Plan) {
    if (encoded.len > 16 * 1024) return null;
    return contracts.parseRexAllocationPlan(allocator, encoded) catch null;
}
pub const Checked = union(enum) { refused: Result, client: []const u8 };
/// Every local check before an allocation reaches Rex: the plan's shape, our own
/// Deck client, the approved worker scope and the same Rex server. Returns the
/// client to launch or the refusal.
pub fn check(native: Native, allocator: std.mem.Allocator, cwd: []const u8, plan: Plan, cancelled: *std.atomic.Value(bool), approved: ?contracts.WorkerRexClient, hub_client: bool) !Checked {
    const refused = struct {
        fn code(value: []const u8) Checked {
            return .{ .refused = refuse(value) };
        }
    }.code;
    if (!valid(plan) or (hub_client and (plan.workerSocket != null or plan.allocationId != null or plan.bootstrap != null))) return refused("invalid");
    // Only our own Deck client (the packaged wrapper when present), never an
    // arbitrary process/runner chosen by a model or a public caller.
    const client = if (approved) |c| c.executable else try clientPath(native, allocator);
    if (approved) |c| {
        if (plan.workerSocket == null or plan.allocationId == null or !std.mem.eql(u8, plan.client, c.executable) or !std.mem.eql(u8, plan.workerSocket.?, c.socket)) return refused("invalid");
    } else if (plan.workerSocket != null) return refused("invalid");
    const requested = std.Io.Dir.cwd().realPathFileAlloc(native.io, plan.client, allocator) catch return refused("invalid");
    const expected = std.Io.Dir.cwd().realPathFileAlloc(native.io, client, allocator) catch return refused("invalid");
    if (!std.mem.eql(u8, requested, expected)) return refused("invalid");
    if (cancelled.load(.acquire)) return refused("cancelled");
    if (!(sameServer(native, allocator, cwd, plan, cancelled) catch false)) return refused(if (cancelled.load(.acquire)) "cancelled" else "server_unavailable");
    if (cancelled.load(.acquire)) return refused("cancelled");
    return .{ .client = client };
}
/// Create a fresh terminal for a checked plan. From the first CLI call on any
/// failure is uncertain: Rex may already have accepted the allocation.
pub fn launch(native: Native, allocator: std.mem.Allocator, cwd: []const u8, plan: Plan, client: []const u8, cancelled: *std.atomic.Value(bool), hub_client: bool) !Result {
    const port = try std.fmt.allocPrint(allocator, "{d}", .{plan.port});
    // From this point any failure is uncertain. Killing this CLI cannot undo
    // an allocation that Rex already accepted on its independent connection.
    var command: std.array_list.Managed([]const u8) = .init(allocator);
    if (plan.sessionId) |session_id| {
        try command.appendSlice(&.{ "run", "--session", session_id, "--label", plan.label, "--focus=false" });
    } else {
        try command.appendSlice(&.{ "new", plan.label });
    }
    try command.appendSlice(&.{ "--json", "--cwd", cwd, "--shell=none", "--keep-open", "--", client });
    if (hub_client) {
        try command.appendSlice(&.{ "hub", "--here", "--tui", "--port", port, "--hub-id", plan.hubId });
    } else try command.appendSlice(&.{ "agent", "--tui", "--port", port, "--task", plan.chatId, "--hub-id", plan.hubId });
    if (plan.allocationId) |allocation| try command.appendSlice(&.{ "--rex-allocation", allocation });
    if (plan.workerSocket) |socket| try command.appendSlice(&.{ "--worker-socket", socket });
    if (plan.clientState) |root| try command.appendSlice(&.{ "--client-state", root });
    const created = cli(native, allocator, cwd, plan, command.items, cancelled) catch return refuse("effect_uncertain");
    if (!created.ok or cancelled.load(.acquire)) return refuse("effect_uncertain");
    const Window = struct { window_id: []const u8, block_ids: [][]const u8 };
    const Created = struct { session_id: []const u8, initial_windows: []Window };
    const session: Created = if (plan.sessionId) |session_id| blk: {
        const value = std.json.parseFromSlice(Window, allocator, created.output, .{ .ignore_unknown_fields = true }) catch return refuse("effect_uncertain");
        const windows = try allocator.alloc(Window, 1);
        windows[0] = value.value;
        break :blk .{ .session_id = session_id, .initial_windows = windows };
    } else blk: {
        const value = std.json.parseFromSlice(Created, allocator, created.output, .{ .ignore_unknown_fields = true }) catch return refuse("effect_uncertain");
        break :blk value.value;
    };
    if (!contracts.validRexSessionId(.{ .string = session.session_id }) or session.initial_windows.len != 1) return refuse("effect_uncertain");
    const window = session.initial_windows[0];
    if (!contracts.validRexWindowId(.{ .string = window.window_id }) or window.block_ids.len != 1 or !contracts.validRexBlockId(.{ .string = window.block_ids[0] })) return refuse("effect_uncertain");
    const listed = cli(native, allocator, cwd, plan, &.{ "block", "ls", "--session", session.session_id, "--json", "--short=false" }, cancelled) catch return refuse("effect_uncertain");
    if (!listed.ok) return refuse("effect_uncertain");
    const Blocks = struct { blocks: []struct { block_id: []const u8, window_id: ?[]const u8 = null, host_id: []const u8, flavor: []const u8 } };
    const blocks = std.json.parseFromSlice(Blocks, allocator, listed.output, .{ .ignore_unknown_fields = true }) catch return refuse("effect_uncertain");
    var matched: usize = 0;
    for (blocks.value.blocks) |block| if (std.mem.eql(u8, block.block_id, window.block_ids[0])) {
        if (block.window_id == null or !std.mem.eql(u8, block.window_id.?, window.window_id) or !std.mem.eql(u8, block.host_id, plan.hostId) or !std.mem.eql(u8, block.flavor, "com.superlogical.terminal.shell")) return refuse("effect_uncertain");
        matched += 1;
    };
    if (matched != 1 or !(sameServer(native, allocator, cwd, plan, cancelled) catch false) or cancelled.load(.acquire)) return refuse("effect_uncertain");
    const creation: contracts.RexCreation = .{ .version = 1, .server = plan.server, .hostId = plan.hostId, .instanceId = plan.instanceId, .sessionId = session.session_id, .windowId = window.window_id, .blockId = window.block_ids[0], .chatId = plan.chatId, .hubId = plan.hubId, .allocationId = plan.allocationId, .readiness = "not_checked" };
    const output = try std.json.Stringify.valueAlloc(allocator, creation, .{});
    const checked = contracts.parseRexCreation(allocator, output) catch return refuse("effect_uncertain");
    checked.deinit();
    return .{ .ok = true, .code = "allocated", .output = output };
}
