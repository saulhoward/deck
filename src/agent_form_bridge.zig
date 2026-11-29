const std = @import("std");
const Native = @import("native.zig");
const Pipe = @import("tui_bridge.zig");
const wire = @import("generated/contracts.zig");
const Bridge = @This();
pub const Action = @FieldType(wire.AgentWizardRequest, "action");
pipe: Pipe,
pending: ?Action = null,
here: bool = false,
id: [32]u8 = undefined,
id_len: usize = 0,
pub fn start(native: Native, a: std.mem.Allocator, root: []const u8, id: []const u8, here: bool) !Bridge {
    return .{ .pipe = try Pipe.startEntry(native, a, "agent-wizard-main.js", if (here) &.{ root, id, "--here" } else &.{ root, id }, 64 * 1024), .here = here };
}
pub fn validResponse(value: wire.AgentWizardResponse, here: bool) bool {
    if (here) {
        if (value.ready != null or value.phase == .waiting or (value.phase == .ready) != (value.attachment != null)) return false;
    } else if (value.attachment != null or (value.phase == .ready) != (value.ready != null)) return false;
    return (value.ready == null and value.attachment == null) or value.saved;
}
pub fn deinit(self: *Bridge) void {
    self.pipe.deinit();
}
pub fn request(self: *Bridge, action: Action, problem: ?[]const u8, description: ?[]const u8) !bool {
    const p = &self.pipe;
    if (p.failed or self.pending != null) return false;
    if (action == .create) {
        if (problem == null or std.mem.trim(u8, problem.?, " \t\r\n").len == 0 or problem.?.len > 2048 or !std.unicode.utf8ValidateSlice(problem.?)) return error.InvalidForm;
        if (description) |text| if (text.len > 8192 or !std.unicode.utf8ValidateSlice(text)) return error.InvalidForm;
    } else if (problem != null or description != null) return error.InvalidForm;
    p.sequence += 1;
    self.id_len = (try std.fmt.bufPrint(&self.id, "{d}", .{p.sequence})).len;
    const value: wire.AgentWizardRequest = .{ .version = 1, .id = self.id[0..self.id_len], .action = action, .problem = problem, .description = description };
    const bytes = try std.json.Stringify.valueAlloc(p.a, value, .{});
    defer p.a.free(bytes);
    p.output.clearRetainingCapacity();
    p.sent = 0;
    try p.output.appendSlice(p.a, &@import("frame.zig").header(bytes.len));
    try p.output.appendSlice(p.a, bytes);
    self.pending = action;
    return true;
}
pub fn poll(self: *Bridge) !?std.json.Parsed(wire.AgentWizardResponse) {
    if (self.pipe.failed) return null;
    return self.receive() catch |err| {
        self.pipe.failed = true;
        return err;
    };
}
fn receive(self: *Bridge) !?std.json.Parsed(wire.AgentWizardResponse) {
    const p = &self.pipe;
    const body = (try p.transfer()) orelse return null;
    if (self.pending == null) return error.InvalidFrame;
    const raw = try std.json.parseFromSlice(std.json.Value, p.a, body, .{});
    defer raw.deinit();
    if (!std.unicode.utf8ValidateSlice(body) or !wire.validAgentWizardResponse(raw.value)) return error.InvalidFrame;
    const parsed = try std.json.parseFromSlice(wire.AgentWizardResponse, p.a, body, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    if (!std.mem.eql(u8, parsed.value.id, self.id[0..self.id_len]) or !validResponse(parsed.value, self.here)) return error.InvalidFrame;
    p.input.reset();
    p.output.clearRetainingCapacity();
    self.pending = null;
    return parsed;
}

test "form replies keep current-terminal attachment distinct from Rex allocation" {
    const a = std.testing.allocator;
    const here = "{\"version\":1,\"id\":\"1\",\"phase\":\"ready\",\"notice\":\"Created\",\"saved\":true,\"attachment\":{\"hubId\":\"00000000-0000-4000-8000-000000000001\",\"machineId\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"chatId\":\"2\"}}";
    const rex = "{\"version\":1,\"id\":\"1\",\"phase\":\"ready\",\"notice\":\"Created\",\"saved\":true,\"ready\":{\"chatId\":\"2\",\"allocationId\":\"00000000-0000-4000-8000-000000000001\"}}";
    const h = try wire.parseAgentWizardResponse(a, here);
    defer h.deinit();
    const r = try wire.parseAgentWizardResponse(a, rex);
    defer r.deinit();
    try std.testing.expect(validResponse(h.value, true) and !validResponse(h.value, false));
    try std.testing.expect(validResponse(r.value, false) and !validResponse(r.value, true));
    var mixed = h.value;
    mixed.ready = r.value.ready;
    try std.testing.expect(!validResponse(mixed, true) and !validResponse(mixed, false));
    mixed = h.value;
    mixed.phase = .blocked;
    try std.testing.expect(!validResponse(mixed, true));
    const unsafe = try std.mem.replaceOwned(u8, a, here, "\"chatId\":\"2\"", "\"chatId\":\"9007199254740992\"");
    defer a.free(unsafe);
    try std.testing.expectError(error.InvalidContract, wire.parseAgentWizardResponse(a, unsafe));
}
