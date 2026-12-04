const std = @import("std");
const audio = @import("song.zig");
pub const Song = audio.Song;
const SourceInfo = audio.SourceInfo;
const Job = @import("job.zig").Job;
const pulse = @import("pulse.zig");

const SeekResult = struct { song: Song, result: anyerror!void };

fn prepareFlac(io: std.Io, song: Song, position: usize) SeekResult {
    var owned = song;
    const result = owned.flac.prepareSeek(io, position);
    return .{ .song = owned, .result = result };
}

fn loadTrack(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !Song {
    defer alloc.free(path);
    return Song.load(alloc, io, dir, path);
}

const Pending = union(enum) {
    load: Job(loadTrack),
    seek: struct { job: Job(prepareFlac), timeline: Timeline },
};

// Future.cancel joins the worker. Perform that join off the desktop thread,
// and preserve the frame index if the replacement is a seek on the same song.
fn cancelPreparation(io: std.Io, work: Pending) ?Song {
    var pending = work;
    return switch (pending) {
        .load => |*load| load.finish(io, true) catch null,
        .seek => |*seek_job| seek_job.job.finish(io, true).song,
    };
}

pub const Timeline = audio.Timeline;

const Preparation = union(enum) {
    idle,
    pending: Pending,
    canceling: struct {
        job: Job(cancelPreparation),
        next: union(enum) { stop, load: []const u8, seek: Timeline } = .stop,
    },
};

pub const Player = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    settings: pulse.Settings,
    song: ?Song = null,
    source_info: ?SourceInfo = null,
    stream: ?pulse.Stream = null,
    track: ?usize = null,
    paused: bool = false,
    reader: audio.SampleReader = .{},
    position: usize = 0,
    volume: usize = 100,
    preparation: Preparation = .idle,

    pub fn timeline(p: *const Player) ?Timeline {
        if (p.song) |*s| return .{ .rate = s.rate(), .length = s.length() };
        return switch (p.preparation) {
            .idle => null,
            .pending => |work| if (work == .seek) work.seek.timeline else null,
            .canceling => |cancel| if (cancel.next == .seek) cancel.next.seek else null,
        };
    }

    pub fn jobFd(p: *const Player) i32 {
        return switch (p.preparation) {
            .idle => -1,
            .pending => |work| switch (work) {
                .load => |job| job.fd,
                .seek => |seek_job| seek_job.job.fd,
            },
            .canceling => |cancel| cancel.job.fd,
        };
    }

    fn finishJob(p: *Player) !void {
        defer p.preparation = .idle;
        switch (p.preparation.pending) {
            .load => |*load| {
                const song = try load.finish(p.io, false);
                p.source_info = song.sourceInfo();
                p.song = song;
            },
            .seek => |*seek_job| {
                const completed = seek_job.job.finish(p.io, false);
                p.song = completed.song;
                try completed.result;
            },
        }
    }

    pub fn prepared(p: *Player) !void {
        errdefer p.stop();
        switch (p.preparation) {
            .idle => {},
            .canceling => try p.startReplacement(),
            .pending => {
                try p.finishJob();
                try p.openStream();
            },
        }
    }

    fn supersede(p: *Player) !void {
        if (p.preparation == .pending) {
            const job = try Job(cancelPreparation).start(p.io, .{ p.io, p.preparation.pending });
            p.preparation = .{ .canceling = .{ .job = job } };
        }
    }

    fn startReplacement(p: *Player) !void {
        const next = p.preparation.canceling.next;
        var old = p.preparation.canceling.job.finish(p.io, false);
        p.preparation = .idle;
        switch (next) {
            .seek => {
                // A canceled seek always hands its song back, even on a seek error.
                p.song = old.?;
                return p.seek(p.position);
            },
            .stop, .load => {
                if (old) |*song| song.deinit(p.alloc);
                if (next == .load) try p.startLoad(next.load);
            },
        }
    }

    fn discardReplacement(p: *Player) void {
        if (p.preparation != .canceling) return;
        const next = &p.preparation.canceling.next;
        if (next.* == .load) p.alloc.free(next.load);
        next.* = .stop;
    }

    pub fn stop(p: *Player) void {
        switch (p.preparation) {
            .idle => {},
            .pending => |work| p.song = cancelPreparation(p.io, work),
            .canceling => |*cancel| {
                p.discardReplacement();
                p.song = cancel.job.finish(p.io, false);
            },
        }
        p.preparation = .idle;
        p.clear();
    }

    pub fn stopPlayback(p: *Player) !void {
        try p.supersede();
        p.discardReplacement();
        p.clear();
    }

    fn clear(p: *Player) void {
        if (p.stream) |*s| s.close();
        if (p.song) |*s| s.deinit(p.alloc);
        p.stream = null;
        p.song = null;
        p.source_info = null;
        p.track = null;
        p.position = 0;
        p.paused = false;
    }
    pub fn play(p: *Player, idx: usize, path: []const u8) !void {
        try p.stopPlayback();
        const owned_path = try p.alloc.dupe(u8, path);
        if (p.preparation == .canceling) {
            p.preparation.canceling.next = .{ .load = owned_path };
        } else try p.startLoad(owned_path);
        p.track = idx;
    }

    fn startLoad(p: *Player, path: []const u8) !void {
        errdefer p.alloc.free(path);
        const job = try Job(loadTrack).start(p.io, .{ p.alloc, p.io, p.dir, path });
        p.preparation = .{ .pending = .{ .load = job } };
    }

    pub fn seek(p: *Player, target: usize) !void {
        const song = p.song orelse {
            const info = p.timeline() orelse return;
            try p.supersede();
            p.position = @min(target, info.length - 1);
            p.preparation.canceling.next = .{ .seek = info };
            return;
        };
        if (p.stream) |*s| s.close();
        p.stream = null;
        errdefer p.stop();
        p.position = @min(target, song.length() - 1);
        if (song == .flac) {
            const info: Timeline = .{ .rate = song.rate(), .length = song.length() };
            const job = try Job(prepareFlac).start(p.io, .{ p.io, song, p.position });
            p.preparation = .{ .pending = .{ .seek = .{ .job = job, .timeline = info } } };
            p.song = null; // Only the worker owns the compressed data and mutable frame index.
            return;
        }
        try p.openStream();
    }

    fn openStream(p: *Player) !void {
        const song = &p.song.?;
        try p.reader.reset(song, p.position);
        p.stream = try pulse.Stream.open(&p.settings, song.rate(), song.channels(), song.speakerMask(), song.outputFormat());
        if (p.paused) try p.stream.?.pause(true);
    }
    pub fn toggle(p: *Player) !void {
        if (p.stream) |*s| {
            try s.pause(!p.paused);
            p.paused = !p.paused;
        } else if (p.track != null and p.jobFd() >= 0) p.paused = !p.paused;
    }
    pub fn pump(p: *Player) !void {
        const song = if (p.song) |*track| track else return;
        const s = if (p.stream) |*stream| stream else return;
        if (p.paused or s.drain_tag != null) return;
        const channels = song.channels();
        const format = song.outputFormat();
        const frame_bytes = channels * format.bytesPerSample();
        var pcm: [pulse.Stream.max_samples_per_write]i32 = undefined;
        var bytes: [pcm.len * 4]u8 = undefined;
        while (!s.wantsWrite() and s.credit >= frame_bytes and p.position < song.length()) {
            const frames = @min(s.credit / frame_bytes, song.length() - p.position, pcm.len / channels);
            const samples = try p.reader.read(song, p.position, pcm[0 .. frames * channels]);
            try s.write(@import("pcm.zig").encode(format, p.volume, samples, &bytes));
            p.position += samples.len / channels;
        }
        if (!s.wantsWrite() and p.position == song.length()) try s.drain();
    }
};

test "playback obeys byte credit, applies volume and drains once at the trimmed end" {
    const socket = @import("socket.zig");
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(io, .{ .sub_path = "mono.mp3", .data = @embedFile("fixtures/mono.mp3") });
    var p: Player = .{ .alloc = std.testing.allocator, .io = io, .dir = dir.dir, .settings = .{ .path = "" }, .volume = 50 };
    defer p.stop();
    p.song = try Song.load(p.alloc, io, p.dir, "mono.mp3");
    const song = &p.song.?.mp3;
    try p.reader.reset(&p.song.?, p.position);
    const fds = try @import("test_socket.zig").pair();
    defer socket.close(fds[1]);
    p.stream = .{ .fd = fds[0], .channel = 17, .credit = 3 };

    // A single leftover byte cannot hold another complete mono sample.
    try p.pump();
    try std.testing.expectEqual(1, p.position);
    try std.testing.expectEqual(1, p.stream.?.credit);
    try p.pump();
    try std.testing.expectEqual(1, p.position);

    // A PulseAudio REQUEST grants enough additional bytes to finish the clip.
    const request = "\x00\x00\x00\x14" ++ "\xff\xff\xff\xff" ++ @as([12]u8, @splat(0)) ++
        "L\x00\x00\x00\x3dL\xff\xff\xff\xffL\x00\x00\x00\x11L\x00\x00\x20\x00";
    try socket.write(fds[1], request);
    try p.stream.?.event();
    try p.pump();
    try std.testing.expectEqual(song.length, p.position);
    try std.testing.expect(p.stream.?.drain_tag != null);
    try p.pump();

    var pcm: [3040 * 2]u8 = undefined;
    var pos: usize = 0;
    var header: [20]u8 = undefined;
    while (pos < pcm.len) {
        try socket.read(fds[1], &header);
        try std.testing.expectEqual(17, std.mem.readInt(u32, header[4..8], .big));
        const size = std.mem.readInt(u32, header[0..4], .big);
        try std.testing.expect(size > 0 and size % 2 == 0 and size <= pcm.len - pos);
        try socket.read(fds[1], pcm[pos..][0..size]);
        pos += size;
    }
    for ([_]usize{ 0, 37, 101, 333, 3039 }, [_]i16{ 221, -4390, -5423, -4575, 3339 }) |sample, reference| {
        const actual = std.mem.readInt(i16, pcm[sample * 2 ..][0..2], .little);
        try std.testing.expect(@abs(@as(i32, actual) - @divTrunc(reference, 2)) <= 1);
    }
    try socket.read(fds[1], &header);
    try std.testing.expectEqual(15, std.mem.readInt(u32, header[0..4], .big));
    try std.testing.expectEqual(0xffffffff, std.mem.readInt(u32, header[4..8], .big));
    var drain: [15]u8 = undefined;
    try socket.read(fds[1], &drain);
    try std.testing.expectEqualSlices(u8, "L\x00\x00\x00\x0cL\x00\x00\x00\x04L\x00\x00\x00\x11", &drain);
    try std.testing.expectError(error.ReadFailed, socket.read(fds[1], header[0..1]));
}

test "pause and resume remain available after all samples have been submitted" {
    const sock = @import("socket.zig");
    const fds = try @import("test_socket.zig").pair();
    defer sock.close(fds[1]);
    var p: Player = .{ .alloc = std.testing.allocator, .io = std.testing.io, .dir = .cwd(), .settings = .{ .path = "" }, .stream = .{ .fd = fds[0], .channel = 9, .credit = 0 } };
    defer p.stop();
    try p.stream.?.drain();
    try p.toggle();
    try std.testing.expect(p.paused);
    try p.toggle();
    try std.testing.expect(!p.paused);
    try std.testing.expectEqual(@as(?u32, 4), p.stream.?.drain_tag);
    try std.testing.expectEqual(7, p.stream.?.sequence);
}

test "WAV library track streams stereo PCM from a frame offset with volume and byte credit" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{ .iterate = true });
    defer dir.cleanup();
    const path = "Artist/Album/Evening.WaV";
    const file = "RIFF\x46\x00\x00\x00WAVEJUNK\x01\x00\x00\x00x\x00" ++
        "fmt \x10\x00\x00\x00\x01\x00\x02\x00\x44\xac\x00\x00\x10\xb1\x02\x00\x04\x00\x10\x00" ++
        "data\x0c\x00\x00\x00\x01\x00\x02\x00\x00\x80\xfe\x7f\xf6\xff\x14\x00JUNK\x04\x00\x00\x00tail";
    try dir.dir.createDirPath(io, "Artist/Album");
    try dir.dir.writeFile(io, .{ .sub_path = path, .data = file });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tracks = try @import("library.zig").scan(arena.allocator(), std.testing.allocator, io, dir.dir);
    try std.testing.expectEqual(1, tracks.len);
    try std.testing.expectEqualStrings("Artist", tracks[0].artist);
    try std.testing.expectEqualStrings("Album", tracks[0].album);
    try std.testing.expectEqualStrings("Evening", tracks[0].title);

    var p: Player = .{ .alloc = std.testing.allocator, .io = io, .dir = dir.dir, .settings = .{ .path = "" }, .volume = 50 };
    defer p.stop();
    p.song = try Song.load(p.alloc, io, p.dir, tracks[0].path);
    try std.testing.expectEqual(44100, p.song.?.rate());
    try std.testing.expectEqual(3, p.song.?.length());
    p.position = 1;
    const socket = @import("socket.zig");
    const fds = try @import("test_socket.zig").pair();
    defer socket.close(fds[1]);
    p.stream = .{ .fd = fds[0], .channel = 17, .credit = 7 };
    for ([_][]const u8{ "\x00\xc0\xff\x3f", "\xfb\xff\x0a\x00" }, 0..) |expected, i| {
        try p.pump();
        try std.testing.expectEqual(2 + i, p.position);
        var packet: [24]u8 = undefined;
        try socket.read(fds[1], &packet);
        try std.testing.expectEqual(4, std.mem.readInt(u32, packet[0..4], .big));
        try std.testing.expectEqualSlices(u8, expected, packet[20..]);
        p.stream.?.credit += 4;
    }
    try std.testing.expect(p.stream.?.drain_tag != null);
}

test "variable FLAC with unknown duration, speaker assignments and repeated artists" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "variable.flac", .data = @embedFile("fixtures/variable.flac") });
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const tracks = try @import("library.zig").scan(arena.allocator(), t.allocator, t.io, tmp.dir);
    try t.expectEqualStrings("Lead, Guest", tracks[0].artist);
    try t.expect(tracks[0].hasArtist("Guest"));
    try t.expectEqual(2, tracks[0].disc);
    var player: Player = .{ .alloc = t.allocator, .io = t.io, .dir = tmp.dir, .settings = .{ .path = "" } };
    defer player.stop();
    player.song = try Song.load(t.allocator, t.io, tmp.dir, tracks[0].path);
    const song = &player.song.?;
    try t.expectEqual(49, song.length());
    try t.expectEqual(0x30, song.flac.speaker_mask);
    var out: [98]i32 = undefined;
    try song.flac.read(0, &out);
    // Left/side ramp with escaped zero-width residuals, then side/right
    // with wasted bits and a 5-bit Rice escape, then independent constants.
    for (0..16) |i| {
        const left: i16 = -32760 + @as(i16, @intCast(4 * i));
        try t.expectEqualSlices(i32, &.{ left, left - 8 }, out[2 * i ..][0..2]);
    }
    for (0..32) |i| {
        const amplitude: i16 = 32766 - @as(i16, @intCast(2 * i));
        const left = if (i % 2 == 0) amplitude else -amplitude;
        try t.expectEqualSlices(i32, &.{ left, -left }, out[32 + 2 * i ..][0..2]);
    }
    try t.expectEqualSlices(i32, &.{ -32768, 32767 }, out[96..]);

    const socket = @import("socket.zig");
    const fds = try @import("test_socket.zig").pair();
    defer socket.close(fds[1]);
    player.stream = .{ .fd = fds[0], .channel = 1, .credit = out.len * 2 };
    try player.pump();
    try t.expectEqual(song.length(), player.position);
    try t.expect(player.stream.?.drain_tag != null);
    var packet: [20 + out.len * 2]u8 = undefined;
    try socket.read(fds[1], &packet);
    try t.expectEqual(out.len * 2, std.mem.readInt(u32, packet[0..4], .big));
    for (out, 0..) |sample, i| try t.expectEqual(sample, std.mem.readInt(i16, packet[20 + i * 2 ..][0..2], .little));
}

test "24-bit WAV and FLAC preserve source PCM in PulseAudio packets across seeks and volume changes" {
    const t = std.testing;
    const socket = @import("socket.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]struct { name: []const u8, data: []const u8, channels: usize }{
        .{ .name = "mono.wav", .data = @embedFile("fixtures/mono24.wav"), .channels = 1 },
        .{ .name = "mono.flac", .data = @embedFile("fixtures/mono24.flac"), .channels = 1 },
        .{ .name = "stereo.wav", .data = @embedFile("fixtures/stereo24.wav"), .channels = 2 },
        .{ .name = "stereo.flac", .data = @embedFile("fixtures/stereo24.flac"), .channels = 2 },
    }) |clip| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = clip.name, .data = clip.data });
        var p: Player = .{ .alloc = t.allocator, .io = t.io, .dir = tmp.dir, .settings = .{ .path = "" } };
        defer p.stop();
        p.song = try Song.load(p.alloc, t.io, tmp.dir, clip.name);
        try t.expectEqual(pulse.SampleFormat.float32le, p.song.?.outputFormat());
        try t.expectEqual(321, p.song.?.length());
        try t.expectEqual(48000, p.song.?.rate());
        try t.expectEqual(clip.channels, p.song.?.channels());
        const fds = try @import("test_socket.zig").pair();
        defer socket.close(fds[1]);
        const frame_bytes = 4 * clip.channels;
        p.stream = .{ .fd = fds[0], .channel = 7, .credit = frame_bytes - 1 };
        try p.pump();
        try t.expectEqual(0, p.position);
        for ([_]struct { start: usize, frames: usize, volume: usize }{
            .{ .start = 63, .frames = 71, .volume = 50 },
            .{ .start = 0, .frames = 321, .volume = 100 },
        }) |part| {
            p.position = part.start;
            p.volume = part.volume;
            p.stream.?.credit += part.frames * frame_bytes;
            try p.pump();
            try t.expectEqual(part.start + part.frames, p.position);
            try t.expectEqual(frame_bytes - 1, p.stream.?.credit);
            var header: [20]u8 = undefined;
            try socket.read(fds[1], &header);
            try t.expectEqual(part.frames * frame_bytes, std.mem.readInt(u32, header[0..4], .big));
            var payload: [321 * 8]u8 = undefined;
            try socket.read(fds[1], payload[0 .. part.frames * frame_bytes]);
            // The source starts with both extrema and single-LSB values,
            // followed by a ramp. The stereo right channel is the complement.
            const edges = [_]i32{ -8388608, 8388607, -1, 1, 0, 255, -257, 65537 };
            for (0..part.frames) |i| {
                const frame = i + part.start;
                const left = if (frame < edges.len) edges[frame] else @as(i32, @intCast((frame * 65537 + 19) % 16777216)) - 8388608;
                for (0..clip.channels) |ch| {
                    const offset = (i * clip.channels + ch) * 4;
                    const value: f32 = @bitCast(std.mem.readInt(u32, payload[offset..][0..4], .little));
                    const sample: f32 = @floatFromInt(if (ch == 0) left else ~left);
                    try t.expectEqual(sample, value * (if (part.volume == 100) @as(f32, 8388608) else @as(f32, 16777216)));
                }
            }
        }
        try t.expect(p.stream.?.drain_tag != null);
    }
}

test "playback reports the bitrate of encoded audio across track changes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var p: Player = .{ .alloc = t.allocator, .io = t.io, .dir = tmp.dir, .settings = .{ .path = "" } };
    defer p.stop();
    inline for (.{
        .{ "mono.mp3", SourceInfo{ .format = .MP3, .kbps = 24 } },
        .{ "stereo.mp3", SourceInfo{ .format = .MP3, .kbps = 103 } }, // Variable bitrate, with a Xing header.
        .{ "mono24.wav", SourceInfo{ .format = .WAV, .kbps = 1152 } },
        .{ "stereo24.wav", SourceInfo{ .format = .WAV, .kbps = 3072 } }, // 24 valid bits stored in 32.
        .{ "stereo.flac", SourceInfo{ .format = .FLAC, .kbps = 303 } },
    }, 0..) |clip, i| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = clip[0], .data = @embedFile("fixtures/" ++ clip[0]) });
        try p.play(i, clip[0]);
        try t.expect(p.source_info == null);
        try p.finishJob();
        try t.expectEqual(clip[1], p.source_info.?);
    }
}

test "replacing background loads and seeks preserves the selected track and samples" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "first.mp3", .data = @embedFile("fixtures/low-bitrate.mp3") });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "second.flac", .data = @embedFile("fixtures/variable.flac") });
    var player: Player = .{ .alloc = t.allocator, .io = t.io, .dir = tmp.dir, .settings = .{ .path = "" } };
    defer player.stop();
    try player.play(1, "first.mp3");
    var path = "second.flac".*;
    try player.play(2, &path);
    @memset(&path, 'X');
    try t.expectEqual(@as(?usize, 2), player.track);
    try t.expect(player.song == null and player.jobFd() >= 0);
    try t.expect(player.preparation == .canceling);
    try player.startReplacement();
    try player.finishJob();
    var samples: [2]i32 = undefined;
    const ch = player.song.?.channels();
    try player.song.?.flac.read(1, samples[0..ch]);
    const length = player.timeline().?.length;
    try player.seek(length - 1);
    try t.expect(player.song == null and player.timeline().?.length == length);
    try t.expectEqual(SourceInfo{ .format = .FLAC, .kbps = 940 }, player.source_info.?);
    try player.toggle();
    try player.seek(1);
    try t.expect(player.preparation == .canceling);
    try player.startReplacement();
    try player.finishJob();
    try t.expect(player.paused);
    try t.expectEqual(1, player.position);
    var actual: [2]i32 = undefined;
    try player.song.?.flac.read(1, actual[0..ch]);
    try t.expectEqualSlices(i32, samples[0..ch], actual[0..ch]);
    try player.seek(length - 1);
    player.stop();
    try t.expect(player.timeline() == null and player.jobFd() == -1);
    try t.expect(player.source_info == null);
}

test "stopping a queued track replacement discards the path and the canceled seek" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "track.flac", .data = @embedFile("fixtures/variable.flac") });
    var player: Player = .{ .alloc = t.allocator, .io = t.io, .dir = tmp.dir, .settings = .{ .path = "" } };
    defer player.stop();
    player.song = try Song.load(t.allocator, t.io, tmp.dir, "track.flac");
    try player.seek(1);
    try player.play(2, "next.mp3");
    try t.expect(player.timeline() == null);
    try player.seek(5);
    try player.stopPlayback();
    try player.prepared();
    try t.expect(player.song == null and player.track == null);
    try t.expectEqual(-1, player.jobFd());
    try player.prepared();
    try t.expect(player.stream == null);
}
