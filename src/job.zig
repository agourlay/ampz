//! A cancellable I/O task with a completion descriptor for the desktop poll loop.
const std = @import("std");
const sock = @import("socket.zig");

pub fn Job(comptime function: anytype) type {
    const Result = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
    const Args = std.meta.ArgsTuple(@TypeOf(function));
    return struct {
        fd: sock.Fd,
        future: std.Io.Future(Result),

        pub fn start(io: std.Io, args: Args) !@This() {
            const raw = sock.linux.eventfd(0, sock.linux.EFD.CLOEXEC | sock.linux.EFD.NONBLOCK);
            if (sock.linux.errno(raw) != .SUCCESS) return error.CannotCreateNotification;
            const fd: sock.Fd = @intCast(raw);
            errdefer sock.close(fd);
            return .{ .fd = fd, .future = try io.concurrent(run, .{ fd, args }) };
        }

        fn run(fd: sock.Fd, args: Args) Result {
            defer {
                const signal = std.mem.toBytes(@as(u64, 1));
                while (sock.linux.errno(sock.linux.write(fd, &signal, signal.len)) == .INTR) {}
            }
            return @call(.auto, function, args);
        }

        pub fn finish(job: *@This(), io: std.Io, cancel: bool) Result {
            defer sock.close(job.fd);
            return if (cancel) job.future.cancel(io) else job.future.await(io);
        }
    };
}
