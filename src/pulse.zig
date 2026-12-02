//! Pulse native protocol v8. The server requests PCM bytes as its buffer empties.
const std = @import("std");
const socket = @import("socket.zig");
const control = std.math.maxInt(u32);
const Command = enum(u32) { failure = 0, reply = 2, create = 3, auth = 8, name = 9, drain = 12, cork = 41, request = 61, killed = 64, _ };
pub const SampleFormat = enum(u8) {
    s16le = 3,
    float32le = 5,

    pub fn bytesPerSample(f: SampleFormat) usize {
        return switch (f) {
            .s16le => 2,
            .float32le => 4,
        };
    }
};

const Packet = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,
    fn bytes(p: *Packet, data: []const u8) void {
        @memcpy(p.buf[p.len..][0..data.len], data);
        p.len += data.len;
    }
    fn byte(p: *Packet, n: u8) void {
        p.buf[p.len] = n;
        p.len += 1;
    }
    fn raw(p: *Packet, n: u32) void {
        std.mem.writeInt(u32, p.buf[p.len..][0..4], n, .big);
        p.len += 4;
    }
    fn uint(p: *Packet, n: u32) void {
        p.byte('L');
        p.raw(n);
    }
    fn string(p: *Packet, s: []const u8) void {
        p.byte('t');
        p.bytes(s);
        p.byte(0);
    }
    fn channelMap(p: *Packet, count: u8, speaker_mask: u18) void {
        p.bytes(&.{ 'm', count });
        if (speaker_mask == 0) {
            if (count == 1) p.byte(0) else p.bytes(&.{ 1, 2 });
            return;
        }
        // PulseAudio channel positions in WAVE speaker-mask bit order.
        const positions = [_]u8{
            1, 2, 3, 7, 5, 6, 8, 9, 4, 10, 11, // front, LFE, back, wide, back center, side
            44, 45, 47, 46, 48, 50, 49, // top center, top front L/C/R, top back L/C/R
        };
        std.debug.assert(@popCount(speaker_mask) == count);
        var rest = speaker_mask;
        while (rest != 0) {
            p.byte(positions[@ctz(rest)]);
            rest &= rest - 1;
        }
    }
    fn init(cmd: Command, tag: u32) Packet {
        var p: Packet = .{};
        p.uint(@backingInt(cmd));
        p.uint(tag);
        return p;
    }
    fn send(p: *const Packet, stream: *Stream) !void {
        try stream.sendPacket(control, p.buf[0..p.len]);
    }
};
test "playback channel map preserves WAVE speaker order and defaults" {
    for ([_]struct { count: u8, mask: u18, expected: []const u8 }{
        .{ .count = 1, .mask = 0, .expected = "m\x01\x00" },
        .{ .count = 2, .mask = 0, .expected = "m\x02\x01\x02" },
        .{ .count = 1, .mask = 1, .expected = "m\x01\x01" }, // front left
        .{ .count = 2, .mask = 0x30, .expected = "m\x02\x05\x06" }, // back left and right
        .{ .count = 2, .mask = 0xc000, .expected = "m\x02\x2e\x30" }, // top front right and top back left
    }) |case| {
        var packet: Packet = .{};
        packet.channelMap(case.count, case.mask);
        try std.testing.expectEqualSlices(u8, case.expected, packet.buf[0..packet.len]);
    }
}
const Message = struct {
    bytes: []const u8,

    fn uint(m: *Message) !u32 {
        if (m.bytes.len < 5 or m.bytes[0] != 'L') return error.InvalidSoundReply;
        const value = std.mem.readInt(u32, m.bytes[1..5], .big);
        m.bytes = m.bytes[5..];
        return value;
    }
};

const Receiver = struct {
    buf: [20 + 4096]u8 = undefined,
    used: usize = 0,

    fn fill(r: *Receiver, fd: socket.Fd, end: usize) !bool {
        while (r.used < end) {
            const dest = r.buf[r.used..end];
            const n = socket.linux.recvfrom(fd, dest.ptr, dest.len, socket.linux.MSG.DONTWAIT, null, null);
            switch (socket.linux.errno(n)) {
                .SUCCESS => {
                    if (n == 0) return error.Disconnected;
                    r.used += n;
                },
                .INTR => continue,
                .AGAIN => return false,
                else => return error.ReadFailed,
            }
        }
        return true;
    }

    fn receive(r: *Receiver, fd: socket.Fd) !?Message {
        if (!try r.fill(fd, 20)) return null;
        const len = std.mem.readInt(u32, r.buf[0..4], .big);
        if (len > r.buf.len - 20 or std.mem.readInt(u32, r.buf[4..8], .big) != control) return error.InvalidSoundReply;
        const end = 20 + len;
        if (!try r.fill(fd, end)) return null;
        r.used = 0;
        return .{ .bytes = r.buf[20..end] };
    }
};
fn cookiePath(alloc: std.mem.Allocator, explicit: ?[]const u8, xdg: ?[]const u8, home: ?[]const u8) !?[]const u8 {
    if (explicit) |path| return path;
    if (xdg) |dir| {
        if (std.fs.path.isAbsolute(dir)) return try std.fs.path.join(alloc, &.{ dir, "pulse/cookie" });
    }
    return try std.fs.path.join(alloc, &.{ home orelse return null, ".config/pulse/cookie" });
}

test "explicit PulseAudio cookie takes precedence without HOME" {
    try std.testing.expectEqualStrings("/custom", (try cookiePath(std.testing.allocator, "/custom", "/other", null)).?);
    const path = (try cookiePath(std.testing.allocator, null, "/prefs", null)).?;
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("/prefs/pulse/cookie", path);
}

pub const Settings = struct {
    path: []const u8,
    cookie: [256]u8 = @splat(0),
    pub fn init(init_args: std.process.Init) !Settings {
        const env = init_args.environ_map;
        const alloc = init_args.arena.allocator();
        const runtime = env.get("XDG_RUNTIME_DIR") orelse try std.fmt.allocPrint(alloc, "/run/user/{d}", .{socket.linux.getuid()});
        const path = if (env.get("PULSE_SERVER")) |s| (if (std.mem.startsWith(u8, s, "unix:")) s[5..] else s) else try std.fs.path.join(alloc, &.{ runtime, "pulse/native" });
        var settings: Settings = .{ .path = path };
        const cookie_path = (try cookiePath(alloc, env.get("PULSE_COOKIE"), env.get("XDG_CONFIG_HOME"), env.get("HOME"))) orelse return settings;
        const cookie = std.Io.Dir.cwd().readFile(init_args.io, cookie_path, &settings.cookie) catch return settings;
        if (cookie.len != 256) settings.cookie = @splat(0);
        return settings;
    }
};
pub const Stream = struct {
    pub const max_samples_per_write = 2304;

    fd: socket.Fd,
    channel: u32,
    credit: usize,
    finished: bool = false,
    drain_tag: ?u32 = null,
    sequence: u32 = 4,
    receiver: Receiver = .{},
    setup: enum(u32) { auth = 1, name = 2, create = 3, ready } = .ready,
    create_packet: Packet = undefined,
    pending_pause: ?bool = null,
    // Keep one packet until the socket accepts its last byte.
    outgoing: [20 + max_samples_per_write * 4]u8 = undefined,
    write_pos: usize = 0,
    write_len: usize = 0,

    pub fn open(settings: *const Settings, rate: u32, channels: usize, speaker_mask: u18, format: SampleFormat) !Stream {
        const fd = try socket.connect(settings.path, socket.linux.SOCK.NONBLOCK);
        errdefer socket.close(fd);
        return start(fd, settings, rate, channels, speaker_mask, format);
    }

    fn start(fd: socket.Fd, settings: *const Settings, rate: u32, channels: usize, speaker_mask: u18, format: SampleFormat) !Stream {
        var create = Packet.init(.create, 3);
        create.string("Music");
        const count: u8 = @intCast(channels);
        create.bytes(&.{ 'a', @backingInt(format), count });
        create.raw(rate);
        create.channelMap(count, speaker_mask);
        create.uint(control);
        create.byte('N'); // default sink
        const chunk = @max(1, rate / 25) * count * @as(u32, @intCast(format.bytesPerSample()));
        create.uint(chunk * 8);
        create.byte('0');
        create.uint(chunk * 4);
        create.uint(chunk);
        create.uint(chunk);
        create.uint(0);
        create.bytes(&.{ 'v', count });
        for (0..count) |_| create.raw(65536);
        var s: Stream = .{ .fd = fd, .channel = 0, .credit = 0, .setup = .auth, .create_packet = create };
        var auth = Packet.init(.auth, 1);
        auth.uint(8);
        auth.byte('x');
        auth.raw(256);
        auth.bytes(&settings.cookie);
        try auth.send(&s);
        return s;
    }

    pub fn close(s: *Stream) void {
        socket.close(s.fd);
    }

    pub fn event(s: *Stream) !void {
        var m = try s.receiver.receive(s.fd) orelse return;
        const cmd: Command = @fromBackingInt(try m.uint());
        const tag = try m.uint();
        if (s.setup != .ready) {
            if (cmd != .reply or tag != @backingInt(s.setup)) return error.SoundRequestRejected;
            switch (s.setup) {
                .auth => {
                    var name = Packet.init(.name, 2);
                    name.string("ampz");
                    try name.send(s);
                    s.setup = .name;
                },
                .name => {
                    try s.create_packet.send(s);
                    s.setup = .create;
                },
                .create => {
                    s.channel = try m.uint();
                    _ = try m.uint();
                    s.credit = try m.uint();
                    s.setup = .ready;
                    try s.flush();
                },
                .ready => unreachable,
            }
            return;
        }
        switch (cmd) {
            .request => {
                if (try m.uint() != s.channel) return error.InvalidSoundReply;
                s.credit += try m.uint();
            },
            .reply => if (s.drain_tag == tag) {
                s.finished = true;
            },
            .failure, .killed => return error.SoundStreamEnded,
            else => {},
        }
    }
    pub fn wantsWrite(s: *const Stream) bool {
        return s.write_pos < s.write_len;
    }

    fn sendPacket(s: *Stream, channel: u32, payload: []const u8) !void {
        if (s.wantsWrite()) return error.InvalidSoundReply;
        if (payload.len > s.outgoing.len - 20) return error.SoundPacketTooLarge;
        s.outgoing[0..20].* = @splat(0);
        std.mem.writeInt(u32, s.outgoing[0..4], @intCast(payload.len), .big);
        std.mem.writeInt(u32, s.outgoing[4..8], channel, .big);
        @memcpy(s.outgoing[20..][0..payload.len], payload);
        s.write_pos = 0;
        s.write_len = 20 + payload.len;
        try s.flushBytes();
    }

    fn flushBytes(s: *Stream) !void {
        while (s.wantsWrite()) {
            const bytes = s.outgoing[s.write_pos..s.write_len];
            const n = socket.linux.sendto(s.fd, bytes.ptr, bytes.len, socket.linux.MSG.DONTWAIT | socket.linux.MSG.NOSIGNAL, null, 0);
            switch (socket.linux.errno(n)) {
                .SUCCESS => {
                    if (n == 0) return error.Disconnected;
                    s.write_pos += n;
                },
                .INTR => continue,
                .AGAIN => return,
                else => return error.Disconnected,
            }
        }
    }

    pub fn flush(s: *Stream) !void {
        try s.flushBytes();
        if (s.pending_pause) |paused| try s.pause(paused);
    }

    pub fn write(s: *Stream, bytes: []const u8) !void {
        try s.sendPacket(s.channel, bytes);
        s.credit -= bytes.len;
    }
    pub fn pause(s: *Stream, paused: bool) !void {
        if (s.setup != .ready or s.wantsWrite()) {
            s.pending_pause = paused;
            return;
        }
        s.pending_pause = null;
        var packet = Packet.init(.cork, s.sequence);
        s.sequence +%= 1;
        packet.uint(s.channel);
        packet.byte(if (paused) '1' else '0');
        try packet.send(s);
    }
    pub fn drain(s: *Stream) !void {
        var packet = Packet.init(.drain, s.sequence);
        s.sequence +%= 1;
        packet.uint(s.channel);
        try packet.send(s);
        s.drain_tag = s.sequence -% 1;
    }
};

test "only the matching drain reply finishes the stream" {
    const fds = try @import("test_socket.zig").pair();
    defer socket.close(fds[0]);
    defer socket.close(fds[1]);
    var stream: Stream = .{ .fd = fds[0], .channel = 9, .credit = 0 };
    try stream.pause(true);
    try stream.drain();
    try stream.pause(false);
    const reply_header = "\x00\x00\x00\x0a" ++ "\xff\xff\xff\xff" ++ @as([12]u8, @splat(0));
    try socket.write(fds[1], reply_header ++ "L\x00\x00\x00\x02L\x00\x00\x00\x04");
    try stream.event();
    try std.testing.expect(!stream.finished);
    try socket.write(fds[1], reply_header ++ "L\x00\x00\x00\x02L\x00\x00\x00\x05");
    try stream.event();
    try std.testing.expect(stream.finished);
}

test "fragmented setup replies advance once and apply a pending pause to the assigned channel" {
    const t = std.testing;
    const fds = try @import("test_socket.zig").pair();
    defer socket.close(fds[0]);
    defer socket.close(fds[1]);
    var s = try Stream.start(fds[0], &.{ .path = "" }, 48000, 2, 0, .float32le);
    var peer: Receiver = .{};
    try s.pause(true);

    for ([_]Command{ .auth, .name, .create }, 1..) |cmd, i| {
        var request = (try peer.receive(fds[1])).?;
        try t.expectEqual(@backingInt(cmd), try request.uint());
        try t.expectEqual(i, try request.uint());
        var reply = Packet.init(.reply, @intCast(i));
        if (cmd == .create) {
            reply.uint(7);
            reply.uint(0);
            reply.uint(32);
        }
        var header: [20]u8 = @splat(0);
        std.mem.writeInt(u32, header[0..4], @intCast(reply.len), .big);
        std.mem.writeInt(u32, header[4..8], control, .big);
        try socket.write(fds[1], header[0..3]);
        try s.event();
        try socket.write(fds[1], header[3..]);
        try socket.write(fds[1], reply.buf[0 .. reply.len - 1]);
        try s.event();
        try t.expectEqual(0, s.credit);
        try t.expect(try peer.receive(fds[1]) == null);
        try socket.write(fds[1], reply.buf[reply.len - 1 .. reply.len]);
        try s.event();
    }
    try t.expectEqual(32, s.credit);
    var cork = (try peer.receive(fds[1])).?;
    try t.expectEqual(@backingInt(Command.cork), try cork.uint());
    try t.expectEqual(4, try cork.uint());
    try t.expectEqual(7, try cork.uint());
    try t.expectEqualSlices(u8, "1", cork.bytes);
}

test "disconnect during a partial sound reply is reported" {
    const fds = try @import("test_socket.zig").pair();
    defer socket.close(fds[0]);
    var s: Stream = .{ .fd = fds[0], .channel = 1, .credit = 0 };
    try socket.write(fds[1], &.{ 0, 0, 0, 10, 255 });
    socket.close(fds[1]);
    try std.testing.expectError(error.Disconnected, s.event());
}

test "a partial PCM write resumes before a pending pause" {
    const t = std.testing;
    const fds = try @import("test_socket.zig").pair();
    defer socket.close(fds[0]);
    defer socket.close(fds[1]);
    const limit: u32 = 2048;
    const rc = socket.linux.setsockopt(fds[0], socket.linux.SOL.SOCKET, socket.linux.SO.SNDBUF, std.mem.asBytes(&limit), @sizeOf(u32));
    try t.expectEqual(socket.linux.E.SUCCESS, socket.linux.errno(rc));
    // Distinct samples reveal a resumed write that repeats or skips part of the audio.
    var pcm: [Stream.max_samples_per_write * 4]u8 = undefined;
    for (0..Stream.max_samples_per_write) |i| {
        std.mem.writeInt(u32, pcm[i * 4 ..][0..4], @intCast(i), .little);
    }
    var s: Stream = .{ .fd = fds[0], .channel = 7, .credit = pcm.len };
    try s.write(&pcm);
    try t.expect(s.wantsWrite());
    try t.expectEqual(0, s.credit);
    try s.pause(true);

    var wire: [20 + pcm.len + 20 + 16]u8 = undefined;
    var received: usize = 0;
    while (s.wantsWrite()) {
        const n = socket.linux.read(fds[1], wire[received..].ptr, wire.len - received);
        try t.expect(socket.linux.errno(n) == .SUCCESS and n > 0);
        received += n;
        try s.flush();
    }
    try socket.read(fds[1], wire[received..]);
    try t.expectEqual(pcm.len, std.mem.readInt(u32, wire[0..4], .big));
    try t.expectEqual(7, std.mem.readInt(u32, wire[4..8], .big));
    try t.expectEqualSlices(u8, &pcm, wire[20..][0..pcm.len]);
    const cork = wire[20 + pcm.len ..];
    try t.expectEqual(16, std.mem.readInt(u32, cork[0..4], .big));
    try t.expectEqual(control, std.mem.readInt(u32, cork[4..8], .big));
    try t.expectEqualSlices(u8, "L\x00\x00\x00\x29L\x00\x00\x00\x04L\x00\x00\x00\x071", cork[20..]);
}
