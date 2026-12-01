//! Sockets, the awake clock and bounded raw transfers. Frames live in frame.zig.
const std = @import("std");
const Native = @import("native.zig");
pub const a = std.heap.page_allocator;
pub const cap = 1024 * 1024;
pub const fd_t = std.posix.fd_t;
pub fn now(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}
pub fn nonblock(fd: fd_t, enabled: bool) !void {
    const flags = try Native.fcntl(fd, std.posix.F.GETFL, 0);
    const bit: u32 = @bitCast(std.posix.O{ .NONBLOCK = true });
    _ = try Native.fcntl(fd, std.posix.F.SETFL, if (enabled) flags | bit else flags & ~bit);
}
pub fn ignorePipe() void {
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.PIPE, &action, null);
}
pub fn shutdown(fd: fd_t) void {
    _ = std.c.shutdown(fd, std.c.SHUT.RDWR);
}
pub fn duplicate(fd: fd_t) !fd_t {
    return @intCast(try Native.fcntl(fd, std.posix.F.DUPFD_CLOEXEC, 0));
}
pub fn timeout(fd: fd_t) !void {
    const duration = std.posix.timeval{ .sec = 5, .usec = 0 };
    try std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&duration));
    try std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&duration));
}
pub fn peer(fd: fd_t) !std.Io.net.IpAddress {
    var address: std.Io.Threaded.PosixAddress = undefined;
    var length: std.posix.socklen_t = @sizeOf(@TypeOf(address));
    try std.posix.getpeername(fd, &address.any, &length);
    if (address.any.family != std.posix.AF.INET and address.any.family != std.posix.AF.INET6) return error.InvalidPeerAddress;
    return std.Io.Threaded.addressFromPosix(&address);
}
pub fn requireLoopback(fd: fd_t) !void {
    const address = try peer(fd);
    if (address != .ip4 or !std.mem.eql(u8, &address.ip4.bytes, &.{ 127, 0, 0, 1 })) return error.PeerIdentityMismatch;
}
pub fn accept(listener: fd_t) !fd_t {
    var address: std.Io.Threaded.PosixAddress = undefined;
    var length: std.posix.socklen_t = @sizeOf(@TypeOf(address));
    const rc = if (@import("builtin").os.tag == .linux) std.c.accept4(listener, &address.any, &length, std.posix.SOCK.CLOEXEC) else std.c.accept(listener, &address.any, &length);
    switch (std.c.errno(rc)) {
        .SUCCESS => {},
        .AGAIN, .INTR, .CONNABORTED => return error.WouldBlock,
        else => return error.AcceptUnavailable,
    }
    const fd: fd_t = @intCast(rc);
    errdefer Native.close(fd);
    _ = try Native.fcntl(fd, std.posix.F.SETFD, std.posix.FD_CLOEXEC);
    try nonblock(fd, false);
    return fd;
}
pub fn connect(address: std.Io.net.IpAddress) !fd_t {
    const fd = std.c.socket(std.Io.Threaded.posixAddressFamily(&address), std.posix.SOCK.STREAM | (if (@import("builtin").os.tag == .linux) std.posix.SOCK.CLOEXEC else 0), 0);
    if (fd < 0) return error.ConnectionUnavailable;
    errdefer Native.close(fd);
    _ = try Native.fcntl(fd, std.posix.F.SETFD, std.posix.FD_CLOEXEC);
    try nonblock(fd, true);
    var raw: std.Io.Threaded.PosixAddress = undefined;
    const length = std.Io.Threaded.addressToPosix(&address, &raw);
    const rc = std.c.connect(fd, &raw.any, length);
    switch (std.c.errno(rc)) {
        .SUCCESS => {},
        .INPROGRESS => {
            var polls = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
            if (try std.posix.poll(&polls, 4000) == 0) return error.ConnectionTimeout;
            var failure: c_int = 0;
            var size: std.posix.socklen_t = @sizeOf(c_int);
            if (std.c.getsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.ERROR, &failure, &size) != 0 or failure != 0) return error.ConnectionUnavailable;
        },
        else => return error.ConnectionUnavailable,
    }
    try nonblock(fd, false);
    try timeout(fd);
    return fd;
}
/// Abandons a blocking transfer between polls once `stopped` returns true.
pub const Stop = struct {
    context: *anyopaque,
    stopped: *const fn (*anyopaque) bool,
    pub fn flag(value: *std.atomic.Value(bool)) Stop {
        return .{ .context = value, .stopped = struct {
            fn stopped(context: *anyopaque) bool {
                const set: *std.atomic.Value(bool) = @ptrCast(@alignCast(context));
                return set.load(.acquire);
            }
        }.stopped };
    }
};
/// A null deadline waits indefinitely; `stop` is still checked every 100 ms.
pub const Until = struct { deadline: ?i64 = null, stop: ?Stop = null };
/// Waits until `fd` reports `event`, the deadline passes or `stop` is set.
pub fn ready(io: std.Io, fd: fd_t, event: i16, until: Until) !void {
    while (true) {
        if (until.stop) |stop| if (stop.stopped(stop.context)) return error.Cancelled;
        var wait: i64 = 100;
        if (until.deadline) |deadline| {
            const remaining = deadline - now(io);
            if (remaining <= 0) return error.FrameTimeout;
            wait = @min(remaining, wait);
        }
        var polls = [_]std.posix.pollfd{.{ .fd = fd, .events = event, .revents = 0 }};
        if (try std.posix.poll(&polls, @intCast(wait)) != 0) return;
    }
}
fn isSocket(fd: fd_t) bool {
    var kind: c_int = 0;
    var size: std.posix.socklen_t = @sizeOf(c_int);
    return std.c.getsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.TYPE, &kind, &size) == 0;
}
// On sockets MSG_DONTWAIT avoids changing shared descriptor flags and prevents
// a slow-progress peer from resetting a per-syscall socket timeout. Pipes have
// no per-call flag; poll has already reported them ready.
pub fn readUntil(io: std.Io, fd: fd_t, bytes: []u8, until: Until) !void {
    const socket = isSocket(fd);
    var offset: usize = 0;
    while (offset < bytes.len) {
        try ready(io, fd, std.posix.POLL.IN, until);
        const rest = bytes[offset..];
        const n = if (socket) std.c.recv(fd, rest.ptr, rest.len, std.posix.MSG.DONTWAIT) else std.c.read(fd, rest.ptr, rest.len);
        switch (std.c.errno(n)) {
            .SUCCESS => {
                if (n == 0) return error.EndOfStream;
                offset += @intCast(n);
            },
            .AGAIN, .INTR => {},
            else => return error.TransportReadFailed,
        }
    }
}
pub fn writeUntil(io: std.Io, fd: fd_t, bytes: []const u8, until: Until) !void {
    const socket = isSocket(fd);
    var offset: usize = 0;
    while (offset < bytes.len) {
        try ready(io, fd, std.posix.POLL.OUT, until);
        const rest = bytes[offset..];
        const n = if (socket) std.c.send(fd, rest.ptr, rest.len, std.posix.MSG.DONTWAIT) else std.c.write(fd, rest.ptr, rest.len);
        switch (std.c.errno(n)) {
            .SUCCESS => {
                if (n == 0) return error.EndOfStream;
                offset += @intCast(n);
            },
            .AGAIN, .INTR => {},
            else => return error.TransportWriteFailed,
        }
    }
}
pub fn writeAll(io: std.Io, fd: fd_t, bytes: []const u8) !void {
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    try file.writeStreamingAll(io, bytes);
}
