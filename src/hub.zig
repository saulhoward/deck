//! The loopback HTTP hub. The main thread accepts connections and reaps the
//! runtime. Each connection has its own thread, which takes a private command
//! pipe from the pool for one exchange at a time. The pool and the stop flag
//! are all those threads share.
const std = @import("std");
const Native = @import("native.zig");
const contracts = @import("generated/contracts.zig");
const semantics = @import("command_semantics.zig");
const pipe_io = @import("remote_io.zig");
const frame = @import("frame.zig");
const fd_t = std.posix.fd_t;
const max_frame = 1024 * 1024;
/// At the limit the listener waits. An idle connection is never evicted,
/// because a client does not resend a POST that a closed socket lost.
const max_connections = 64;

/// One private command pipe pair to the runtime. It carries one exchange at a time.
pub const Pipe = struct { to: fd_t, from: fd_t };
/// Exchanges in flight at once: the runtime's stdin and stdout, then seven
/// more inherited pairs.
pub const command_pipes = 8;

/// Exchange timings in milliseconds. Tests shorten them.
pub const Limits = struct {
    /// A request waits this long for a free pipe, then gets `busy`, not sent.
    pool_wait: i64 = 5000,
    /// Past this, counted from the first request byte, the client gets HTTP
    /// 504, outcome unconfirmed. The thread still drains the late reply
    /// before it returns the pipe.
    reply: i64 = 15_000,
    /// From the first request byte to the complete reply, including a cold
    /// start. Expiry stops the hub.
    fence: i64 = 60_000,
    /// A kept-alive connection closes after this long with no next request.
    /// It is longer than a client's own idle close, so the client closes
    /// first and never sends into a socket the hub is closing.
    idle: i64 = 30_000,
};

/// Why the hub stopped. The first failure wins.
const Failure = enum(u8) { none, failed, timeout, invalid };

/// Free pipes, lowest index first, and the threads waiting for one, first come
/// first served.
const Pool = struct {
    mutex: std.Io.Mutex = .init,
    pipes: []const Pipe,
    free: u64,
    waiters: [max_connections]*Waiter = undefined,
    waiting: usize = 0,

    const Waiter = struct { event: std.Io.Event = .unset, pipe: ?usize = null };

    fn init(pipes: []const Pipe) Pool {
        std.debug.assert(pipes.len >= 1 and pipes.len <= 64);
        return .{ .pipes = pipes, .free = if (pipes.len == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(pipes.len)) - 1 };
    }

    /// A pipe index, or null when none came free by `deadline` or the hub
    /// stopped. Null means nothing was sent.
    fn acquire(pool: *Pool, io: std.Io, deadline: i64, stop: *const std.atomic.Value(bool)) ?usize {
        pool.mutex.lockUncancelable(io);
        if (pool.waiting == 0 and pool.free != 0) {
            const index: usize = @ctz(pool.free);
            pool.free &= ~(@as(u64, 1) << @intCast(index));
            pool.mutex.unlock(io);
            return index;
        }
        var waiter: Waiter = .{};
        pool.waiters[pool.waiting] = &waiter;
        pool.waiting += 1;
        pool.mutex.unlock(io);
        while (!stop.load(.acquire)) {
            const remaining = deadline - pipe_io.now(io);
            if (remaining <= 0) break;
            waiter.event.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(@min(remaining, 100)), .clock = .awake } }) catch continue;
            break;
        }
        pool.mutex.lockUncancelable(io);
        defer pool.mutex.unlock(io);
        // `release` sets the index under this lock, so a hand-off that raced
        // the deadline is still this thread's.
        if (waiter.pipe) |index| return index;
        for (pool.waiters[0..pool.waiting], 0..) |queued, i| if (queued == &waiter) {
            std.mem.copyForwards(*Waiter, pool.waiters[i .. pool.waiting - 1], pool.waiters[i + 1 .. pool.waiting]);
            pool.waiting -= 1;
            break;
        };
        return null;
    }

    /// Call only after a complete, valid reply: the pipe is back in step.
    fn release(pool: *Pool, io: std.Io, index: usize) void {
        pool.mutex.lockUncancelable(io);
        defer pool.mutex.unlock(io);
        if (pool.waiting == 0) {
            pool.free |= @as(u64, 1) << @intCast(index);
            return;
        }
        const next = pool.waiters[0];
        std.mem.copyForwards(*Waiter, pool.waiters[0 .. pool.waiting - 1], pool.waiters[1..pool.waiting]);
        pool.waiting -= 1;
        next.pipe = index;
        next.event.set(io);
    }
};

const Hub = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    port: u16,
    limits: Limits = .{},
    pool: Pool,
    stop: std.atomic.Value(bool) = .init(false),
    failure: std.atomic.Value(Failure) = .init(.none),

    /// Stops the hub. Every exchange in flight sees it within 100 ms and
    /// closes its client connection without a response.
    fn fence(hub: *Hub, failure: Failure) error{Fenced} {
        _ = hub.failure.cmpxchgStrong(.none, failure, .acq_rel, .monotonic);
        hub.stop.store(true, .release);
        return error.Fenced;
    }

    /// Any pipe error leaves the pipe out of step, so it stops the hub.
    fn fenceAfter(hub: *Hub, err: anyerror) error{Fenced} {
        return hub.fence(switch (err) {
            error.FrameTimeout => .timeout,
            error.InvalidFrame => .invalid,
            else => .failed,
        });
    }

    fn until(hub: *Hub, deadline: i64) pipe_io.Until {
        return .{ .deadline = deadline, .stop = .flag(&hub.stop) };
    }

    /// The main thread: accept, reap the runtime, and join finished
    /// connections. Only this thread closes sockets, so a descriptor number is
    /// never reused while a connection thread still holds it.
    fn run(hub: *Hub, listener: *std.Io.net.Server, child: *std.process.Child) !void {
        const io = hub.io;
        var slots: [max_connections]Slot = @splat(.{});
        var live: usize = 0;
        defer {
            hub.stop.store(true, .release);
            for (&slots) |*slot| if (slot.thread != null) pipe_io.shutdown(slot.stream.socket.handle);
            for (&slots) |*slot| if (slot.thread) |thread| {
                thread.join();
                slot.stream.close(io);
            };
        }
        while (!hub.stop.load(.acquire)) {
            // Poll rather than block in accept: a dead runtime must not leave
            // an apparently healthy listener behind when no client is connected.
            if (try runtimeExited(child)) hub.fence(.failed) catch {};
            for (&slots) |*slot| if (slot.thread != null and slot.done.load(.acquire)) {
                slot.thread.?.join();
                slot.stream.close(io);
                slot.* = .{};
                live -= 1;
            };
            var polls = [_]std.posix.pollfd{.{ .fd = listener.socket.handle, .events = if (live < max_connections) std.posix.POLL.IN else 0, .revents = 0 }};
            if (try std.posix.poll(&polls, 100) == 0) continue;
            if (polls[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL) != 0) return error.ListenerFailed;
            const stream = try listener.accept(io);
            const slot = for (&slots) |*slot| {
                if (slot.thread == null) break slot;
            } else unreachable;
            slot.* = .{ .stream = stream };
            slot.thread = std.Thread.spawn(.{}, Slot.serve, .{ slot, hub }) catch {
                stream.close(io);
                slot.* = .{};
                continue;
            };
            live += 1;
        }
        return switch (hub.failure.load(.acquire)) {
            .none, .failed => error.RuntimeFailed,
            .timeout => error.RuntimeTimeout,
            .invalid => error.InvalidFrame,
        };
    }
};

const Slot = struct {
    thread: ?std.Thread = null,
    stream: std.Io.net.Stream = undefined,
    done: std.atomic.Value(bool) = .init(false),

    fn serve(slot: *Slot, hub: *Hub) void {
        defer slot.done.store(true, .release);
        connection(hub, slot.stream) catch {};
    }
};

// This thread is the sole child waiter until serve returns. Clearing the reaped
// pid prevents main's cleanup from waiting on it twice (or on a reused pid).
fn runtimeExited(child: *std.process.Child) !bool {
    const pid = child.id orelse return true;
    const result = try Native.waitNoHang(pid);
    if (result.pid == 0) return false;
    child.id = null;
    return true;
}

test {
    _ = @import("message_content_test.zig");
    _ = @import("subagent_view_test.zig");
    _ = @import("managed_children_test.zig");
}
pub fn validHosts(value: std.json.Value) bool {
    if (!contracts.validHostInventory(value)) return false;
    const items = value.object.get("items").?.array.items;
    var local = false;
    for (items, 0..) |item, i| {
        const is_local = std.mem.eql(u8, item.object.get("kind").?.string, "local");
        if (is_local != std.mem.eql(u8, item.object.get("connection").?.string, "local") or (is_local and local)) return false;
        local = local or is_local;
        for (items[0..i]) |prior| if (std.mem.eql(u8, prior.object.get("machineId").?.string, item.object.get("machineId").?.string)) return false;
    }
    return true;
}
// The hub's whole reply check: a well-formed envelope for this request and,
// on success, the table's result shape. Binding the result to the request's
// args is the client's job, so a mismatch there does not stop the hub.
pub fn forwardable(id: []const u8, command: contracts.HubCommand, reply: std.json.Value) bool {
    if (!contracts.validResponseEnvelope(reply) or !std.mem.eql(u8, reply.object.get("id").?.string, id)) return false;
    return !reply.object.get("ok").?.bool or contracts.validCommandResult(command, reply.object.get("result").?);
}
const json_headers: []const std.http.Header = &.{.{ .name = "content-type", .value = "application/json" }};

fn connection(hub: *Hub, stream: std.Io.net.Stream) !void {
    // Bound stalled headers, bodies and responses on the trusted local listener.
    const timeout = std.posix.timeval{ .sec = 3, .usec = 0 };
    try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
    try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&timeout));
    var read_buffer: [8192]u8 = undefined;
    var write_buffer: [8192]u8 = undefined;
    var reader = stream.reader(hub.io, &read_buffer);
    var writer = stream.writer(hub.io, &write_buffer);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    // One request at a time, never pipelined. Between requests the idle
    // limit applies instead of the socket timeouts.
    while (true) {
        var request = try server.receiveHead();
        if (!try answer(hub, &request)) return;
        if (reader.interface.bufferedLen() != 0) continue;
        var polls = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&polls, @intCast(hub.limits.idle)) == 0) return;
    }
}

/// Answers one request and says whether the connection stays open: only
/// after a 200 to a client that asked to keep it.
fn answer(hub: *Hub, request: *std.http.Server.Request) !bool {
    const allocator = hub.allocator;
    var host_buffer: [32]u8 = undefined;
    const expected_host = try std.fmt.bufPrint(&host_buffer, "127.0.0.1:{d}", .{hub.port});
    var host_ok = false;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "origin")) {
            return refuse(request, .forbidden, "Browser requests are not supported");
        }
        if (std.ascii.eqlIgnoreCase(header.name, "host")) {
            if (host_ok or !std.mem.eql(u8, header.value, expected_host)) {
                return refuse(request, .forbidden, "Invalid Host");
            }
            host_ok = true;
        }
    }
    if (!host_ok) return refuse(request, .forbidden, "Host required");
    if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/v1/command")) {
        return refuse(request, .not_found, "Use POST /v1/command");
    }
    if (request.head.content_length == null or request.head.content_length.? > max_frame) {
        return refuse(request, .payload_too_large, "Content-Length required, maximum 1 MiB");
    }
    var body_buffer: [8192]u8 = undefined;
    const body_reader = try request.readerExpectContinue(&body_buffer);
    const body = try body_reader.allocRemaining(allocator, .limited(max_frame));
    defer allocator.free(body);
    // Validate public requests here, before forwarding to the private child's fatal parser.
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch {
        return refuse(request, .bad_request, "Invalid JSON");
    };
    defer parsed.deinit();
    if (!contracts.validRequestEnvelope(parsed.value)) {
        return refuse(request, .bad_request, "Invalid command envelope");
    }
    // One parse of the args against the command table and the command's own
    // rules. A refusal keeps the request id, so the client sees a correlated
    // error, and the private runtime never receives the request.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const hub_request = semantics.parse(arena.allocator(), parsed.value) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return respondError(request, allocator, parsed.value.object.get("id").?.string, "invalid", "Invalid command arguments or hub identity"),
    };
    const index = hub.pool.acquire(hub.io, pipe_io.now(hub.io) + hub.limits.pool_wait, &hub.stop) orelse {
        if (hub.stop.load(.acquire)) return error.Stopped;
        return respondError(request, allocator, hub_request.id, "busy", "Hub busy; command not sent");
    };
    // The pipe stays with this thread from the first request byte to the
    // last reply byte. One fence budget covers both, even if the runtime
    // stops mid-frame.
    const pipe = hub.pool.pipes[index];
    const start = pipe_io.now(hub.io);
    frame.write(hub.io, pipe.to, body, max_frame, hub.until(start + hub.limits.fence)) catch |err| return hub.fenceAfter(err);
    var reply: frame.Reader = .{ .max = max_frame };
    defer reply.deinit(allocator);
    var late = false;
    const response = reply.readUntil(hub.io, allocator, pipe.from, hub.until(start + hub.limits.reply)) catch |err| switch (err) {
        // Tell the client now that the outcome is unconfirmed, but keep the
        // pipe and drop the late reply, so the next exchange starts in step.
        error.FrameTimeout => drain: {
            late = true;
            _ = refuse(request, .gateway_timeout, "Runtime reply deadline passed; request outcome unconfirmed") catch {};
            break :drain reply.readUntil(hub.io, allocator, pipe.from, hub.until(start + hub.limits.fence)) catch |drain_err| return hub.fenceAfter(drain_err);
        },
        else => return hub.fenceAfter(err),
    };
    // A malformed private reply, or one for another request, means the pipe
    // is out of step: stop the hub. Dispatch may already have executed; never
    // retry or report no effect. A well-formed result goes to the client byte
    // for byte, and the client binds it to its request.
    if (!std.unicode.utf8ValidateSlice(response)) return hub.fence(.invalid);
    const valid = blk: {
        const parsed_reply = std.json.parseFromSlice(std.json.Value, allocator, response, .{}) catch break :blk false;
        defer parsed_reply.deinit();
        break :blk forwardable(hub_request.id, std.meta.activeTag(hub_request.request), parsed_reply.value);
    };
    if (!valid) return hub.fence(.invalid);
    hub.pool.release(hub.io, index);
    if (late) return false;
    return respondJson(request, response);
}

/// Every response other than 200 closes the connection.
fn refuse(request: *std.http.Server.Request, status: std.http.Status, message: []const u8) !bool {
    try request.respond(message, .{ .status = status, .keep_alive = false });
    return false;
}
fn respondJson(request: *std.http.Server.Request, bytes: []const u8) !bool {
    try request.respond(bytes, .{ .extra_headers = json_headers });
    return request.head.keep_alive;
}
fn respondError(request: *std.http.Server.Request, allocator: std.mem.Allocator, id: []const u8, code: []const u8, message: []const u8) !bool {
    const bytes = try std.json.Stringify.valueAlloc(allocator, .{ .version = 1, .id = id, .ok = false, .@"error" = .{ .code = code, .message = message } }, .{});
    defer allocator.free(bytes);
    return respondJson(request, bytes);
}

pub fn serve(io: std.Io, allocator: std.mem.Allocator, child: *std.process.Child, pipes: []const Pipe, port: u16) !void {
    pipe_io.ignorePipe();
    for (pipes) |pipe| {
        try pipe_io.nonblock(pipe.to, true);
        try pipe_io.nonblock(pipe.from, true);
    }
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    try std.Io.File.stderr().writeStreamingAll(io, "deck: hub listening on loopback (native file and bash tools enabled)\n");
    var hub: Hub = .{ .io = io, .allocator = allocator, .port = port, .pool = .init(pipes) };
    return hub.run(&listener, child);
}

test "HTTP message content reads validate exact scope before forwarding and fence malformed pages" {
    try testHttpFixtures(@embedFile("message_content.test.json"), &.{
        "complete digest verified",             "nested complete exact child",   "reject page chatId 2",             "reject page entryId 8",
        "reject page offset 1",                 "reject page totalBytes 4",      "reject page totalBytes 6",         "reject page next 5",
        "reject args entryId 9007199254740992", "reject args offset -1",         "args require entryId",             "args require offset",
        "nested rejects wrong digest",          "nested cannot override chatId", "nested result cannot cross child",
    });
}

test "HTTP subagent reads validate scope before forwarding and fence malformed replies" {
    try testHttpFixtures(@embedFile("subagent_view.test.json"), &.{
        "status reply",                          "history reply",                           "activity reply",                     "progress reply",                                "model_settings reply",
        "status query preserves exact spelling", "status name must echo exact query",       "status binding ownerTaskId",         "status binding requires kind",                  "nested history duplicate entry",
        "activity nested agentStatus",           "progress generation requires run",        "nested models duplicate model keys", "wrong child history activity",                  "explicit hub required",
        "not a read operation stop",             "not a read operation set_model_settings", "not a read operation subagent_view", "status forbidden options {\"chatId\": \"11\"}",
    });
}

test "HTTP managed child mutations validate scope before forwarding and fence malformed ACKs" {
    try testHttpFixtures(@embedFile("managed_children.test.json"), &.{
        "problem-only requires description",                "problem-only rejects null title",                                 "problem-only rejects machine override",
        "problem-only ACK exact",                           "problem-only ACK missing description",                            "problem-only ACK trimmed problem",
        "child open exact ACK",                             "child open reused ACK",                                           "child open missing hub",
        "child open refuses {\"machineId\":\"override\"}",  "child open refuses {\"childId\":\"9007199254740992\"}",           "child open ACK rejects {\"parentChatId\":\"1\"}",
        "child open nested ACK rejects {\"chatId\":\"2\"}", "child open nested ACK rejects {\"taskId\":\"9007199254740992\"}", "child open nested ACK rejects {\"private\":\"PRIVATE\"}",
    });
}

fn testHttpFixtures(fixture_bytes: []const u8, names: []const []const u8) !void {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const fixtures = try std.json.parseFromSlice(std.json.Value, a, fixture_bytes, .{});
    defer fixtures.deinit();
    var checked: usize = 0;
    for (fixtures.value.array.items) |fixture| {
        const name = fixture.object.get("name").?.string;
        var selected = false;
        for (names) |candidate| if (std.mem.eql(u8, name, candidate)) {
            selected = true;
            break;
        };
        if (!selected) continue;
        checked += 1;
        const value = fixture.object.get("request").?;
        const payload = try std.json.Stringify.valueAlloc(a, value, .{});
        defer a.free(payload);
        // This deliberately untrusted writer responds even to malformed requests
        // if forwarded. A correlated invalid error therefore proves the
        // native guard refused the request before sending any private frame.
        const reply = try std.json.Stringify.valueAlloc(a, fixture.object.get("reply") orelse .null, .{});
        defer a.free(reply);
        const bytes = frame.header(reply.len);
        const header = try std.fmt.allocPrint(a, "\\0{o:0>3}\\0{o:0>3}\\0{o:0>3}\\0{o:0>3}", .{ bytes[0], bytes[1], bytes[2], bytes[3] });
        defer a.free(header);
        var child = try std.process.spawn(io, .{ .argv = &.{ "sh", "-c", "dd bs=1 count=4 of=/dev/null 2>/dev/null; printf 'read\\n' >&2; printf '%b' \"$1\"; printf '%s' \"$2\"; kill -STOP $$", "fixture", header, reply }, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
        defer {
            if (child.id) |pid| {
                std.posix.kill(pid, .KILL) catch {};
                _ = child.wait(io) catch {};
            }
            Native.closeStreams(io, &child);
        }
        try pipe_io.nonblock(child.stdin.?.handle, true);
        try pipe_io.nonblock(child.stdout.?.handle, true);
        try pipe_io.nonblock(child.stderr.?.handle, true);
        var listener = try (try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(io, .{});
        defer listener.deinit(io);
        const port = listener.socket.address.getPort();
        const client = try listener.socket.address.connect(io, .{ .mode = .stream });
        defer client.close(io);
        const accepted = try listener.accept(io);
        var accepted_open = true;
        defer if (accepted_open) accepted.close(io);
        var write_buffer: [4096]u8 = undefined;
        var writer = client.writer(io, &write_buffer);
        try writer.interface.print("POST /v1/command HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ port, payload.len, payload });
        try writer.interface.flush();
        // A parsed request reaches the runtime. Its reply is fenced only when
        // malformed or misdirected; otherwise it is forwarded byte for byte,
        // and the client decides whether the result answers its request.
        const args_valid = semantics.validRequest(value);
        const command = std.meta.stringToEnum(contracts.HubCommand, value.object.get("command").?.string);
        const fenced = args_valid and !forwardable(value.object.get("id").?.string, command.?, fixture.object.get("reply") orelse .null);
        const pipes = [_]Pipe{.{ .to = child.stdin.?.handle, .from = child.stdout.?.handle }};
        var hub: Hub = .{ .io = io, .allocator = a, .port = port, .pool = .init(&pipes) };
        connection(&hub, accepted) catch {};
        accepted.close(io);
        accepted_open = false;
        try std.testing.expectEqual(if (fenced) Failure.invalid else Failure.none, hub.failure.load(.acquire));
        var read_buffer: [4096]u8 = undefined;
        var reader = client.reader(io, &read_buffer);
        const response = try reader.interface.allocRemaining(a, .limited(8192));
        defer a.free(response);
        if (fenced) {
            try std.testing.expectEqual(@as(usize, 0), response.len);
        } else {
            try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200"));
            const start = (std.mem.indexOf(u8, response, "\r\n\r\n") orelse return error.NoHttpBody) + 4;
            if (args_valid) try std.testing.expectEqualStrings(reply, response[start..]) else {
                const parsed = try std.json.parseFromSlice(std.json.Value, a, response[start..], .{});
                defer parsed.deinit();
                try std.testing.expect(!parsed.value.object.get("ok").?.bool);
            }
        }
        var log: [64]u8 = undefined;
        const count = std.c.read(child.stderr.?.handle, &log, log.len);
        if (args_valid) {
            try std.testing.expectEqual(@as(isize, 5), count);
            try std.testing.expectEqualStrings("read\n", log[0..5]);
        } else {
            try std.testing.expectEqual(@as(isize, -1), count);
            try std.testing.expectEqual(std.posix.E.AGAIN, std.c.errno(count));
        }
    }
    try std.testing.expectEqual(names.len, checked);
}

/// A fake runtime on one pipe. For each step `sh` reads one request frame of a
/// known size, sleeps, then writes the step's reply bytes, `printf %b` escapes
/// allowed.
const FakeRuntime = struct {
    child: std.process.Child,
    pid: std.posix.pid_t,

    const Step = struct { request: []const u8, delay: []const u8 = "0", reply: []const u8 = "" };

    fn start(steps: []const Step) !FakeRuntime {
        const a = std.testing.allocator;
        var argv: std.ArrayList([]const u8) = .empty;
        defer {
            for (argv.items[4..]) |arg| a.free(arg);
            argv.deinit(a);
        }
        try argv.appendSlice(a, &.{ "sh", "-c", "while [ $# -gt 0 ]; do dd bs=1 count=\"$1\" of=/dev/null 2>/dev/null; sleep \"$2\"; printf '%b' \"$3\"; shift 3; done; kill -STOP $$", "fake" });
        for (steps) |step| {
            try argv.append(a, try std.fmt.allocPrint(a, "{d}", .{step.request.len + 4}));
            try argv.append(a, try a.dupe(u8, step.delay));
            try argv.append(a, try a.dupe(u8, step.reply));
        }
        const child = try std.process.spawn(std.testing.io, .{ .argv = argv.items, .stdin = .pipe, .stdout = .pipe });
        return .{ .child = child, .pid = child.id.? };
    }
    fn pipe(self: *const FakeRuntime) Pipe {
        return .{ .to = self.child.stdin.?.handle, .from = self.child.stdout.?.handle };
    }
    /// Ends the hub's main loop the way a runtime exit does.
    fn kill(self: *const FakeRuntime) void {
        std.posix.kill(self.pid, .KILL) catch {};
    }
    fn deinit(self: *FakeRuntime) void {
        if (self.child.id) |pid| {
            std.posix.kill(pid, .KILL) catch {};
            _ = self.child.wait(std.testing.io) catch {};
        }
        Native.closeStreams(std.testing.io, &self.child);
    }
};

/// The hub's main loop on its own thread, as `serve` runs it.
const TestHub = struct {
    hub: Hub,
    listener: std.Io.net.Server,
    thread: std.Thread,
    result: anyerror!void = {},
    joined: bool = false,

    fn start(self: *TestHub, pipes: []const Pipe, limits: Limits, runtime: *std.process.Child) !void {
        const io = std.testing.io;
        pipe_io.ignorePipe();
        for (pipes) |pipe| {
            try pipe_io.nonblock(pipe.to, true);
            try pipe_io.nonblock(pipe.from, true);
        }
        self.listener = try (try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(io, .{});
        errdefer self.listener.deinit(io);
        self.hub = .{ .io = io, .allocator = std.testing.allocator, .port = self.listener.socket.address.getPort(), .limits = limits, .pool = .init(pipes) };
        self.result = {};
        self.joined = false;
        self.thread = try std.Thread.spawn(.{}, run, .{ self, runtime });
    }
    fn run(self: *TestHub, runtime: *std.process.Child) void {
        self.result = self.hub.run(&self.listener, runtime);
    }
    /// Joins the main loop after the caller made it stop.
    fn finish(self: *TestHub) anyerror!void {
        self.thread.join();
        self.joined = true;
        self.listener.deinit(std.testing.io);
        return self.result;
    }
    /// Stops the main loop if a failed check left it running. Defer it after
    /// the runtime's deinit, so it runs first.
    fn deinit(self: *TestHub) void {
        if (self.joined) return;
        self.hub.stop.store(true, .release);
        self.finish() catch {};
    }
    fn connect(self: *TestHub) !std.Io.net.Stream {
        const client = try self.listener.socket.address.connect(std.testing.io, .{ .mode = .stream });
        const timeout = std.posix.timeval{ .sec = 5, .usec = 0 };
        try std.posix.setsockopt(client.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
        return client;
    }
    fn send(self: *TestHub, client: std.Io.net.Stream, version: []const u8, headers: []const u8, body: []const u8) !void {
        var buffer: [1024]u8 = undefined;
        var writer = client.writer(std.testing.io, &buffer);
        try writer.interface.print("POST /v1/command HTTP/{s}\r\nHost: 127.0.0.1:{d}\r\nContent-Length: {d}\r\n{s}\r\n{s}", .{ version, self.hub.port, body.len, headers, body });
        try writer.interface.flush();
    }
    fn post(self: *TestHub, body: []const u8) !std.Io.net.Stream {
        const client = try self.connect();
        errdefer client.close(std.testing.io);
        try self.send(client, "1.1", "", body);
        return client;
    }
    fn pipesInUse(self: *TestHub) usize {
        self.hub.pool.mutex.lockUncancelable(std.testing.io);
        defer self.hub.pool.mutex.unlock(std.testing.io);
        return self.hub.pool.pipes.len - @popCount(self.hub.pool.free);
    }
    /// Waits until `count` pipes carry an exchange.
    fn awaitInUse(self: *TestHub, count: usize) !void {
        const deadline = pipe_io.now(std.testing.io) + 5000;
        while (self.pipesInUse() != count) {
            if (pipe_io.now(std.testing.io) > deadline) return error.Timeout;
            try std.testing.io.sleep(.fromMilliseconds(2), .awake);
        }
    }
};

fn testRequest(comptime id: []const u8) []const u8 {
    return "{\"version\":1,\"id\":\"" ++ id ++ "\",\"command\":\"status\",\"args\":{}}";
}
fn testReply(comptime id: []const u8) []const u8 {
    return "{\"version\":1,\"id\":\"" ++ id ++ "\",\"ok\":false,\"error\":{\"code\":\"not_found\",\"message\":\"fixture\"}}";
}
/// `body` as one frame, in `printf %b` escapes.
fn framed(comptime body: []const u8) []const u8 {
    const head = comptime frame.header(body.len);
    return std.fmt.comptimePrint("\\0{o:0>3}\\0{o:0>3}\\0{o:0>3}\\0{o:0>3}", .{ head[0], head[1], head[2], head[3] }) ++ body;
}
/// One response, read by its Content-Length.
fn readResponse(client: std.Io.net.Stream) ![]u8 {
    const a = std.testing.allocator;
    var buffer: [4096]u8 = undefined;
    var reader = client.reader(std.testing.io, &buffer);
    var response: std.ArrayList(u8) = .empty;
    errdefer response.deinit(a);
    var length: usize = 0;
    while (true) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        try response.appendSlice(a, line);
        if (std.mem.eql(u8, line, "\r\n")) break;
        if (std.ascii.startsWithIgnoreCase(line, "content-length:")) length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[15..], " \r\n"), 10);
    }
    try response.appendSlice(a, try reader.interface.take(length));
    return response.toOwnedSlice(a);
}
/// The rest of the stream after the server closes it.
fn readToClose(client: std.Io.net.Stream) ![]u8 {
    var buffer: [4096]u8 = undefined;
    var reader = client.reader(std.testing.io, &buffer);
    return reader.interface.allocRemaining(std.testing.allocator, .limited(64 * 1024));
}
fn expectResponse(response: []const u8, status: []const u8, body: []const u8) !void {
    try std.testing.expect(std.mem.startsWith(u8, response, status));
    const start = (std.mem.indexOf(u8, response, "\r\n\r\n") orelse return error.NoHttpBody) + 4;
    try std.testing.expectEqualStrings(body, response[start..]);
}

test "pool hands a freed pipe to the longest waiter and times out the rest" {
    const io = std.testing.io;
    const pipes = [_]Pipe{.{ .to = -1, .from = -1 }};
    var pool: Pool = .init(&pipes);
    var stop = std.atomic.Value(bool).init(false);
    try std.testing.expectEqual(@as(?usize, 0), pool.acquire(io, pipe_io.now(io), &stop));
    const Taker = struct {
        fn take(p: *Pool, s: *std.atomic.Value(bool), turns: *std.atomic.Value(usize), order: *[2]u8, name: u8) void {
            const index = p.acquire(std.testing.io, pipe_io.now(std.testing.io) + 5000, s) orelse return;
            order[turns.fetchAdd(1, .acq_rel)] = name;
            p.release(std.testing.io, index);
        }
        fn waiting(p: *Pool) usize {
            p.mutex.lockUncancelable(std.testing.io);
            defer p.mutex.unlock(std.testing.io);
            return p.waiting;
        }
    };
    var turns = std.atomic.Value(usize).init(0);
    var order: [2]u8 = .{ 0, 0 };
    var threads: [2]std.Thread = undefined;
    for (&threads, "12", 1..) |*thread, name, queued| {
        thread.* = try std.Thread.spawn(.{}, Taker.take, .{ &pool, &stop, &turns, &order, name });
        while (Taker.waiting(&pool) != queued) try io.sleep(.fromMilliseconds(1), .awake);
    }
    pool.release(io, 0);
    for (threads) |thread| thread.join();
    try std.testing.expectEqualStrings("12", &order);
    try std.testing.expectEqual(@as(u64, 1), pool.free);
    // A waiter that times out leaves the queue; a stopped hub waits for nothing.
    try std.testing.expectEqual(@as(?usize, 0), pool.acquire(io, pipe_io.now(io), &stop));
    const began = pipe_io.now(io);
    try std.testing.expectEqual(@as(?usize, null), pool.acquire(io, began + 50, &stop));
    try std.testing.expect(pipe_io.now(io) - began >= 50);
    try std.testing.expectEqual(@as(usize, 0), Taker.waiting(&pool));
    stop.store(true, .release);
    try std.testing.expectEqual(@as(?usize, null), pool.acquire(io, pipe_io.now(io) + 5000, &stop));
}

test "a request that finds every pipe busy gets a correlated busy error and is never sent" {
    var runtime = try FakeRuntime.start(&.{.{ .request = testRequest("a"), .delay = "0.5", .reply = framed(testReply("a")) }});
    defer runtime.deinit();
    const pipes = [_]Pipe{runtime.pipe()};
    var hub: TestHub = undefined;
    try hub.start(&pipes, .{ .pool_wait = 100 }, &runtime.child);
    defer hub.deinit();
    const first = try hub.post(testRequest("a"));
    defer first.close(std.testing.io);
    try hub.awaitInUse(1);
    const began = pipe_io.now(std.testing.io);
    const second = try hub.post(testRequest("b"));
    defer second.close(std.testing.io);
    const busy = try readResponse(second);
    defer std.testing.allocator.free(busy);
    try std.testing.expect(pipe_io.now(std.testing.io) - began >= 100);
    try expectResponse(busy, "HTTP/1.1 200", "{\"version\":1,\"id\":\"b\",\"ok\":false,\"error\":{\"code\":\"busy\",\"message\":\"Hub busy; command not sent\"}}");
    const answered = try readResponse(first);
    defer std.testing.allocator.free(answered);
    try expectResponse(answered, "HTTP/1.1 200", testReply("a"));
    runtime.kill();
    try std.testing.expectError(error.RuntimeFailed, hub.finish());
    try std.testing.expectEqual(Failure.failed, hub.hub.failure.load(.acquire));
}

test "a malformed reply on one pipe stops the hub and fails every waiting request without a response" {
    const request = testRequest("a");
    var runtimes = [_]FakeRuntime{
        try FakeRuntime.start(&.{.{ .request = request, .delay = "0.3", .reply = framed("not json") }}),
        try FakeRuntime.start(&.{.{ .request = request }}),
        try FakeRuntime.start(&.{.{ .request = request }}),
    };
    defer for (&runtimes) |*runtime| runtime.deinit();
    const pipes = [_]Pipe{ runtimes[0].pipe(), runtimes[1].pipe(), runtimes[2].pipe() };
    var hub: TestHub = undefined;
    try hub.start(&pipes, .{}, &runtimes[0].child);
    defer hub.deinit();
    // Four requests of one size: three take a pipe and one waits for a pipe.
    var clients: [4]std.Io.net.Stream = undefined;
    for (&clients, [_][]const u8{ testRequest("a"), testRequest("b"), testRequest("c"), testRequest("d") }) |*client, body| client.* = try hub.post(body);
    defer for (clients) |client| client.close(std.testing.io);
    const began = pipe_io.now(std.testing.io);
    for (clients) |client| {
        const response = try readToClose(client);
        defer std.testing.allocator.free(response);
        try std.testing.expectEqual(@as(usize, 0), response.len);
    }
    try std.testing.expect(pipe_io.now(std.testing.io) - began < 2000);
    try std.testing.expectError(error.InvalidFrame, hub.finish());
}

test "a client that disconnects mid-exchange still has its reply drained, so the pipe stays in step" {
    var runtime = try FakeRuntime.start(&.{
        .{ .request = testRequest("a"), .delay = "0.3", .reply = framed(testReply("a")) },
        .{ .request = testRequest("b"), .reply = framed(testReply("b")) },
    });
    defer runtime.deinit();
    const pipes = [_]Pipe{runtime.pipe()};
    var hub: TestHub = undefined;
    try hub.start(&pipes, .{}, &runtime.child);
    defer hub.deinit();
    const gone = try hub.post(testRequest("a"));
    try hub.awaitInUse(1);
    gone.close(std.testing.io);
    const next = try hub.post(testRequest("b"));
    defer next.close(std.testing.io);
    const response = try readResponse(next);
    defer std.testing.allocator.free(response);
    try expectResponse(response, "HTTP/1.1 200", testReply("b"));
    try std.testing.expectEqual(Failure.none, hub.hub.failure.load(.acquire));
    runtime.kill();
    try std.testing.expectError(error.RuntimeFailed, hub.finish());
}

test "a reply after the reply deadline gets HTTP 504, then drains, and the pipe carries the next exchange" {
    var runtime = try FakeRuntime.start(&.{
        .{ .request = testRequest("a"), .delay = "0.4", .reply = framed(testReply("a")) },
        .{ .request = testRequest("b"), .reply = framed(testReply("b")) },
    });
    defer runtime.deinit();
    const pipes = [_]Pipe{runtime.pipe()};
    var hub: TestHub = undefined;
    try hub.start(&pipes, .{ .reply = 100 }, &runtime.child);
    defer hub.deinit();
    const began = pipe_io.now(std.testing.io);
    const late = try hub.post(testRequest("a"));
    defer late.close(std.testing.io);
    const timeout = try readResponse(late);
    defer std.testing.allocator.free(timeout);
    const waited = pipe_io.now(std.testing.io) - began;
    try std.testing.expect(waited >= 100 and waited < 400);
    try std.testing.expect(std.mem.startsWith(u8, timeout, "HTTP/1.1 504"));
    try std.testing.expect(std.mem.indexOf(u8, timeout, "connection: close\r\n") != null);
    // The thread still holds the pipe until the late reply arrives and is dropped.
    try std.testing.expectEqual(@as(usize, 1), hub.pipesInUse());
    const next = try hub.post(testRequest("b"));
    defer next.close(std.testing.io);
    const response = try readResponse(next);
    defer std.testing.allocator.free(response);
    try expectResponse(response, "HTTP/1.1 200", testReply("b"));
    try std.testing.expectEqual(Failure.none, hub.hub.failure.load(.acquire));
    runtime.kill();
    try std.testing.expectError(error.RuntimeFailed, hub.finish());
}

test "a reply still incomplete at the fence budget stops the hub after its 504" {
    var runtime = try FakeRuntime.start(&.{.{ .request = testRequest("a"), .reply = "\\000\\000\\000\\005x" }});
    defer runtime.deinit();
    const pipes = [_]Pipe{runtime.pipe()};
    var hub: TestHub = undefined;
    try hub.start(&pipes, .{ .reply = 50, .fence = 300 }, &runtime.child);
    defer hub.deinit();
    const began = pipe_io.now(std.testing.io);
    const late = try hub.post(testRequest("a"));
    defer late.close(std.testing.io);
    try hub.awaitInUse(1);
    const waiting = try hub.post(testRequest("b"));
    defer waiting.close(std.testing.io);
    const timeout = try readToClose(late);
    defer std.testing.allocator.free(timeout);
    try std.testing.expect(std.mem.startsWith(u8, timeout, "HTTP/1.1 504"));
    const dropped = try readToClose(waiting);
    defer std.testing.allocator.free(dropped);
    try std.testing.expectEqual(@as(usize, 0), dropped.len);
    try std.testing.expectError(error.RuntimeTimeout, hub.finish());
    try std.testing.expect(pipe_io.now(std.testing.io) - began >= 300);
}

test "a request write the runtime never reads stops the hub at the fence budget without a response" {
    var runtime = try FakeRuntime.start(&.{});
    defer runtime.deinit();
    const pipes = [_]Pipe{runtime.pipe()};
    var hub: TestHub = undefined;
    try hub.start(&pipes, .{ .reply = 50, .fence = 300 }, &runtime.child);
    defer hub.deinit();
    // Trailing JSON whitespace makes a valid request larger than any pipe buffer.
    const body = try std.testing.allocator.alloc(u8, 900 * 1024);
    defer std.testing.allocator.free(body);
    @memset(body, ' ');
    @memcpy(body[0..testRequest("a").len], testRequest("a"));
    const began = pipe_io.now(std.testing.io);
    const client = try hub.post(body);
    defer client.close(std.testing.io);
    const response = try readToClose(client);
    defer std.testing.allocator.free(response);
    try std.testing.expectEqual(@as(usize, 0), response.len);
    try std.testing.expectError(error.RuntimeTimeout, hub.finish());
    try std.testing.expect(pipe_io.now(std.testing.io) - began >= 300);
}

test "a kept-alive connection carries requests in turn until the client or a refusal closes it" {
    var runtime = try FakeRuntime.start(&.{
        .{ .request = testRequest("a"), .reply = framed(testReply("a")) },
        .{ .request = testRequest("b"), .reply = framed(testReply("b")) },
        .{ .request = testRequest("c"), .reply = framed(testReply("c")) },
        .{ .request = testRequest("d"), .reply = framed(testReply("d")) },
    });
    defer runtime.deinit();
    const pipes = [_]Pipe{runtime.pipe()};
    var hub: TestHub = undefined;
    try hub.start(&pipes, .{}, &runtime.child);
    defer hub.deinit();
    const a = std.testing.allocator;
    // Two forwarded replies and a correlated refusal on one socket, then
    // `Connection: close` ends it after the next reply.
    const kept = try hub.connect();
    defer kept.close(std.testing.io);
    for ([_][]const u8{ testRequest("a"), testRequest("b"), "{\"version\":1,\"id\":\"x\",\"command\":\"status\",\"args\":42}" }, [_][]const u8{ testReply("a"), testReply("b"), "{\"version\":1,\"id\":\"x\",\"ok\":false,\"error\":{\"code\":\"invalid\",\"message\":\"Invalid command arguments or hub identity\"}}" }) |body, expected| {
        try hub.send(kept, "1.1", "", body);
        const response = try readResponse(kept);
        defer a.free(response);
        try expectResponse(response, "HTTP/1.1 200", expected);
        try std.testing.expect(std.ascii.findIgnoreCase(response, "connection:") == null and std.ascii.findIgnoreCase(response, "keep-alive:") == null);
    }
    try hub.send(kept, "1.1", "Connection: close\r\n", testRequest("c"));
    const closing = try readToClose(kept);
    defer a.free(closing);
    try expectResponse(closing, "HTTP/1.1 200", testReply("c"));
    try std.testing.expect(std.mem.indexOf(u8, closing, "connection: close\r\n") != null);
    // HTTP/1.0 closes by default.
    const old = try hub.connect();
    defer old.close(std.testing.io);
    try hub.send(old, "1.0", "", testRequest("d"));
    const answered = try readToClose(old);
    defer a.free(answered);
    try expectResponse(answered, "HTTP/1.1 200", testReply("d"));
    // Any response other than 200 closes, and never reaches the runtime.
    const refused = try hub.connect();
    defer refused.close(std.testing.io);
    try hub.send(refused, "1.1", "", "not json");
    const invalid = try readToClose(refused);
    defer a.free(invalid);
    try expectResponse(invalid, "HTTP/1.1 400", "Invalid JSON");
    try std.testing.expectEqual(Failure.none, hub.hub.failure.load(.acquire));
    runtime.kill();
    try std.testing.expectError(error.RuntimeFailed, hub.finish());
}

test "an idle kept-alive connection closes after the idle limit" {
    var runtime = try FakeRuntime.start(&.{.{ .request = testRequest("a"), .reply = framed(testReply("a")) }});
    defer runtime.deinit();
    const pipes = [_]Pipe{runtime.pipe()};
    var hub: TestHub = undefined;
    try hub.start(&pipes, .{ .idle = 100 }, &runtime.child);
    defer hub.deinit();
    const client = try hub.post(testRequest("a"));
    defer client.close(std.testing.io);
    const response = try readResponse(client);
    defer std.testing.allocator.free(response);
    try expectResponse(response, "HTTP/1.1 200", testReply("a"));
    const answered = pipe_io.now(std.testing.io);
    const rest = try readToClose(client);
    defer std.testing.allocator.free(rest);
    try std.testing.expectEqual(@as(usize, 0), rest.len);
    const idle = pipe_io.now(std.testing.io) - answered;
    try std.testing.expect(idle >= 90 and idle < 2000);
    runtime.kill();
    try std.testing.expectError(error.RuntimeFailed, hub.finish());
}
