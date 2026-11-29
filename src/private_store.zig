//! Owner-checked private files and small native client/connection metadata,
//! not a task store or execution queue.
const std = @import("std");
const Native = @import("native.zig");
pub const Identity = struct { uid: std.posix.uid_t, links: u64, key: [3]u64 };
/// Owner, link count and device+inode of an open descriptor, never of a path.
pub fn identity(fd: std.posix.fd_t) !Identity {
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var info: linux.Statx = undefined;
        while (true) switch (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .UID = true, .NLINK = true, .INO = true }, &info))) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.UnsafePrivateFile,
        };
        if (!info.mask.UID or !info.mask.NLINK or !info.mask.INO) return error.UnsafePrivateFile;
        return .{ .uid = info.uid, .links = info.nlink, .key = .{ info.dev_major, info.dev_minor, info.ino } };
    }
    var info: std.c.Stat = undefined;
    if (std.c.fstat(fd, &info) != 0) return error.UnsafePrivateFile;
    return .{ .uid = info.uid, .links = info.nlink, .key = .{ @intCast(info.dev), 0, info.ino } };
}
fn owned(fd: std.posix.fd_t) !void {
    if ((try identity(fd)).uid != std.c.geteuid()) return error.UnsafePrivateFile;
}
/// Open a regular file of at most `max` bytes by absolute path, refusing a final
/// symlink. `private` also requires the caller's ownership and no group/other bits.
pub fn openFile(native: Native, path: []const u8, private: bool, max: usize) !std.Io.File {
    if (!Native.absolute(path)) return error.InvalidPath;
    const fd = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    errdefer file.close(native.io);
    const stat = try file.stat(native.io);
    if (stat.kind != .file or stat.size > max) return error.InvalidFile;
    if (private) {
        try owned(fd);
        if (stat.permissions.toMode() & 0o077 != 0) return error.UnsafePrivateFile;
    }
    return file;
}
pub fn readPrivate(native: Native, a: std.mem.Allocator, path: []const u8, max: usize) ![]u8 {
    const f = try openFile(native, path, true, max);
    defer f.close(native.io);
    return Native.readAll(native.io, f, a, max);
}
pub fn directory(native: Native, path: []const u8) !std.Io.Dir {
    return openDirectory(native, path, true);
}
pub fn openDirectory(native: Native, path: []const u8, create: bool) !std.Io.Dir {
    if (!Native.absolute(path)) return error.UnsafePrivateFile;
    const missing = if (std.Io.Dir.cwd().statFile(native.io, path, .{ .follow_symlinks = false })) |_| false else |err| switch (err) {
        error.FileNotFound => true,
        else => return err,
    };
    if (missing and !create) return error.FileNotFound;
    if (missing) try std.Io.Dir.cwd().createDirPath(native.io, path);
    const fd = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true }, 0);
    var dir: std.Io.Dir = .{ .handle = fd };
    errdefer dir.close(native.io);
    try owned(fd);
    if (missing) try dir.setPermissions(native.io, .fromMode(0o700));
    const info = try (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).stat(native.io);
    if (info.kind != .directory or info.permissions.toMode() & 0o077 != 0) return error.UnsafePrivateFile;
    return dir;
}
pub fn lock(native: Native, dir: std.Io.Dir, name: []const u8) !std.Io.File {
    const fd = try std.posix.openat(dir.handle, name, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0o600);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    errdefer file.close(native.io);
    try owned(fd);
    const info = try file.stat(native.io);
    if (info.kind != .file or info.permissions.toMode() & 0o077 != 0) return error.UnsafePrivateFile;
    if (!try file.tryLock(native.io, .exclusive)) return error.ClientAlreadyStarting;
    return file;
}
// A live handoff inherits the SAME flock description across exec. Compare
// device+inode against the private lock name; a supplied FD is not authority.
pub fn inheritedLock(native: Native, dir: std.Io.Dir, fd: std.posix.fd_t) !std.Io.File {
    if (fd < 3) return error.InvalidHandoffLock;
    const held: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    const other_fd = try std.posix.openat(dir.handle, "writer.lock", .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0);
    defer Native.close(other_fd);
    try owned(fd);
    try owned(other_fd);
    for ([_]std.posix.fd_t{ fd, other_fd }) |candidate| {
        const info = try (std.Io.File{ .handle = candidate, .flags = .{ .nonblocking = false } }).stat(native.io);
        if (info.kind != .file or info.permissions.toMode() & 0o077 != 0) return error.InvalidHandoffLock;
    }
    if (!std.mem.eql(u64, &(try identity(fd)).key, &(try identity(other_fd)).key) or !try held.tryLock(native.io, .exclusive)) return error.InvalidHandoffLock;
    _ = try Native.fcntl(fd, std.posix.F.SETFD, std.posix.FD_CLOEXEC);
    return held;
}
pub fn save(native: Native, allocator: std.mem.Allocator, dir: std.Io.Dir, name: []const u8, value: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(bytes);
    if (bytes.len > 64 * 1024) return error.InvalidClientMetadata;
    try Native.atomicWrite(native.io, dir, name, bytes, .replace);
}
