//! Worker-only startup: native effects and receipts, no Node/Pi/provider store.
const std = @import("std");
const Native = @import("native.zig");
const wire = @import("generated/contracts.zig");
const trust = @import("remote_contracts.zig");
const tcp = @import("remote_io.zig");
const frame = @import("frame.zig");
const a = tcp.a;
// Every Rex worker registers exactly this set; there is no partial worker.
pub const capabilities = [_]wire.WorkerCapability{ .files, .bash, .rex, .launcher };
pub fn digest(native: Native) ![64]u8 {
    const path = try std.process.executablePathAlloc(native.io, a);
    defer a.free(path);
    const file = try std.Io.Dir.cwd().openFile(native.io, path, .{});
    defer file.close(native.io);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = try std.posix.read(file.handle, &buf);
        if (n == 0) break;
        hash.update(buf[0..n]);
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}
fn ack(io: std.Io, fd: tcp.fd_t, expected: wire.RemoteLinkHeader) !void {
    const bytes = try frame.receiveHandshake(io, fd);
    defer a.free(bytes);
    const parsed = try wire.parseRemoteLinkHeader(a, bytes);
    defer parsed.deinit();
    const value = parsed.value;
    if (value.channel != expected.channel or value.connectionId == null or !std.mem.eql(u8, value.connectionId.?, expected.connectionId.?) or !std.mem.eql(u8, value.machineId, expected.machineId) or !std.mem.eql(u8, value.hubId, expected.hubId)) return error.InvalidHandshake;
}
const Controller = struct {
    native: Native,
    data: tcp.fd_t,
    remote: tcp.fd_t,
    local: tcp.fd_t,
    done: std.atomic.Value(bool) = .init(false),
    stop_flag: *std.atomic.Value(bool),
    fn run(self: *@This()) void {
        defer Native.close(self.local);
        defer tcp.shutdown(self.data); // Wake idle/partial data reads and blocked writes.
        self.loop() catch {};
    }
    fn loop(self: *@This()) !void {
        var bytes: [8]u8 = undefined;
        var used: usize = 0;
        var last = tcp.now(self.native.io);
        try tcp.nonblock(self.local, true);
        while (!self.done.load(.acquire) and !self.stop_flag.load(.acquire)) {
            if (tcp.now(self.native.io) - last > 5000) return error.HeartbeatTimeout;
            var polls = [_]std.posix.pollfd{.{ .fd = self.remote, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&polls, 100) == 0) continue;
            const n = try std.posix.read(self.remote, bytes[used..]);
            if (n == 0) return;
            used += n;
            if (used == 8) {
                const id = std.mem.readInt(u64, &bytes, .big);
                if (id == 0) {
                    try tcp.writeUntil(self.native.io, self.remote, &bytes, .{ .deadline = tcp.now(self.native.io) + 5000 });
                    last = tcp.now(self.native.io);
                } else {
                    if (!@import("native_contracts.zig").validCancellationId(id)) return error.InvalidCancellation;
                    const written = std.c.write(self.local, &bytes, 8);
                    if (written != 8) return error.ControlUnavailable;
                }
                used = 0;
            }
        }
    }
};
pub const SessionConfig = struct { hubId: []const u8, machineId: []const u8, rexClient: wire.WorkerRexClient, drain: ?*@import("worker.zig").Drain = null };
// Only the native Rex owner calls this after authenticated enrollment and an
// identity-pinned owned tunnel. Broken streams retain the same uncertainty/receipt rules.
pub fn sessionRex(native: Native, config: SessionConfig, implementation: []const u8, journal: []const u8, tunnel: *@import("rex_forward.zig").Tunnel, stop_flag: *std.atomic.Value(bool)) !void {
    if (!try tunnel.alive()) return error.RexForwardUnavailable;
    return sessionLoopback(native, config, implementation, journal, try std.Io.net.IpAddress.parse("127.0.0.1", tunnel.port), stop_flag);
}
// The forwarded tunnel's local end. Tests reach the hub link directly here.
pub fn sessionLoopback(native: Native, config: SessionConfig, implementation: []const u8, journal: []const u8, address: std.Io.net.IpAddress, stop_flag: *std.atomic.Value(bool)) !void {
    const data = try tcp.connect(address);
    defer Native.close(data);
    try tcp.requireLoopback(data);
    try frame.sendHandshake(native.io, data, wire.RemoteLinkHeader{ .version = 1, .channel = .data, .hubId = config.hubId, .machineId = config.machineId });
    const bytes = try frame.receiveHandshake(native.io, data);
    defer a.free(bytes);
    const challenge = try wire.parseRemoteWorkerHello(a, bytes);
    defer challenge.deinit();
    const hello = challenge.value;
    if (!std.mem.eql(u8, hello.hubId, config.hubId) or !std.mem.eql(u8, hello.machineId, config.machineId) or !std.mem.eql(u8, hello.implementation, implementation) or !std.mem.eql(wire.WorkerCapability, hello.capabilities, &capabilities) or !trust.sameRexClient(hello.rexClient, config.rexClient)) return error.RegistrationMismatch;
    try frame.sendHandshake(native.io, data, hello);
    var header: wire.RemoteLinkHeader = .{ .version = 1, .channel = .data, .hubId = config.hubId, .machineId = config.machineId, .connectionId = hello.connectionId };
    try ack(native.io, data, header);
    const control = try tcp.connect(address);
    defer Native.close(control);
    try tcp.requireLoopback(control);
    header.channel = .control;
    try frame.sendHandshake(native.io, control, header);
    try ack(native.io, control, header);
    const clients = try tcp.connect(address);
    defer Native.close(clients);
    try tcp.requireLoopback(clients);
    header.channel = .clients;
    try frame.sendHandshake(native.io, clients, header);
    try ack(native.io, clients, header);
    var listener = try clientListener(native, config.rexClient.socket);
    var listener_owned = true;
    defer if (listener_owned) @import("task_relay.zig").closeLocal(native.io, &listener.server, config.rexClient.socket, listener.inode);
    const pipe = try Native.pipe();
    var owned = true;
    defer if (owned) {
        Native.close(pipe[0]);
        Native.close(pipe[1]);
    };
    const input = try tcp.duplicate(data);
    var input_owned = true;
    defer if (input_owned) Native.close(input);
    const output = try tcp.duplicate(data);
    var output_owned = true;
    defer if (output_owned) Native.close(output);
    var controller: Controller = .{ .native = native, .data = data, .remote = control, .local = pipe[1], .stop_flag = stop_flag };
    const thread = try std.Thread.spawn(.{}, Controller.run, .{&controller});
    owned = false;
    var local_owned = true;
    defer if (local_owned) Native.close(pipe[0]);
    defer {
        controller.done.store(true, .release);
        thread.join();
    }
    const Relay = @import("task_relay.zig").Worker;
    var relay: Relay = .{ .native = native, .socket = clients, .listener = listener.server, .local_path = config.rexClient.socket, .local_inode = listener.inode, .generation = hello.connectionId, .launcher = true, .stopping = &controller.done, .data = data, .control = control };
    const relay_thread = try std.Thread.spawn(.{}, Relay.serve, .{&relay});
    listener_owned = false;
    defer {
        controller.done.store(true, .release);
        tcp.shutdown(clients);
        relay_thread.join();
    }
    input_owned = false;
    output_owned = false;
    local_owned = false;
    std.Io.File.stderr().writeStreamingAll(native.io, "deck: approved launcher relay enabled (assigned independent tasks only)\n") catch {};
    std.Io.File.stderr().writeStreamingAll(native.io, "deck: worker connected (files/bash/Rex task relay; no Pi runtime)\n") catch {};
    @import("worker.zig").serveRemoteTracked(native, input, output, pipe[0], journal, config.machineId, config.rexClient, config.drain);
}
pub const LocalListener = struct { server: std.Io.net.Server, inode: std.Io.File.INode };
pub fn clientListener(native: Native, path: []const u8) !LocalListener {
    const parent = try std.Io.Dir.cwd().statFile(native.io, std.fs.path.dirname(path) orelse return error.UnsafeClientSocket, .{ .follow_symlinks = false });
    if (parent.kind != .directory or parent.permissions.toMode() & 0o077 != 0) return error.UnsafeClientSocket;
    const previous = std.Io.Dir.cwd().statFile(native.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (previous) |s| {
        if (s.kind != .unix_domain_socket) return error.UnsafeClientSocket;
        try std.Io.Dir.cwd().deleteFile(native.io, path);
    }
    var server = try (try std.Io.net.UnixAddress.init(path)).listen(native.io, .{ .kernel_backlog = 8 });
    var inode: ?std.Io.File.INode = null;
    errdefer if (inode) |n| @import("task_relay.zig").closeLocal(native.io, &server, path, n) else server.deinit(native.io);
    const observed = try std.Io.Dir.cwd().statFile(native.io, path, .{ .follow_symlinks = false });
    if (observed.kind != .unix_domain_socket) return error.UnsafeClientSocket;
    inode = observed.inode;
    _ = try Native.fcntl(server.socket.handle, std.posix.F.SETFD, std.posix.FD_CLOEXEC);
    try std.Io.Dir.cwd().setFilePermissions(native.io, path, .fromMode(0o600), .{});
    return .{ .server = server, .inode = inode.? };
}
pub fn run(native: Native, args: []const []const u8) !void {
    if (args.len > 0 and std.mem.eql(u8, args[0], "rex")) return @import("rex_worker.zig").run(native, args[1..]);
    if (args.len != 1 or !std.mem.eql(u8, args[0], "--help")) return error.InvalidArguments;
    try std.Io.File.stdout().writeStreamingAll(native.io,
        \\deck-worker (also available as deck worker):
        \\  rex --directory ABSOLUTE_DIRECTORY --hub REX_HOST --client ABSOLUTE_DECK [--rex ABSOLUTE_REX] [--port 52800]
        \\    Rex API 14+ transport and automatic registration; foreground native worker.
        \\No Pi store, inference, provider login, inbound TCP listener, or effect replay.
        \\
    );
}
