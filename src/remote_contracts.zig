const std = @import("std");
const wire = @import("generated/contracts.zig");
fn ordered(values: std.json.Value) bool {
    var previous: usize = 0;
    for (values.array.items) |value| {
        const index: usize = if (std.mem.eql(u8, value.string, "files")) 1 else if (std.mem.eql(u8, value.string, "bash")) 2 else if (std.mem.eql(u8, value.string, "rex")) 3 else if (std.mem.eql(u8, value.string, "mcp")) 4 else 5;
        if (index <= previous) return false;
        previous = index;
    }
    return true;
}
pub fn validRexClient(value: std.json.Value) bool {
    if (!wire.validWorkerRexClient(value)) return false;
    for ([_][]const u8{ "executable", "socket" }) |key| {
        const s = value.object.get(key).?.string;
        if (!std.fs.path.isAbsolute(s) or std.mem.indexOfAny(u8, s, "\x00\r\n") != null or s.len > (if (std.mem.eql(u8, key, "socket")) @as(usize, 100) else 4096)) return false;
    }
    return true;
}
pub fn sameRexClient(left: ?wire.WorkerRexClient, right: ?wire.WorkerRexClient) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?.executable, right.?.executable) and std.mem.eql(u8, left.?.socket, right.?.socket);
}
pub fn validRexRegistration(value: std.json.Value) bool {
    if (!wire.validRexWorkerRegistration(value) or !validRexClient(value.object.get("rexClient").?) or !ordered(value.object.get("capabilities").?)) return false;
    if (value.object.contains("upgradeId") != value.object.contains("upgradeHash")) return false;
    const current = value.object.get("rexClient").?;
    if (value.object.get("previousClients")) |clients| {
        for (clients.array.items, 0..) |client, i| {
            if (!validRexClient(client) or !std.mem.eql(u8, client.object.get("socket").?.string, current.object.get("socket").?.string) or std.mem.eql(u8, client.object.get("executable").?.string, current.object.get("executable").?.string)) return false;
            for (clients.array.items[0..i]) |other| if (std.mem.eql(u8, other.object.get("executable").?.string, client.object.get("executable").?.string)) return false;
        }
    }
    const caps = value.object.get("capabilities").?.array.items;
    if (caps.len != 4 and caps.len != 5) return false;
    if (!std.mem.eql(u8, caps[0].string, "files") or !std.mem.eql(u8, caps[1].string, "bash") or !std.mem.eql(u8, caps[2].string, "rex") or !std.mem.eql(u8, caps[caps.len - 1].string, "launcher")) return false;
    return caps.len == 4 or std.mem.eql(u8, caps[3].string, "mcp");
}
// Hub identity is checked separately against the actual canonical runtime. The
// optional first-enrollment pin is not part of a worker's implementation pin.
pub fn sameRexRegistration(left: wire.RexWorkerRegistration, right: wire.RexWorkerRegistration) bool {
    return std.mem.eql(u8, left.machineId, right.machineId) and std.mem.eql(u8, left.implementation, right.implementation) and std.mem.eql(wire.WorkerCapability, left.capabilities, right.capabilities) and sameRexClient(left.rexClient, right.rexClient);
}

// Borrowed registration, one owned connection slot. The network owner must
// serialize access. This slot is not a Pi task state or an effect queue.
pub const Gate = struct {
    rex: wire.RexWorkerRegistration,
    slot: Slot = .{},
    boot_nonce: [32]u8,
    counter: u64 = 0,
    const Slot = struct { phase: enum { offline, challenged, connected } = .offline, connection: [64]u8 = @splat(0) };
    pub const Ticket = struct { connection: [64]u8 };

    pub fn init(io: std.Io, registration: wire.RexWorkerRegistration) Gate {
        std.debug.assert(registration.hubId != null);
        var boot_nonce: [32]u8 = undefined;
        io.random(&boot_nonce);
        return .{ .rex = registration, .boot_nonce = boot_nonce };
    }
    pub fn challenge(self: *Gate, machine: []const u8) !Ticket {
        if (!std.mem.eql(u8, self.rex.machineId, machine)) return error.UnregisteredPeer;
        if (self.slot.phase != .offline) return error.ConnectionBusy;
        self.counter = std.math.add(u64, self.counter, 1) catch return error.GenerationExhausted;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(&self.boot_nonce);
        var count: [8]u8 = undefined;
        std.mem.writeInt(u64, &count, self.counter, .big);
        hash.update(&count);
        hash.update(machine);
        const connection = std.fmt.bytesToHex(hash.finalResult(), .lower);
        self.slot = .{ .phase = .challenged, .connection = connection };
        return .{ .connection = connection };
    }
    pub fn accept(self: *Gate, ticket: Ticket, hello: wire.RemoteWorkerHello) !void {
        errdefer _ = self.disconnect(ticket);
        const registered = self.rex;
        if (!self.matches(ticket) or self.slot.phase != .challenged) return error.StaleConnection;
        if (hello.version != 1 or !std.mem.eql(u8, registered.hubId.?, hello.hubId) or !std.mem.eql(u8, registered.machineId, hello.machineId) or !std.mem.eql(u8, &ticket.connection, hello.connectionId) or !std.mem.eql(u8, registered.implementation, hello.implementation) or !std.mem.eql(wire.WorkerCapability, registered.capabilities, hello.capabilities) or !sameRexClient(registered.rexClient, hello.rexClient)) return error.IdentityMismatch;
        self.slot.phase = .connected;
    }
    fn matches(self: *const Gate, ticket: Ticket) bool {
        return std.mem.eql(u8, &self.slot.connection, &ticket.connection);
    }
    pub fn connected(self: *const Gate, ticket: Ticket) bool {
        return self.matches(ticket) and self.slot.phase == .connected;
    }
    pub fn disconnect(self: *Gate, ticket: Ticket) bool {
        // Late cleanup cannot close a replacement or make it appear offline.
        if (!self.matches(ticket) or self.slot.phase == .offline) return false;
        self.slot.phase = .offline;
        return true;
    }
};

test "offline upgrade retains predecessor client scopes but never accepts predecessor worker implementations" {
    const old: wire.WorkerRexClient = .{ .executable = "/old/deck", .socket = "/private/client.sock" };
    const registration: wire.RexWorkerRegistration = .{ .version = 1, .hubId = "00000000-0000-4000-8000-000000000001", .machineId = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .implementation = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", .capabilities = &.{ .files, .bash, .rex, .launcher }, .rexClient = .{ .executable = "/new/deck", .socket = old.socket }, .previousClients = &.{old}, .upgradeId = "00000000-0000-4000-8000-000000000002", .upgradeHash = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd" };
    var gate = Gate.init(std.testing.io, registration);
    const first = try gate.challenge(registration.machineId);
    var hello: wire.RemoteWorkerHello = .{ .version = 1, .hubId = registration.hubId.?, .machineId = registration.machineId, .connectionId = &first.connection, .implementation = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc", .capabilities = registration.capabilities, .rexClient = old };
    try std.testing.expectError(error.IdentityMismatch, gate.accept(first, hello));
    const second = try gate.challenge(registration.machineId);
    hello.connectionId = &second.connection;
    hello.implementation = registration.implementation;
    hello.rexClient = registration.rexClient;
    try gate.accept(second, hello);
    try std.testing.expect(!gate.disconnect(first));
    try std.testing.expect(gate.connected(second));
}

test "Rex generation gate pins hub/build/client/capabilities without inventing peer attestations" {
    const registration: wire.RexWorkerRegistration = .{ .version = 1, .hubId = "00000000-0000-4000-8000-000000000001", .machineId = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .implementation = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", .capabilities = &.{ .files, .bash, .rex, .launcher }, .rexClient = .{ .executable = "/tools/deck", .socket = "/private/client.sock" } };
    var gate = Gate.init(std.testing.io, registration);
    try std.testing.expectError(error.UnregisteredPeer, gate.challenge("other"));
    const first = try gate.challenge(registration.machineId);
    var hello: wire.RemoteWorkerHello = .{ .version = 1, .hubId = registration.hubId.?, .machineId = registration.machineId, .connectionId = &first.connection, .implementation = registration.implementation, .capabilities = registration.capabilities, .rexClient = registration.rexClient };
    hello.rexClient.?.socket = "/other.sock";
    try std.testing.expectError(error.IdentityMismatch, gate.accept(first, hello));
    try std.testing.expect(!gate.connected(first));
    const second = try gate.challenge(registration.machineId);
    hello.connectionId = &second.connection;
    hello.rexClient = registration.rexClient;
    try gate.accept(second, hello);
    try std.testing.expect(gate.connected(second));
    try std.testing.expect(!gate.disconnect(first));
    try std.testing.expect(gate.connected(second));
    try std.testing.expectError(error.ConnectionBusy, gate.challenge(registration.machineId));
    try std.testing.expect(gate.disconnect(second));
    for (0..3) |field| {
        const ticket = try gate.challenge(registration.machineId);
        hello.connectionId = &ticket.connection;
        hello.hubId = registration.hubId.?;
        hello.implementation = registration.implementation;
        hello.capabilities = registration.capabilities;
        switch (field) {
            0 => hello.hubId = "00000000-0000-4000-8000-000000000002",
            1 => hello.implementation = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
            else => hello.capabilities = &.{ .files, .bash, .rex },
        }
        try std.testing.expectError(error.IdentityMismatch, gate.accept(ticket, hello));
        try std.testing.expect(!gate.connected(ticket));
    }
}
