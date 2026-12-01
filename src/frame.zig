//! u32 big-endian length-prefixed frames. Every reader and writer names its own
//! cap; bounded transport buffers, never an execution/retry queue.
const std = @import("std");
const remote_io = @import("remote_io.zig");
const fd_t = std.posix.fd_t;
const handshake_cap = 4096;

pub fn header(length: usize) [4]u8 {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, @intCast(length), .big);
    return bytes;
}

/// Blocking read of one body of 1..max bytes; one `until` covers header and body.
pub fn read(io: std.Io, fd: fd_t, a: std.mem.Allocator, max: usize, until: remote_io.Until) ![]u8 {
    var head: [4]u8 = undefined;
    try remote_io.readUntil(io, fd, &head, until);
    const length = std.mem.readInt(u32, &head, .big);
    if (length == 0 or length > max) return error.InvalidFrame;
    const body = try a.alloc(u8, length);
    errdefer a.free(body);
    try remote_io.readUntil(io, fd, body, until);
    return body;
}

pub fn write(io: std.Io, fd: fd_t, body: []const u8, max: usize, until: remote_io.Until) !void {
    if (body.len == 0 or body.len > max) return error.InvalidFrame;
    try remote_io.writeUntil(io, fd, &header(body.len), until);
    try remote_io.writeUntil(io, fd, body, until);
}

/// One JSON connection handshake value on a socket: at most 4 KiB within 5 s.
pub fn sendHandshake(io: std.Io, fd: fd_t, value: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(remote_io.a, value, .{});
    defer remote_io.a.free(bytes);
    if (bytes.len > handshake_cap) return error.InvalidHandshake;
    try write(io, fd, bytes, handshake_cap, .{ .deadline = remote_io.now(io) + 5000 });
}
pub fn receiveHandshake(io: std.Io, fd: fd_t) ![]u8 {
    const bytes = read(io, fd, remote_io.a, handshake_cap, .{ .deadline = remote_io.now(io) + 5000 }) catch |err| return switch (err) {
        error.InvalidFrame => error.InvalidHandshake,
        else => err,
    };
    errdefer remote_io.a.free(bytes);
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidHandshake;
    return bytes;
}

/// Nonblocking: gathers one frame across event-loop ticks, never reading past
/// its end, so the next frame stays in the descriptor. `timeout` (ms) abandons a
/// frame that stalls after its first byte.
pub const Reader = struct {
    max: usize,
    timeout: ?i64 = null,
    buffer: std.ArrayList(u8) = .empty,
    began: ?i64 = null,
    /// Remote links: 1 MiB frames, abandoned 5 s after their first byte.
    pub const remote: Reader = .{ .max = remote_io.cap, .timeout = 5000 };
    pub fn deinit(self: *Reader, a: std.mem.Allocator) void {
        self.buffer.deinit(a);
    }
    pub fn reset(self: *Reader) void {
        self.buffer.clearRetainingCapacity();
        self.began = null;
    }
    /// Reads until the descriptor has nothing more or the frame is whole. The
    /// returned body stays valid until `reset`. Safe on blocking descriptors.
    pub fn read(self: *Reader, io: std.Io, a: std.mem.Allocator, fd: fd_t) !?[]const u8 {
        while (true) {
            if (self.began) |time| if (self.timeout) |limit| if (remote_io.now(io) - time > limit) return error.FrameTimeout;
            const expected: usize = if (self.buffer.items.len < 4) 4 else blk: {
                const length = std.mem.readInt(u32, self.buffer.items[0..4], .big);
                if (length == 0 or length > self.max) return error.InvalidFrame;
                break :blk @as(usize, length) + 4;
            };
            if (expected > 4 and self.buffer.items.len == expected) return self.buffer.items[4..];
            var polls = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&polls, 0) == 0) return null;
            try self.buffer.ensureTotalCapacity(a, expected);
            const n = std.posix.read(fd, self.buffer.unusedCapacitySlice()[0 .. expected - self.buffer.items.len]) catch |err| switch (err) {
                error.WouldBlock => return null,
                else => return err,
            };
            if (n == 0) return error.EndOfStream;
            if (self.began == null) self.began = remote_io.now(io);
            self.buffer.items.len += n;
        }
    }
    /// Blocks for one whole frame until `until`. A passed deadline keeps the
    /// partial frame, so a later call with a new deadline resumes it.
    pub fn readUntil(self: *Reader, io: std.Io, a: std.mem.Allocator, fd: fd_t, until: remote_io.Until) ![]const u8 {
        while (true) {
            if (try self.read(io, a, fd)) |body| return body;
            try remote_io.ready(io, fd, std.posix.POLL.IN, until);
        }
    }
};

/// Nonblocking remote writer: at most 20 queued 1 MiB frames, each abandoned
/// 5 s after its first write attempt when a clock is given.
pub const Queue = struct {
    items: std.ArrayList([]u8) = .empty,
    offset: usize = 0,
    started: ?i64 = null,
    const a = remote_io.a;
    pub fn clear(self: *@This()) void {
        for (self.items.items) |item| a.free(item);
        self.items.clearRetainingCapacity();
        self.offset = 0;
        self.started = null;
    }
    pub fn deinit(self: *@This()) void {
        self.clear();
        self.items.deinit(a);
    }
    pub fn append(self: *@This(), body: []const u8) !void {
        if (self.items.items.len >= 20 or body.len == 0 or body.len > remote_io.cap) return error.TransportCapacity;
        const bytes = try a.alloc(u8, body.len + 4);
        errdefer a.free(bytes);
        bytes[0..4].* = header(body.len);
        @memcpy(bytes[4..], body);
        try self.items.append(a, bytes);
    }
    pub fn flush(self: *@This(), fd: fd_t, clock: ?std.Io) !void {
        if (self.items.items.len == 0) return;
        if (clock) |io| {
            if (self.started == null) self.started = remote_io.now(io);
            if (remote_io.now(io) - self.started.? >= 5000) return error.FrameTimeout;
        }
        const first = self.items.items[0];
        const bytes = first[self.offset..];
        const n = std.c.write(fd, bytes.ptr, bytes.len);
        switch (std.c.errno(n)) {
            .SUCCESS => self.offset += @intCast(n),
            .AGAIN, .INTR => return,
            else => return error.TransportWriteFailed,
        }
        if (self.offset == first.len) {
            a.free(self.items.orderedRemove(0));
            self.offset = 0;
            self.started = null;
        }
    }
};

test "frames round-trip over pipes and refuse empty, oversized and stopped transfers" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const Native = @import("native.zig");
    const fds = try Native.pipe();
    defer for (fds) |fd| Native.close(fd);
    try write(io, fds[1], "exact", 5, .{});
    const body = try read(io, fds[0], a, 5, .{ .deadline = remote_io.now(io) + 1000 });
    defer a.free(body);
    try std.testing.expectEqualStrings("exact", body);
    try std.testing.expectError(error.InvalidFrame, write(io, fds[1], "", 5, .{}));
    try std.testing.expectError(error.InvalidFrame, write(io, fds[1], "longer", 5, .{}));
    try remote_io.writeAll(io, fds[1], &header(6));
    try std.testing.expectError(error.InvalidFrame, read(io, fds[0], a, 5, .{}));
    var stop = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, read(io, fds[0], a, 5, .{ .stop = .flag(&stop) }));
    try std.testing.expectError(error.FrameTimeout, read(io, fds[0], a, 5, .{ .deadline = remote_io.now(io) + 20 }));
}

test "the event-loop reader takes a whole available frame in one call and leaves the next unread" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const large = try a.alloc(u8, 200 * 1024);
    defer a.free(large);
    @memset(large, 'x');
    const file = try tmp.dir.createFile(io, "frames", .{ .read = true });
    defer file.close(io);
    try file.writeStreamingAll(io, &header(large.len));
    try file.writeStreamingAll(io, large);
    try file.writeStreamingAll(io, &header(4));
    try file.writeStreamingAll(io, "next");
    const input = try tmp.dir.openFile(io, "frames", .{});
    defer input.close(io);
    var reader: Reader = .{ .max = large.len };
    defer reader.deinit(a);
    // One call, not one 64 KiB slice per event-loop tick.
    try std.testing.expectEqual(large.len, (try reader.read(io, a, input.handle)).?.len);
    reader.reset();
    try std.testing.expectEqualStrings("next", (try reader.read(io, a, input.handle)).?);
}
