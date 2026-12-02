//! The two desktop services use local Unix stream sockets.
const std = @import("std");
pub const linux = std.os.linux;
pub const Fd = linux.fd_t;

pub fn connect(path: []const u8, flags: u32) !Fd {
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    if (path.len == 0 or path.len >= addr.path.len) return error.InvalidSocketPath;
    @memcpy(addr.path[0..path.len], path);
    const raw = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | flags, 0);
    if (linux.errno(raw) != .SUCCESS) return error.SocketUnavailable;
    const fd: Fd = @intCast(raw);
    errdefer close(fd);
    if (linux.errno(linux.connect(fd, &addr, @intCast(2 + path.len + 1))) != .SUCCESS) return error.ConnectionFailed;
    return fd;
}
pub fn close(fd: Fd) void {
    _ = linux.close(fd);
}
// Accumulate a message across poll iterations. During desktop initialization
// the same reader can wait for its reply before the event loop starts.
pub fn fill(fd: Fd, buffer: []u8, used: *usize, wait: bool) !bool {
    while (used.* < buffer.len) {
        const rest = buffer[used.*..];
        const n = linux.recvfrom(fd, rest.ptr, rest.len, if (wait) 0 else linux.MSG.DONTWAIT, null, null);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) return error.Disconnected;
                used.* += n;
            },
            .INTR => continue,
            .AGAIN => if (!wait) return false else return error.ReadFailed,
            else => return error.ReadFailed,
        }
    }
    return true;
}
pub fn read(fd: Fd, buffer: []u8) !void {
    var rest = buffer;
    while (rest.len != 0) {
        const n = linux.read(fd, rest.ptr, rest.len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.ReadFailed,
        }
        if (n == 0) return error.Disconnected;
        rest = rest[n..];
    }
}
pub fn write(fd: Fd, buffer: []const u8) !void {
    var rest = buffer;
    while (rest.len != 0) {
        const slice = [_]std.posix.iovec_const{.{ .base = rest.ptr, .len = rest.len }};
        const n = linux.sendmsg(fd, &.{
            .name = null,
            .namelen = 0,
            .iov = &slice,
            .iovlen = slice.len,
            .control = null,
            .controllen = 0,
            .flags = 0,
        }, linux.MSG.NOSIGNAL);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.Disconnected,
        }
        if (n == 0) return error.Disconnected;
        rest = rest[n..];
    }
}
