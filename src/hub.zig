const std = @import("std");
const Native = @import("native.zig");
const contracts = @import("generated/contracts.zig");
const semantics = @import("command_semantics.zig");
const max_frame = 1024 * 1024;

// This thread is the sole child waiter until serve returns. Clearing the reaped
// pid prevents main's cleanup from waiting on it twice (or on a reused pid).
fn runtimeExited(child: *std.process.Child) !bool {
    const pid = child.id orelse return true;
    const result = try Native.waitNoHang(pid);
    if (result.pid == 0) return false;
    child.id = null;
    return true;
}

const pipe_io = @import("remote_io.zig");
const frame = @import("frame.zig");
const exchange_budget_ms = 60_000; // Includes cold startup when the first request arrives early.

// Both pipe ends used by the supervisor are nonblocking. A single absolute
// budget covers the request and reply, even if a writer stops mid-frame; a
// runtime exit abandons the exchange at once.
fn exchange(io: std.Io, allocator: std.mem.Allocator, child: *std.process.Child, payload: []const u8, deadline: i64) ![]u8 {
    const until: pipe_io.Until = .{ .deadline = deadline, .stop = .{ .context = child, .stopped = exited } };
    try frame.write(io, child.stdin.?.handle, payload, max_frame, until);
    return frame.read(io, child.stdout.?.handle, allocator, max_frame, until);
}
fn exited(context: *anyopaque) bool {
    return runtimeExited(@ptrCast(@alignCast(context))) catch true;
}

test "private exchange budget includes partial replies and blocked request writes" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var child = try std.process.spawn(io, .{ .argv = &.{ "sh", "-c", "printf '\\000\\000\\000\\005x'; kill -STOP $$" }, .stdin = .pipe, .stdout = .pipe });
    defer {
        if (child.id) |pid| {
            std.posix.kill(pid, .KILL) catch {};
            _ = child.wait(io) catch {};
        }
        Native.closeStreams(io, &child);
    }
    try pipe_io.nonblock(child.stdin.?.handle, true);
    try pipe_io.nonblock(child.stdout.?.handle, true);
    try std.testing.expectError(error.FrameTimeout, exchange(io, a, &child, "request", pipe_io.now(io) + 100));
    const large = try a.alloc(u8, max_frame);
    defer a.free(large);
    @memset(large, ' ');
    try std.testing.expectError(error.FrameTimeout, exchange(io, a, &child, large, pipe_io.now(io) + 100));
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
fn handle(io: std.Io, allocator: std.mem.Allocator, connection: std.Io.net.Stream, child: *std.process.Child, port: u16) !void {
    defer connection.close(io);
    // Bound stalled headers/bodies on the trusted local listener.
    const timeout = std.posix.timeval{ .sec = 3, .usec = 0 };
    try std.posix.setsockopt(connection.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
    try std.posix.setsockopt(connection.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&timeout));
    var read_buffer: [8192]u8 = undefined;
    var write_buffer: [8192]u8 = undefined;
    var reader = connection.reader(io, &read_buffer);
    var writer = connection.writer(io, &write_buffer);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    const expected_host = try std.fmt.allocPrint(allocator, "127.0.0.1:{d}", .{port});
    defer allocator.free(expected_host);
    var host_ok = false;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "origin")) {
            try request.respond("Browser requests are not supported", .{ .status = .forbidden, .keep_alive = false });
            return;
        }
        if (std.ascii.eqlIgnoreCase(header.name, "host")) {
            if (host_ok or !std.mem.eql(u8, header.value, expected_host)) {
                try request.respond("Invalid Host", .{ .status = .forbidden, .keep_alive = false });
                return;
            }
            host_ok = true;
        }
    }
    if (!host_ok) {
        try request.respond("Host required", .{ .status = .forbidden, .keep_alive = false });
        return;
    }
    if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/v1/command")) {
        try request.respond("Use POST /v1/command", .{ .status = .not_found, .keep_alive = false });
        return;
    }
    if (request.head.content_length == null or request.head.content_length.? > max_frame) {
        try request.respond("Content-Length required, maximum 1 MiB", .{ .status = .payload_too_large, .keep_alive = false });
        return;
    }
    var body_buffer: [8192]u8 = undefined;
    const body_reader = try request.readerExpectContinue(&body_buffer);
    const body = try body_reader.allocRemaining(allocator, .limited(max_frame));
    defer allocator.free(body);
    // Validate public requests here, before forwarding to the private child's fatal parser.
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch {
        try request.respond("Invalid JSON", .{ .status = .bad_request, .keep_alive = false });
        return;
    };
    defer parsed.deinit();
    if (!contracts.validRequestEnvelope(parsed.value)) {
        try request.respond("Invalid command envelope", .{ .status = .bad_request, .keep_alive = false });
        return;
    }
    // One parse of the args against the command table and the command's own
    // rules. A refusal keeps the request id, so the client sees a correlated
    // error, and the private runtime never receives the request.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const hub_request = semantics.parse(arena.allocator(), parsed.value) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            const invalid = try std.json.Stringify.valueAlloc(allocator, .{ .version = 1, .id = parsed.value.object.get("id").?.string, .ok = false, .@"error" = .{ .code = "invalid", .message = "Invalid command arguments or hub identity" } }, .{});
            defer allocator.free(invalid);
            try request.respond(invalid, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
            return;
        },
    };
    const response = exchange(io, allocator, child, body, pipe_io.now(io) + exchange_budget_ms) catch |err| switch (err) {
        error.FrameTimeout => return error.RuntimeTimeout,
        else => return error.RuntimeFailed, // Never reuse a partially exchanged stream.
    };
    defer allocator.free(response);
    // A malformed private reply, or one for another request, means the runtime
    // stream is out of sync: stop this transport. Dispatch may already have
    // executed; never retry or report no effect. A well-formed result goes to
    // the client byte for byte, and the client binds it to its request.
    if (!std.unicode.utf8ValidateSlice(response)) return error.InvalidFrame;
    const reply = std.json.parseFromSlice(std.json.Value, allocator, response, .{}) catch return error.InvalidFrame;
    defer reply.deinit();
    if (!forwardable(hub_request.id, std.meta.activeTag(hub_request.request), reply.value)) return error.InvalidFrame;
    try request.respond(response, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
}

pub fn serve(io: std.Io, allocator: std.mem.Allocator, child: *std.process.Child, port: u16) !void {
    pipe_io.ignorePipe();
    try pipe_io.nonblock(child.stdin.?.handle, true);
    try pipe_io.nonblock(child.stdout.?.handle, true);
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    try std.Io.File.stderr().writeStreamingAll(io, "deck: hub listening on loopback (native file and bash tools enabled)\n");
    while (true) {
        // Poll rather than blocking forever in accept: a dead writer must not leave
        // an apparently healthy listener behind when no client is connected.
        if (try runtimeExited(child)) return error.RuntimeFailed;
        var polls = [_]std.posix.pollfd{.{ .fd = listener.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&polls, 100) == 0) continue;
        if (polls[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL) != 0) return error.ListenerFailed;
        const connection = try listener.accept(io);
        handle(io, allocator, connection, child, port) catch |err| switch (err) {
            error.RuntimeFailed, error.RuntimeTimeout, error.InvalidFrame => return err,
            else => {}, // A malformed/disconnected client must not stop the writer.
        };
    }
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
        if (fenced) {
            try std.testing.expectError(error.InvalidFrame, handle(io, a, accepted, &child, port));
        } else try handle(io, a, accepted, &child, port);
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
