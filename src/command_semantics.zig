// Argument rules the schema cannot state, one arm per hub command. The
// generated command table owns each shape; these keep the legacy UTF-16 caps,
// cursor, brief and target rules. Every command is listed, never `else`.
const std = @import("std");
const wire = @import("generated/contracts.zig");
const native = @import("native.zig");
const rex_endpoint = @import("rex_endpoint.zig");
const task_brief = @import("task_brief.zig");
const managed_child = @import("managed_child.zig");

fn units(text: []const u8, maximum: usize) bool {
    var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
    var count: usize = 0;
    while (it.nextCodepoint()) |cp| {
        count += if (cp > 0xffff) @as(usize, 2) else 1;
        if (count > maximum) return false;
    }
    return true;
}
fn precedes(parent: []const u8, child: []const u8) bool {
    return managed_child.precedes(.{ .string = parent }, .{ .string = child });
}
fn executable(path: []const u8) bool {
    return path.len > 0 and path.len <= 4096 and path[0] == '/' and std.mem.indexOfScalar(u8, path, 0) == null;
}
// Byte caps and UTF-8 for the optional brief fields; the schema bounds code points.
fn brief(problem: ?[]const u8, description: ?[]const u8) bool {
    if (problem) |text| if (text.len > 2048 or !std.unicode.utf8ValidateSlice(text)) return false;
    if (description) |text| if (text.len > 8192 or !std.unicode.utf8ValidateSlice(text)) return false;
    return true;
}
fn uniqueGrants(grants: wire.McpGrants) bool {
    for (grants, 0..) |grant, i| for (grants[0..i]) |prior| if (std.mem.eql(u8, grant.machineId, prior.machineId) and std.mem.eql(u8, grant.profileId, prior.profileId)) return false;
    return true;
}
// Nested reads take the selected operation's own arguments minus chatId, which
// always names the resolved child. The schema leaves options untyped, so they
// are read from the request's own JSON, where null differs from absent.
fn subagentView(a: wire.SubagentViewArgs, args: std.json.Value) bool {
    if ((a.name == null) == (a.childId == null)) return false;
    if (a.childId) |child| if (!precedes(a.chatId, child)) return false;
    const keys: []const []const u8 = switch (a.operation) {
        .history => &.{ "limit", "before", "after", "includeActivity", "includeAgentStatus", "includeSubagents", "includeProgress", "includeInstructions" },
        .message_content => &.{ "entryId", "offset" },
        .activity => &.{ "includeAgentStatus", "includeSubagents" },
        .status, .progress, .model_settings => &.{},
    };
    var buffer: [4096]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&buffer);
    const allocator = scratch.allocator();
    var nested: std.json.Value = .{ .object = .empty };
    if (args.object.get("options")) |options| {
        if (options != .object) return false;
        var it = options.object.iterator();
        while (it.next()) |entry| {
            for (keys) |key| {
                if (std.mem.eql(u8, key, entry.key_ptr.*)) break;
            } else return false;
            nested.object.put(allocator, entry.key_ptr.*, entry.value_ptr.*) catch return false;
        }
    }
    nested.object.put(allocator, "chatId", .{ .string = a.childId orelse "1" }) catch return false;
    const operation = std.meta.stringToEnum(wire.HubCommand, @tagName(a.operation)).?;
    return refine(wire.parseCommandArgs(allocator, operation, nested) catch return false, nested);
}

pub fn refine(request: wire.HubRequest, args: std.json.Value) bool {
    return switch (request) {
        .status, .login_status, .rex_status, .rex_inspect, .rex_startup, .activity, .progress, .list_chats, .list_hosts => true,
        .mcp_catalog, .tool_profiles, .instruction_status, .stop, .model_settings, .set_model_settings, .message_content => true,
        .login_start => |a| units(a.requestId, 200_000),
        .login_cancel => |a| units(a.loginId, 200_000),
        .login_reply => |a| units(a.loginId, 200_000) and units(a.promptId, 200_000) and units(a.answer, 200_000),
        .rex_open => |a| if (a.target) |target| (if (target.executable) |path| executable(path) else true) and (if (target.server) |server| rex_endpoint.valid(server) else true) else true,
        .rex_adopt => |a| native.absolute(a.target.executable) and rex_endpoint.valid(a.target.server) and native.absolute(a.bootstrap.root),
        .create_task => |a| units(a.requestId, 200) and units(a.machineId, 200_000) and if (a.problem != null or a.description != null)
            task_brief.title(a.title) and task_brief.cwd(a.cwd) and brief(a.problem, a.description)
        else
            units(a.title, 200_000) and units(a.cwd, 200_000),
        .create_managed_child => |a| units(a.requestId, 200) and brief(a.problem, a.description) and if (a.title) |title| task_brief.title(title) else (a.description != null and a.description.?.len == 0 and a.problem != null and managed_child.problemText(a.problem.?)),
        .open_managed_child => |a| precedes(a.chatId, a.childId),
        .set_tool_profiles => |a| uniqueGrants(a.profiles),
        .import_instructions => |a| units(a.requestId, 200) and units(a.machineId, 200_000) and units(a.cwd, 200_000),
        .admit => |a| units(a.requestId, 200) and units(a.text, 200_000),
        .history => |a| !(a.before != null and a.after != null) and if (a.after) |after| std.mem.eql(u8, after, "0") or wire.validPiId(.{ .string = after }) else true,
        .subagent_view => |a| subagentView(a, args),
    };
}

// The one request parse at the hub's HTTP boundary: the generated envelope,
// hub-ID rule and typed args, then the command's own rules.
pub fn parse(arena: std.mem.Allocator, value: std.json.Value) !wire.ParsedRequest {
    const parsed = try wire.parseHubRequest(arena, value);
    if (!refine(parsed.request, value.object.get("args").?)) return error.InvalidContract;
    return parsed;
}
pub fn validRequest(value: std.json.Value) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    _ = parse(arena.allocator(), value) catch return false;
    return true;
}
pub fn validArgs(command: wire.HubCommand, args: std.json.Value) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    return refine(wire.parseCommandArgs(arena.allocator(), command, args) catch return false, args);
}
// For reply validators that still take the command as a string. They read
// absent args as an empty object.
pub fn validNamedArgs(command: []const u8, args: std.json.Value) bool {
    const tag = std.meta.stringToEnum(wire.HubCommand, command) orelse return false;
    return validArgs(tag, if (args == .null) .{ .object = .empty } else args);
}
