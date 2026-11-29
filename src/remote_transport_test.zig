const std = @import("std");
const wire = @import("generated/contracts.zig");
const Native = @import("native.zig");
const tcp = @import("remote_io.zig");
const Link = @import("remote_link.zig").Link;
const worker = @import("remote_worker.zig");
const io = std.testing.io;
const peer = wire.TailPeer{ .nodeId = "nRegistered", .userId = "1" };
const machine = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const implementation = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
var checks = std.atomic.Value(usize).init(0);
fn verified(_: Native, a: std.mem.Allocator, _: []const u8, address: std.Io.net.IpAddress, _: *std.atomic.Value(bool)) !std.json.Parsed(wire.TailPeer) {
    // The real transport must pass the kernel socket peer, never header data.
    try std.testing.expect(address == .ip4);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &address.ip4.bytes);
    try std.testing.expect(address.getPort() != 0);
    _ = checks.fetchAdd(1, .monotonic);
    return std.json.parseFromSlice(wire.TailPeer, a, "{\"nodeId\":\"nRegistered\",\"userId\":\"1\"}", .{ .allocate = .alloc_always });
}
fn wrongPeer(_: Native, a: std.mem.Allocator, _: []const u8, _: std.Io.net.IpAddress, _: *std.atomic.Value(bool)) !std.json.Parsed(wire.TailPeer) {
    return std.json.parseFromSlice(wire.TailPeer, a, "{\"nodeId\":\"nWrong\",\"userId\":\"1\"}", .{ .allocate = .alloc_always });
}
const Fixture = struct {
    link: *Link,
    address: std.Io.net.IpAddress,
    thread: std.Thread,
    input: tcp.fd_t,
    output: tcp.fd_t,
    control: tcp.fd_t,
    a: std.mem.Allocator,
    clients: ?[2]tcp.fd_t = null,
    client: ?wire.WorkerRexClient = null,
    root: ?[]const u8 = null,
    fn init(a: std.mem.Allocator) !Fixture {
        return initClient(a, null);
    }
    fn initClient(a: std.mem.Allocator, client: ?wire.WorkerRexClient) !Fixture {
        return initCapabilities(a, client, false);
    }
    fn initCapabilities(a: std.mem.Allocator, client: ?wire.WorkerRexClient, mcp: bool) !Fixture {
        return launch(a, client, mcp, false, "hub", false);
    }
    // A loopback Rex link, as automatic enrollment builds it. Every Rex
    // registration pins a task client and the launcher capability.
    fn initRex(a: std.mem.Allocator, hub_id: []const u8) !Fixture {
        const root = try relayTemp(a);
        errdefer std.Io.Dir.cwd().deleteTree(io, root) catch {};
        var fixture = try launch(a, .{ .executable = "/bin/echo", .socket = try std.fs.path.join(a, &.{ root, "client.sock" }) }, false, true, hub_id, true);
        fixture.root = root;
        return fixture;
    }
    fn launch(a: std.mem.Allocator, client: ?wire.WorkerRexClient, mcp: bool, launcher: bool, hub_id: []const u8, rex: bool) !Fixture {
        tcp.ignorePipe();
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        const listener = try address.listen(io, .{ .reuse_address = true });
        const requests = try Native.pipe();
        const response = try Native.pipe();
        const control = try Native.pipe();
        const client_requests = if (client != null) try Native.pipe() else null;
        const client_replies = if (client != null) try Native.pipe() else null;
        const capabilities = worker.configuredCapabilities(client, mcp, launcher);
        const link = try a.create(Link);
        link.* = .{ .native = Native.testing(), .listener = listener, .input = requests[0], .output = response[1], .control = control[0], .clients = if (client_requests) |r| .{ .output = r[1], .input = client_replies.?[0] } else null };
        if (rex) {
            link.rex = .{ .version = 1, .hubId = hub_id, .machineId = machine, .implementation = implementation, .capabilities = capabilities, .rexClient = client.? };
        } else {
            const hosts = try a.alloc(wire.RemoteHost, 1);
            hosts[0] = .{ .machineId = machine, .peer = peer, .client = false, .implementation = implementation, .capabilities = capabilities, .rexClient = client };
            link.registry = .{ .version = 1, .hubId = hub_id, .hosts = hosts };
            link.tailscale = "test-only";
            link.verify = verified;
        }
        const thread = try std.Thread.spawn(.{}, Link.serve, .{link});
        try tcp.nonblock(response[0], true);
        if (client_requests) |r| try tcp.nonblock(r[0], true);
        return .{ .a = a, .link = link, .address = listener.socket.address, .thread = thread, .input = requests[1], .output = response[0], .control = control[1], .clients = if (client_requests) |r| .{ r[0], client_replies.?[1] } else null, .client = client };
    }
    fn deinit(self: *Fixture) void {
        Native.close(self.control);
        Native.close(self.input);
        if (self.clients) |fds| for (fds) |fd| Native.close(fd);
        self.thread.join();
        Native.close(self.output);
        if (self.root) |root| std.Io.Dir.cwd().deleteTree(io, root) catch {};
    }
    fn send(self: *Fixture, bytes: []const u8) !void {
        var header: [4]u8 = undefined;
        std.mem.writeInt(u32, &header, @intCast(bytes.len), .big);
        try tcp.writeAll(io, self.input, &header);
        try tcp.writeAll(io, self.input, bytes);
    }
    fn request(self: *Fixture, id: []const u8, cwd: []const u8, op: []const u8, args: anytype) ![]const u8 {
        return std.json.Stringify.valueAlloc(self.a, .{ .version = 1, .id = id, .machineId = machine, .cwd = cwd, .operation = op, .args = args }, .{});
    }
    fn reply(self: *Fixture) !std.json.Value {
        var reader: tcp.Reader = .{};
        defer reader.deinit();
        const start = tcp.now(io);
        while (tcp.now(io) - start < 5000) {
            if (try reader.read(io, self.output)) |body| {
                const parsed = try std.json.parseFromSlice(std.json.Value, self.a, body, .{ .allocate = .alloc_always });
                return parsed.value.object.get("result").?;
            }
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.TestTimeout;
    }
    fn cancel(self: *Fixture, id: u64) !void {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, id, .big);
        try tcp.writeAll(io, self.control, &bytes);
    }
};
const Runner = struct {
    address: std.Io.net.IpAddress,
    journal: []const u8,
    // Set for a loopback Rex link; null drives the registry link.
    link: ?*Link = null,
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    error_seen: ?anyerror = null,
    client: ?wire.WorkerRexClient = null,
    hub_id: []const u8 = "hub",
    mcp: ?[]const u8 = null,
    launcher: bool = false,
    native: ?Native = null,
    fn rex(fixture: *const Fixture, journal: []const u8) Runner {
        return .{ .address = fixture.address, .journal = journal, .link = fixture.link, .client = fixture.client, .hub_id = fixture.link.rex.?.hubId.?, .launcher = true };
    }
    fn run(self: *Runner) void {
        const native = self.native orelse Native.testing();
        (if (self.link != null)
            worker.sessionLoopback(native, .{ .hubId = self.hub_id, .machineId = machine, .rexClient = self.client, .launcher = self.launcher }, implementation, self.journal, self.address, &self.stop, null)
        else
            worker.session(native, .{ .version = 1, .hubId = self.hub_id, .machineId = machine, .hubPeer = peer, .hubAddress = "test-injected-address", .rexClient = self.client, .mcp = self.mcp, .launcher = if (self.launcher) true else null }, implementation, "test-only", self.journal, self.address, verified, &self.stop)) catch |err| {
            self.error_seen = err;
        };
    }
    fn start(self: *Runner) !void {
        const previous = checks.load(.monotonic);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        const start_time = tcp.now(io);
        while (if (self.link) |link| !link.connected.load(.acquire) else checks.load(.monotonic) < previous + (if (self.client != null) @as(usize, 6) else 4)) {
            if (tcp.now(io) - start_time > 5000) return error.TestTimeout;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }
    fn end(self: *Runner) void {
        self.stop.store(true, .release);
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
            // A restart must not mistake the old generation for its own.
            if (self.link) |link| {
                const start_time = tcp.now(io);
                while (link.connected.load(.acquire) and tcp.now(io) - start_time < 5000) io.sleep(.fromMilliseconds(10), .awake) catch return;
            }
        }
    }
};
fn waitFile(dir: std.Io.Dir, name: []const u8) !void {
    const start = tcp.now(io);
    while (tcp.now(io) - start < 5000) {
        dir.access(io, name, .{}) catch {
            try io.sleep(.fromMilliseconds(10), .awake);
            continue;
        };
        return;
    }
    return error.TestTimeout;
}
const Fake = struct {
    data: tcp.fd_t,
    control: tcp.fd_t,
    clients: ?tcp.fd_t = null,
    fn connect(fixture: *Fixture) !Fake {
        const data = try tcp.connect(fixture.address);
        errdefer Native.close(data);
        try tcp.send(io, data, wire.RemoteLinkHeader{ .version = 1, .channel = .data, .hubId = "hub", .machineId = machine });
        const challenge_bytes = try tcp.receive(io, data);
        defer tcp.a.free(challenge_bytes);
        const challenge = try wire.parseRemoteWorkerHello(fixture.a, challenge_bytes);
        try tcp.send(io, data, challenge.value);
        const ack = try tcp.receive(io, data);
        defer tcp.a.free(ack);
        const control = try tcp.connect(fixture.address);
        errdefer Native.close(control);
        try tcp.send(io, control, wire.RemoteLinkHeader{ .version = 1, .channel = .control, .hubId = "hub", .machineId = machine, .connectionId = challenge.value.connectionId });
        const control_ack = try tcp.receive(io, control);
        defer tcp.a.free(control_ack);
        if (fixture.clients == null) return .{ .data = data, .control = control };
        const clients = try tcp.connect(fixture.address);
        errdefer Native.close(clients);
        try tcp.send(io, clients, wire.RemoteLinkHeader{ .version = 1, .channel = .clients, .hubId = "hub", .machineId = machine, .connectionId = challenge.value.connectionId });
        const clients_ack = try tcp.receive(io, clients);
        defer tcp.a.free(clients_ack);
        return .{ .data = data, .control = control, .clients = clients };
    }
    fn close(self: Fake) void {
        tcp.shutdown(self.data);
        tcp.shutdown(self.control);
        Native.close(self.data);
        Native.close(self.control);
        if (self.clients) |fd| {
            tcp.shutdown(fd);
            Native.close(fd);
        }
    }
};

test "MCP routes only through explicit capability and assigned worker, retaining exact results across reconnect" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDir(io, "ops", .default_dir);
    const journal = try std.fs.path.join(a, &.{ cwd, "ops" });
    var config = try @import("mcp_fixture.zig").create(a, tmp.dir, machine);
    defer config.deinit();
    const config_path = try tmp.dir.realPathFileAlloc(io, "mcp.json", a);
    const tool = config.public.profiles[0].tools[0];
    const schema_hash = @import("mcp_profiles.zig").toolHash(tool);
    const plan = try std.json.Stringify.valueAlloc(a, wire.McpCallPlan{ .version = 1, .profileId = "fixture", .revision = config.public.profiles[0].revision, .tool = tool.name, .schemaHash = &schema_hash, .conversationId = "1", .taskMachineId = machine, .grantRevision = 1, .argumentsJSON = "{}" }, .{});
    var fixture = try Fixture.initCapabilities(a, null, true);
    defer fixture.deinit();
    const request = try fixture.request("42", cwd, "mcp_call", .{ .plan = plan });
    const exact = try std.mem.concat(a, u8, &.{ "\n ", request, "\n" });
    try fixture.send(exact);
    try std.testing.expectEqualStrings("offline", (try fixture.reply()).object.get("code").?.string);
    const lost = try Fake.connect(&fixture);
    try fixture.send(exact);
    const delivered = try tcp.receive(io, lost.data);
    defer tcp.a.free(delivered);
    try std.testing.expectEqualStrings(exact, delivered);
    var journal_dir = try tmp.dir.openDir(io, "ops", .{});
    defer journal_dir.close(io);
    const parsed = try @import("native_contracts.zig").parseRequest(a, delivered);
    var cancelled = std.atomic.Value(bool).init(false);
    _ = try @import("mcp_operation.zig").operation(Native.testing(), a, journal_dir, machine, delivered, parsed.value, &cancelled, &config, false);
    lost.close();
    try std.testing.expectEqualStrings("effect_uncertain", (try fixture.reply()).object.get("code").?.string);
    var runner: Runner = .{ .address = fixture.address, .journal = journal, .mcp = config_path };
    defer runner.end();
    try runner.start();
    try fixture.send(exact);
    const result = try fixture.reply();
    try std.testing.expectEqualStrings("mcp_result", result.object.get("code").?.string);
    try std.testing.expectEqualStrings("x", try tmp.dir.readFileAlloc(io, "counter", a, .limited(100)));
    const name = try std.fs.path.join(a, &.{ journal, "42.json" });
    const receipt = try std.Io.Dir.cwd().readFileAlloc(io, name, a, .limited(65536));
    runner.end();
    var next: Runner = .{ .address = fixture.address, .journal = journal, .mcp = config_path };
    defer next.end();
    try next.start();
    try fixture.send(exact);
    try std.testing.expect(@import("mcp_schema.zig").equal(result, try fixture.reply()));
    try std.testing.expectEqualStrings(receipt, try std.Io.Dir.cwd().readFileAlloc(io, name, a, .limited(65536)));
    try fixture.send(request);
    try std.testing.expectEqualStrings("conflict", (try fixture.reply()).object.get("code").?.string);
    try std.testing.expectEqualStrings("x", try tmp.dir.readFileAlloc(io, "counter", a, .limited(100)));
    // A connected legacy worker cannot receive MCP merely because it handles files/bash.
    var legacy = try Fixture.init(a);
    defer legacy.deinit();
    const fake = try Fake.connect(&legacy);
    defer fake.close();
    try legacy.send(request);
    try std.testing.expectEqualStrings("offline", (try legacy.reply()).object.get("code").?.string);
    try tcp.nonblock(fake.data, true);
    var reader: tcp.Reader = .{};
    defer reader.deinit();
    try std.testing.expectEqual(null, try reader.read(io, fake.data));
    var third = try Fixture.initCapabilities(a, null, true);
    defer third.deinit();
    const third_peer = try Fake.connect(&third);
    defer third_peer.close();
    var foreign = try wire.parseMcpCallPlan(a, plan);
    foreign.value.taskMachineId = "cccccccccccccccccccccccccccccccc";
    const foreign_plan = try std.json.Stringify.valueAlloc(a, foreign.value, .{});
    try third.send(try third.request("43", cwd, "mcp_call", .{ .plan = foreign_plan }));
    try std.testing.expectEqualStrings("offline", (try third.reply()).object.get("code").?.string);
    try tcp.nonblock(third_peer.data, true);
    var third_reader: tcp.Reader = .{};
    defer third_reader.deinit();
    try std.testing.expectEqual(null, try third_reader.read(io, third_peer.data));
}

test "link inventory is a hub-local bounded observation, never a worker effect" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture = try Fixture.initRex(a, "hub");
    defer fixture.deinit();
    const probe = try fixture.request("9223372036854775808", "/", "link_status", wire.NativeArguments{});
    try fixture.send(probe);
    const offline = try fixture.reply();
    try std.testing.expectEqualStrings("link_status", offline.object.get("code").?.string);
    try std.testing.expectEqualStrings("offline", offline.object.get("output").?.string);
    const fake = try Fake.connect(&fixture);
    defer fake.close();
    try fixture.send(try fixture.request("9223372036854775809", "/", "link_status", wire.NativeArguments{}));
    const online = try fixture.reply();
    try std.testing.expectEqualStrings("connected", online.object.get("output").?.string);
    try std.testing.expect(online.object.get("ok").?.bool);
    try tcp.nonblock(fake.data, true);
    var reader: tcp.Reader = .{};
    defer reader.deinit();
    try std.testing.expectEqual(null, try reader.read(io, fake.data));
}

test "remote sockets preserve exact receipts across lost replies and explicit reconnect retry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDir(io, "ops", .default_dir);
    const journal_path = try std.fs.path.join(a, &.{ cwd, "ops" });
    var journal = try tmp.dir.openDir(io, "ops", .{});
    defer journal.close(io);
    var fixture = try Fixture.initRex(a, "hub");
    defer fixture.deinit();
    const write = try fixture.request("1", cwd, "write", .{ .path = "file", .content = "once" });
    const exact = try std.mem.concat(a, u8, &.{ "\n ", write, "\n" });
    try fixture.send(exact);
    try std.testing.expectEqualStrings("offline", (try fixture.reply()).object.get("code").?.string);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "file", .{}));
    const fake = try Fake.connect(&fixture);
    try fixture.send(exact);
    const received = try tcp.receive(io, fake.data);
    defer tcp.a.free(received);
    try std.testing.expectEqualStrings(exact, received);
    _ = try @import("worker.zig").operation(Native.testing(), a, journal, machine, received);
    // Accepted effect and retained receipt, but no result sent across the link.
    fake.close();
    try std.testing.expectEqualStrings("effect_uncertain", (try fixture.reply()).object.get("code").?.string);
    const receipt = try journal.readFileAlloc(io, "1.json", a, .limited(4096));
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "external" });
    var runner = Runner.rex(&fixture, journal_path);
    defer runner.end();
    try runner.start();
    // Reconnection alone does not replay any accepted request.
    try io.sleep(.fromMilliseconds(1200), .awake);
    try std.testing.expectEqualStrings("external", try tmp.dir.readFileAlloc(io, "file", a, .limited(1024)));
    try fixture.send(exact);
    try std.testing.expect((try fixture.reply()).object.get("ok").?.bool);
    try std.testing.expectEqualStrings(receipt, try journal.readFileAlloc(io, "1.json", a, .limited(4096)));
    try std.testing.expectEqualStrings("external", try tmp.dir.readFileAlloc(io, "file", a, .limited(1024)));
    try fixture.send(write);
    try std.testing.expectEqualStrings("conflict", (try fixture.reply()).object.get("code").?.string);
    try fixture.send(try fixture.request("2", cwd, "edit", .{ .path = "file", .oldText = "external", .newText = "edited" }));
    try std.testing.expect((try fixture.reply()).object.get("ok").?.bool);
    try fixture.send(try fixture.request("3", cwd, "read", .{ .path = "file" }));
    try std.testing.expectEqualStrings("edited", (try fixture.reply()).object.get("output").?.string);
    const uncertain = try fixture.request("4", cwd, "write", .{ .path = "file", .content = "must not repeat" });
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(uncertain, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    const accepted = try std.fmt.allocPrint(a, "{{\"hash\":\"{s}\",\"result\":null}}", .{hex});
    try journal.writeFile(io, .{ .sub_path = "4.json", .data = accepted });
    try fixture.send(uncertain);
    try std.testing.expectEqualStrings("effect_uncertain", (try fixture.reply()).object.get("code").?.string);
    try std.testing.expectEqualStrings(accepted, try journal.readFileAlloc(io, "4.json", a, .limited(4096)));
    try std.testing.expectEqualStrings("edited", try tmp.dir.readFileAlloc(io, "file", a, .limited(1024)));
    runner.end();
    try std.testing.expect(runner.error_seen == null);
}

test "remote cancellation drains bash independently and another host survives disconnect" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDir(io, "ops1", .default_dir);
    try tmp.dir.createDir(io, "ops2", .default_dir);
    var first = try Fixture.initRex(a, "hub");
    defer first.deinit();
    var second = try Fixture.initRex(a, "hub");
    defer second.deinit();
    var one = Runner.rex(&first, try std.fs.path.join(a, &.{ cwd, "ops1" }));
    defer one.end();
    try one.start();
    var two = Runner.rex(&second, try std.fs.path.join(a, &.{ cwd, "ops2" }));
    defer two.end();
    try two.start();
    try first.send(try first.request("10", cwd, "bash", .{ .command = "touch started; sleep 30; touch escaped", .timeout = 60 }));
    try waitFile(tmp.dir, "started");
    try first.cancel(10);
    try std.testing.expectEqualStrings("cancelled", (try first.reply()).object.get("code").?.string);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "escaped", .{}));
    try first.send(try first.request("11", cwd, "bash", .{ .command = "touch started2; sleep 30; touch escaped2", .timeout = 60 }));
    try waitFile(tmp.dir, "started2");
    one.end();
    try std.testing.expectEqualStrings("effect_uncertain", (try first.reply()).object.get("code").?.string);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "escaped2", .{}));
    try second.send(try second.request("1", cwd, "write", .{ .path = "second", .content = "still connected" }));
    try std.testing.expect((try second.reply()).object.get("ok").?.bool);
    try std.testing.expectEqualStrings("still connected", try tmp.dir.readFileAlloc(io, "second", a, .limited(1024)));
    try first.send(try first.request("12", cwd, "write", .{ .path = "offline", .content = "no" }));
    try std.testing.expectEqualStrings("offline", (try first.reply()).object.get("code").?.string);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "offline", .{}));
}

test "remote invalid and duplicate connection traffic cannot replace a live generation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture = try Fixture.initRex(a, "hub");
    defer fixture.deinit();
    // A wrong implementation closes only the attempted connection.
    const invalid = try tcp.connect(fixture.address);
    defer Native.close(invalid);
    try tcp.send(io, invalid, wire.RemoteLinkHeader{ .version = 1, .channel = .data, .hubId = "hub", .machineId = machine });
    const bytes = try tcp.receive(io, invalid);
    defer tcp.a.free(bytes);
    const hello = try wire.parseRemoteWorkerHello(a, bytes);
    var changed = hello.value;
    changed.implementation = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc";
    try tcp.send(io, invalid, changed);
    try std.testing.expectError(error.EndOfStream, tcp.receive(io, invalid));
    const fake = try Fake.connect(&fixture);
    defer fake.close();
    const duplicate = try tcp.connect(fixture.address);
    defer Native.close(duplicate);
    // Do not replace the active generation, even for the registered peer.
    try std.testing.expectError(error.EndOfStream, tcp.receive(io, duplicate));
    try fixture.send(try fixture.request("1", "/tmp", "read", .{ .path = "never-read" }));
    const request = try tcp.receive(io, fake.data);
    defer tcp.a.free(request);
    // A wrong-id result is not passed to Pi and permanently fences this socket.
    try tcp.send(io, fake.data, .{ .version = 1, .id = "999", .result = .{ .ok = true, .output = "PRIVATE_BAD_REPLY" } });
    const outcome = try fixture.reply();
    try std.testing.expectEqualStrings("effect_uncertain", outcome.object.get("code").?.string);
    try std.testing.expect(std.mem.indexOf(u8, outcome.object.get("output").?.string, "PRIVATE") == null);
    try fixture.send(try fixture.request("2", "/tmp", "read", .{ .path = "never-read" }));
    try std.testing.expectEqualStrings("offline", (try fixture.reply()).object.get("code").?.string);
}

test "remote cancellation remains live while result pipes are saturated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDir(io, "ops", .default_dir);
    var fixture = try Fixture.initRex(a, "hub");
    defer fixture.deinit();
    var runner = Runner.rex(&fixture, try std.fs.path.join(a, &.{ cwd, "ops" }));
    defer runner.end();
    try runner.start();
    const large = try a.alloc(u8, 64000);
    @memset(large, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "large", .data = large });
    try fixture.send(try fixture.request("40", cwd, "bash", .{ .command = "touch saturated-start; sleep 30; touch saturated-escaped", .timeout = 60 }));
    try waitFile(tmp.dir, "saturated-start");
    for (41..60) |id| try fixture.send(try fixture.request(try std.fmt.allocPrint(a, "{d}", .{id}), cwd, "read", .{ .path = "large" }));
    // Deliberately never read Pi's result pipe until cancellation is durably
    // observed at the worker. Neither data nor result backpressure may starve it.
    try io.sleep(.fromMilliseconds(200), .awake);
    try fixture.cancel(40);
    const start = tcp.now(io);
    while (true) {
        const bytes = try tmp.dir.readFileAlloc(io, "ops/40.json", a, .limited(4096));
        const receipt = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
        if (receipt.value.object.get("result")) |result| if (result == .object) {
            try std.testing.expectEqualStrings("cancelled", result.object.get("code").?.string);
            break;
        };
        if (tcp.now(io) - start > 5000) return error.TestTimeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "saturated-escaped", .{}));
    for (0..20) |_| _ = try fixture.reply();
}

test "native hub registration supervisor inherits only worker pipe ends into its runtime child" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDir(io, "ops", .default_dir);
    const path = try std.fs.path.join(a, &.{ cwd, "registry.json" });
    const hosts = [_]wire.RemoteHost{.{ .machineId = machine, .peer = peer, .client = false, .implementation = implementation, .capabilities = &worker.capabilities, .listen = "100.64.0.1:52901" }};
    const registry = try std.json.Stringify.valueAlloc(a, wire.RemoteRegistry{ .version = 1, .hubId = "hub", .hosts = &hosts }, .{});
    const file = try tmp.dir.createFile(io, "registry.json", .{ .permissions = .fromMode(0o600) });
    try file.writeStreamingAll(io, registry);
    file.close(io);
    const Loopback = struct {
        fn bind(native: Native, original: std.Io.net.IpAddress) !std.Io.net.Server {
            try std.testing.expectEqual(@as(u16, 52901), original.getPort());
            return (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(native.io, .{});
        }
    };
    const Hub = @import("remote_hub.zig").Hub;
    try std.testing.expectError(error.InvalidWorkerRegistration, Hub.initUsing(Native.testing(), path, "test-only", machine, Loopback.bind));
    var hub = try Hub.initUsing(Native.testing(), path, "test-only", "cccccccccccccccccccccccccccccccc", Loopback.bind);
    defer hub.deinit();
    hub.links.items[0].verify = verified;
    try hub.start();
    var runner: Runner = .{ .address = hub.links.items[0].listener.socket.address, .journal = try std.fs.path.join(a, &.{ cwd, "ops" }) };
    defer runner.end();
    try runner.start();
    const config = try hub.json();
    defer tcp.a.free(config);
    const script =
        \\const fs=require('node:fs'),{Socket}=require('node:net'); const route=JSON.parse(process.argv[1]).hosts[0];
        \\for(const fd of [route.readFd,route.writeFd,route.controlFd]) { if(!fs.fstatSync(fd).isFIFO()) process.exit(2); }
        \\const input=new Socket({fd:route.readFd,readable:true,writable:false});
        \\const output=new Socket({fd:route.writeFd,readable:false,writable:true});
        \\const control=new Socket({fd:route.controlFd,readable:false,writable:true});
        \\for(const stream of [input,output,control])stream.on('error',()=>process.exit(3));
        \\let bytes=Buffer.alloc(0);input.on('data',chunk=>{bytes=Buffer.concat([bytes,chunk]);if(bytes.length>=4){const n=bytes.readUInt32BE(0);if(n>1024*1024)process.exit(4);if(bytes.length===n+4){process.stdout.write(bytes.subarray(4));input.destroy();output.destroy();control.destroy();}}});
        \\const body=Buffer.from(JSON.stringify({version:1,id:'1',machineId:route.machineId,cwd:process.argv[2],operation:'write',args:{path:'inherited',content:'remote'}}));
        \\const header=Buffer.alloc(4);header.writeUInt32BE(body.length);output.write(Buffer.concat([header,body]));
    ;
    var child = try std.process.spawn(io, .{ .argv = &.{ "node", "-e", script, config, cwd }, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe, .inherit_files = hub.inherit.items });
    defer {
        if (child.id != null) child.kill(io);
        Native.closeStreams(io, &child);
    }
    hub.closeChildEnds();
    const output = try Native.readAll(io, child.stdout.?, a, 4096);
    const term = try child.wait(io);
    child.id = null;
    try std.testing.expect(term == .exited and term.exited == 0);
    const reply = try wire.parseNativeResponse(a, output);
    try std.testing.expect(reply.value.result.?.ok);
    try std.testing.expectEqualStrings("remote", try tmp.dir.readFileAlloc(io, "inherited", a, .limited(1024)));
}

test "network frame deadlines are absolute despite partial progress" {
    tcp.ignorePipe();
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const client = try tcp.connect(listener.socket.address);
    defer Native.close(client);
    const server = try listener.accept(io);
    defer server.close(io);
    const Dribble = struct {
        fn run(fd: tcp.fd_t) void {
            for (0..3) |_| {
                io.sleep(.fromMilliseconds(40), .awake) catch return;
                _ = std.c.send(fd, "x", 1, std.posix.MSG.DONTWAIT);
            }
        }
    };
    const thread = try std.Thread.spawn(.{}, Dribble.run, .{server.socket.handle});
    defer thread.join();
    var bytes: [32]u8 = undefined;
    try std.testing.expectError(error.FrameTimeout, tcp.readUntil(io, client, &bytes, tcp.now(io) + 70));
}

test "remote peer mismatch refuses before any handshake authority or native effect" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture = try Fixture.init(a);
    defer fixture.deinit();
    var stop_flag = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.PeerIdentityMismatch, worker.session(Native.testing(), .{ .version = 1, .hubId = "hub", .machineId = machine, .hubPeer = peer, .hubAddress = "test-only" }, implementation, "test-only", "/unused", fixture.address, wrongPeer, &stop_flag));
    try fixture.send(try fixture.request("1", "/tmp", "write", .{ .path = "must-not-run", .content = "no" }));
    try std.testing.expectEqualStrings("offline", (try fixture.reply()).object.get("code").?.string);
}

fn relayTemp(a: std.mem.Allocator) ![]const u8 {
    var random: [8]u8 = undefined;
    io.random(&random);
    const name = try std.fmt.allocPrint(a, "dcr-{s}", .{std.fmt.bytesToHex(random, .lower)});
    const root = try std.fs.path.join(a, &.{ Native.testing().environ.getPosix("TMPDIR") orelse "/tmp", name });
    try std.Io.Dir.cwd().createDir(io, root, .fromMode(0o700));
    return root;
}
fn clientConnect(path: []const u8) !std.Io.net.Stream {
    const address = try std.Io.net.UnixAddress.init(path);
    const deadline = tcp.now(io) + 5000;
    while (tcp.now(io) < deadline) {
        const stream = address.connect(io) catch {
            try io.sleep(.fromMilliseconds(10), .awake);
            continue;
        };
        errdefer stream.close(io);
        try tcp.nonblock(stream.socket.handle, true);
        return stream;
    }
    return error.TestTimeout;
}
fn relayRequest(a: std.mem.Allocator, fd: tcp.fd_t) !std.json.Parsed(wire.TaskRelayFrame) {
    var reader: tcp.Reader = .{};
    defer reader.deinit();
    const deadline = tcp.now(io) + 5000;
    while (tcp.now(io) < deadline) {
        if (try reader.read(io, fd)) |bytes| return std.json.parseFromSlice(wire.TaskRelayFrame, a, bytes, .{ .allocate = .alloc_always });
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestTimeout;
}
fn relayReply(a: std.mem.Allocator, fd: tcp.fd_t, request: wire.TaskRelayFrame, body: []const u8) !void {
    var reply = request;
    reply.body = body;
    const bytes = try std.json.Stringify.valueAlloc(a, reply, .{});
    defer a.free(bytes);
    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, @intCast(bytes.len), .big);
    try tcp.writeAll(io, fd, &header);
    try tcp.writeAll(io, fd, bytes);
}
test "verified third channel relays exact task calls; detach/reconnect never replays and stale results cannot reach successors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const journal = try tmp.dir.realPathFileAlloc(io, ".", a);
    var fixture = try Fixture.initRex(a, "hub");
    defer fixture.deinit();
    const client = fixture.client.?;
    var runner = Runner.rex(&fixture, journal);
    defer runner.end();
    try runner.start();
    const local = try clientConnect(client.socket);
    defer local.close(io);
    const scope: wire.TaskClientScope = .{ .hubId = "12345678-1234-1234-1234-123456789abc", .chatId = "17", .allocationId = "12345678-1234-1234-1234-123456789abc", .blockId = "block:12345678-1234-1234-1234-123456789abc" };
    // A full local frame that cannot fit the larger network envelope is refused
    // locally; it must not fence native effects or other task clients.
    const empty = try std.json.Stringify.valueAlloc(a, wire.TaskClientRequest{ .scope = scope, .body = "" }, .{});
    const large = try a.alloc(u8, tcp.cap - empty.len);
    @memset(large, 'x');
    const oversized = try clientConnect(client.socket);
    defer oversized.close(io);
    const large_frame = try std.json.Stringify.valueAlloc(a, wire.TaskClientRequest{ .scope = scope, .body = large }, .{});
    try std.testing.expectEqual(tcp.cap, large_frame.len);
    var large_header: [4]u8 = undefined;
    std.mem.writeInt(u32, &large_header, @intCast(large_frame.len), .big);
    const deadline = tcp.now(io) + 5000;
    try tcp.writeUntil(io, oversized.socket.handle, &large_header, deadline);
    try tcp.writeUntil(io, oversized.socket.handle, large_frame, deadline);
    var eof: [1]u8 = undefined;
    try std.testing.expectError(error.EndOfStream, tcp.readUntil(io, oversized.socket.handle, &eof, tcp.now(io) + 5000));
    const original = " \n{\"version\":1,\"id\":\"command\",\"command\":\"admit\",\"args\":{\"text\":\" exact 🧪 bytes \",\"requestId\":\"saved\"}}\n";
    try tcp.send(io, local.socket.handle, wire.TaskClientRequest{ .scope = scope, .body = original });
    const first = try relayRequest(a, fixture.clients.?[0]);
    try std.testing.expectEqualStrings(original, first.value.body);
    // Fill all eight client correlations without releasing a hub reply.
    var additional: std.ArrayList(struct { stream: std.Io.net.Stream, request: wire.TaskRelayFrame }) = .empty;
    defer {
        for (additional.items) |item| item.stream.close(io);
        additional.deinit(a);
    }
    for (0..7) |_| {
        const stream = try clientConnect(client.socket);
        errdefer stream.close(io);
        try tcp.send(io, stream.socket.handle, wire.TaskClientRequest{ .scope = scope, .body = "{\"read\":true}" });
        const request = try relayRequest(a, fixture.clients.?[0]);
        try additional.append(a, .{ .stream = stream, .request = request.value });
    }
    // Independent effects/control still work with client capacity exhausted.
    try fixture.send(try fixture.request("1", journal, "write", .{ .path = "parallel", .content = "native" }));
    try std.testing.expect((try fixture.reply()).object.get("ok").?.bool);
    const wrong_client = try std.json.Stringify.valueAlloc(a, wire.RexAllocationPlan{ .executable = "/bin/sh", .server = "unix:///tmp/not-contacted.sock", .hostId = scope.hubId, .instanceId = scope.hubId, .client = "/bin/false", .workerSocket = client.socket, .port = 52800, .hubId = scope.hubId, .chatId = scope.chatId, .label = "test", .allocationId = scope.allocationId }, .{});
    try fixture.send(try fixture.request("2", journal, "rex_allocate", .{ .plan = wrong_client }));
    try std.testing.expectEqualStrings("invalid", (try fixture.reply()).object.get("code").?.string);
    try fixture.send(try fixture.request("3", journal, "bash", .{ .command = "sleep 20", .timeout = 30 }));
    try fixture.cancel(3);
    try std.testing.expectEqualStrings("cancelled", (try fixture.reply()).object.get("code").?.string);
    for (additional.items) |item| {
        try relayReply(a, fixture.clients.?[1], item.request, "{\"read\":true}");
        const result = try tcp.receive(io, item.stream.socket.handle);
        tcp.a.free(result);
    }
    runner.end();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, client.socket, .{ .follow_symlinks = false }));
    // Cleanup owns the original inode, not a later socket or regular-file replacement.
    for ([_]bool{ false, true }) |replace_socket| {
        var abandoned = try (try std.Io.net.UnixAddress.init(client.socket)).listen(io, .{ .kernel_backlog = 1 });
        var abandoned_owned = true;
        defer if (abandoned_owned) abandoned.deinit(io);
        const inode = (try std.Io.Dir.cwd().statFile(io, client.socket, .{ .follow_symlinks = false })).inode;
        try std.Io.Dir.cwd().deleteFile(io, client.socket);
        var replacement: ?std.Io.net.Server = null;
        defer if (replacement) |*server| server.deinit(io);
        if (replace_socket) replacement = try (try std.Io.net.UnixAddress.init(client.socket)).listen(io, .{ .kernel_backlog = 1 }) else try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = client.socket, .data = "replacement" });
        const replaced = try std.Io.Dir.cwd().statFile(io, client.socket, .{ .follow_symlinks = false });
        if (replace_socket) try std.testing.expect(replaced.inode != inode);
        @import("task_relay.zig").closeLocal(io, &abandoned, client.socket, inode);
        abandoned_owned = false;
        try std.testing.expectEqual(replaced.inode, (try std.Io.Dir.cwd().statFile(io, client.socket, .{ .follow_symlinks = false })).inode);
        try std.Io.Dir.cwd().deleteFile(io, client.socket);
    }
    var dead: [1]u8 = undefined;
    try std.testing.expectError(error.EndOfStream, tcp.readUntil(io, local.socket.handle, &dead, tcp.now(io) + 1000));
    runner.stop.store(false, .release);
    try runner.start();
    const next = try clientConnect(client.socket);
    defer next.close(io);
    // The old original command may have committed at Pi. Its late reply must be
    // consumed as old evidence, never sent to the new generation or re-executed.
    try relayReply(a, fixture.clients.?[1], first.value, "{\"old\":true}");
    try tcp.send(io, next.socket.handle, wire.TaskClientRequest{ .scope = scope, .body = "{\"read\":true}" });
    const second = try relayRequest(a, fixture.clients.?[0]);
    try std.testing.expectEqualStrings("{\"read\":true}", second.value.body);
    try std.testing.expect(!std.mem.eql(u8, first.value.connectionId, second.value.connectionId));
    try std.testing.expect(!std.mem.eql(u8, first.value.id, second.value.id));
    try relayReply(a, fixture.clients.?[1], second.value, "{\"new\":true}");
    const response = try tcp.receive(io, next.socket.handle);
    defer tcp.a.free(response);
    try std.testing.expectEqualStrings("{\"new\":true}", response);
    // A forged response scope fences this host instead of delivering other-task data.
    const forged_client = try clientConnect(client.socket);
    defer forged_client.close(io);
    try tcp.send(io, forged_client.socket.handle, wire.TaskClientRequest{ .scope = scope, .body = "{\"read\":true}" });
    var third = (try relayRequest(a, fixture.clients.?[0])).value;
    third.scope.?.chatId = "18";
    try relayReply(a, fixture.clients.?[1], third, "{\"private\":true}");
    try std.testing.expectError(error.EndOfStream, tcp.readUntil(io, forged_client.socket.handle, &dead, tcp.now(io) + 5000));
}

test "opt-in isolated Rex uses inherited client routes through actual verified worker sockets" {
    const native = Native.testing();
    if (native.environ.getPosix("DECK_TEST_REX") == null) return error.SkipZigTest;
    const binary = native.environ.getPosix("DECK_TEST_BINARY") orelse return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try relayTemp(a);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);
    try dir.createDir(io, "worker", .fromMode(0o700));
    try dir.createDir(io, "ops", .fromMode(0o700));
    const entry = "runtime/dist/task-relay.test.fixture.js";
    var bootstrap = try std.process.spawn(io, .{ .argv = &.{ "node", entry, "init", root }, .stdin = .ignore, .stdout = .pipe, .stderr = .inherit });
    defer {
        if (bootstrap.id != null) bootstrap.kill(io);
        Native.closeStreams(io, &bootstrap);
    }
    const id_bytes = try Native.readAll(io, bootstrap.stdout.?, a, 512);
    const term = try bootstrap.wait(io);
    bootstrap.id = null;
    try std.testing.expect(term == .exited and term.exited == 0);
    const hub_id = std.mem.trim(u8, id_bytes, "\r\n");
    try std.testing.expect(wire.validRexUuid(.{ .string = hub_id }));
    const client: wire.WorkerRexClient = .{ .executable = binary, .socket = try std.fs.path.join(a, &.{ root, "worker", "client.sock" }) };
    const hosts = [_]wire.RemoteHost{.{ .machineId = machine, .peer = peer, .client = false, .implementation = implementation, .capabilities = worker.configuredCapabilities(client, false, true), .rexClient = client, .listen = "100.64.0.1:52901" }};
    const registry = try std.json.Stringify.valueAlloc(a, wire.RemoteRegistry{ .version = 1, .hubId = hub_id, .hosts = &hosts }, .{});
    const file = try dir.createFile(io, "registry.json", .{ .permissions = .fromMode(0o600) });
    try file.writeStreamingAll(io, registry);
    file.close(io);
    const Loopback = struct {
        fn bind(n: Native, _: std.Io.net.IpAddress) !std.Io.net.Server {
            return (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(n.io, .{});
        }
    };
    var hub = try @import("remote_hub.zig").Hub.initUsing(native, try std.fs.path.join(a, &.{ root, "registry.json" }), "test-only", "cccccccccccccccccccccccccccccccc", Loopback.bind);
    defer hub.deinit();
    hub.links.items[0].verify = verified;
    try hub.start();
    var worker_env = try native.environ.createMap(a);
    try worker_env.put("PATH", try std.fmt.allocPrint(a, "{s}/bin:{s}", .{ root, native.environ.getPosix("PATH") orelse "/usr/bin:/bin" }));
    const worker_block = try worker_env.createPosixBlock(a, .{});
    var runner: Runner = .{ .address = hub.links.items[0].listener.socket.address, .journal = try std.fs.path.join(a, &.{ root, "ops" }), .client = client, .hub_id = hub_id, .launcher = true, .native = .{ .io = io, .environ = .{ .block = worker_block } } };
    defer runner.end();
    try runner.start();
    const config = try hub.json();
    defer tcp.a.free(config);
    var child = try std.process.spawn(io, .{ .argv = &.{ "node", entry, "run", root, config }, .stdin = .ignore, .stdout = .pipe, .stderr = .inherit, .inherit_files = hub.inherit.items });
    defer {
        if (child.id) |pid| {
            std.posix.kill(pid, .TERM) catch {};
            _ = child.wait(io) catch {};
            child.id = null;
        }
        Native.closeStreams(io, &child);
    }
    hub.closeChildEnds();
    try waitFile(dir, "disconnect");
    runner.end();
    try waitFile(dir, "can-reconnect");
    runner.stop.store(false, .release);
    try runner.start();
    try dir.writeFile(io, .{ .sub_path = "reconnected", .data = "" });
    const output = try Native.readAll(io, child.stdout.?, a, 4096);
    const finished = try child.wait(io);
    child.id = null;
    try std.testing.expect(finished == .exited and finished.exited == 0);
    try std.testing.expectEqualStrings("verified native relay/Rex acceptance passed\n", output);
}

test "the worker independently refuses a wrong peer on its third socket before publishing a local client endpoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const client: wire.WorkerRexClient = .{ .executable = "/bin/echo", .socket = "/tmp/deck-must-not-listen/client.sock" };
    var fixture = try Fixture.initClient(a, client);
    defer fixture.deinit();
    const Third = struct {
        var count = std.atomic.Value(usize).init(0);
        fn verify(n: Native, alloc: std.mem.Allocator, path: []const u8, address: std.Io.net.IpAddress, stop_flag: *std.atomic.Value(bool)) !std.json.Parsed(wire.TailPeer) {
            const seen = try verified(n, alloc, path, address, stop_flag);
            if (count.fetchAdd(1, .monotonic) == 2) {
                seen.deinit();
                return wrongPeer(n, alloc, path, address, stop_flag);
            }
            return seen;
        }
    };
    var stop_flag = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.PeerIdentityMismatch, worker.session(Native.testing(), .{ .version = 1, .hubId = "hub", .machineId = machine, .hubPeer = peer, .hubAddress = "test-only", .rexClient = client }, implementation, "test-only", "/unused", fixture.address, Third.verify, &stop_flag));
    try std.testing.expectEqual(@as(usize, 3), Third.count.load(.monotonic));
    try fixture.send(try fixture.request("1", "/tmp", "write", .{ .path = "must-not-run", .content = "no" }));
    try std.testing.expectEqualStrings("offline", (try fixture.reply()).object.get("code").?.string);
}

test "launcher relay isolates authority; exact bytes and late results never replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hub_id = "12345678-1234-4234-8234-123456789abc";
    var fixture = try Fixture.initRex(a, hub_id);
    defer fixture.deinit();
    const client = fixture.client.?;
    var runner = Runner.rex(&fixture, fixture.root.?);
    defer runner.end();
    try runner.start();
    const authority: wire.LauncherScope = .{ .hubId = hub_id };
    const scope: wire.TaskClientScope = .{ .hubId = hub_id, .chatId = "2", .allocationId = hub_id, .blockId = "block:12345678-1234-4234-8234-123456789abc" };
    const original = " {\"version\":1, \"command\":\"launch_create\", \"args\":{\"title\":\" exact 🧪 title \"}} ";
    const local = try clientConnect(client.socket);
    defer local.close(io);
    try tcp.send(io, local.socket.handle, wire.TaskClientRequest{ .launcher = authority, .body = original });
    var eof: [1]u8 = undefined;
    const first = try relayRequest(a, fixture.clients.?[0]);
    try std.testing.expectEqualStrings(original, first.value.body);
    try std.testing.expect(first.value.scope == null);
    try std.testing.expectEqualStrings(hub_id, first.value.launcher.?.hubId);
    for ([_]bool{ false, true }) |oversized| {
        const bad = try clientConnect(client.socket);
        defer bad.close(io);
        const bytes = try a.alloc(u8, 128 * 1024 + 1);
        @memset(bytes, 'x');
        const encoded = try std.json.Stringify.valueAlloc(a, wire.TaskClientRequest{ .launcher = authority, .scope = if (oversized) null else scope, .body = if (oversized) bytes else "{}" }, .{});
        var header: [4]u8 = undefined;
        std.mem.writeInt(u32, &header, @intCast(encoded.len), .big);
        try tcp.writeUntil(io, bad.socket.handle, &header, tcp.now(io) + 5000);
        try tcp.writeUntil(io, bad.socket.handle, encoded, tcp.now(io) + 5000);
        try std.testing.expectError(error.EndOfStream, tcp.readUntil(io, bad.socket.handle, &eof, tcp.now(io) + 5000));
    }
    runner.end();
    runner.stop.store(false, .release);
    try runner.start();
    try relayReply(a, fixture.clients.?[1], first.value, "{\"old\":true}");
    const next = try clientConnect(client.socket);
    defer next.close(io);
    try tcp.send(io, next.socket.handle, wire.TaskClientRequest{ .launcher = authority, .body = "{\"observe\":true}" });
    const second = try relayRequest(a, fixture.clients.?[0]);
    try std.testing.expectEqualStrings("{\"observe\":true}", second.value.body);
    try std.testing.expect(!std.mem.eql(u8, first.value.connectionId, second.value.connectionId));
    try relayReply(a, fixture.clients.?[1], second.value, "{\"new\":true}");
    const result = try tcp.receive(io, next.socket.handle);
    defer tcp.a.free(result);
    try std.testing.expectEqualStrings("{\"new\":true}", result);
    const forged_client = try clientConnect(client.socket);
    defer forged_client.close(io);
    try tcp.send(io, forged_client.socket.handle, wire.TaskClientRequest{ .launcher = authority, .body = "{}" });
    var forged = (try relayRequest(a, fixture.clients.?[0])).value;
    forged.launcher = null;
    forged.scope = scope;
    try relayReply(a, fixture.clients.?[1], forged, "{\"private\":true}");
    try std.testing.expectError(error.EndOfStream, tcp.readUntil(io, forged_client.socket.handle, &eof, tcp.now(io) + 5000));
}
