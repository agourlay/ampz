const std = @import("std");
const mp3 = @import("mp3.zig");
const Wav = @import("wav.zig").Wav;
const Flac = @import("flac.zig").Flac;
const Job = @import("job.zig").Job;
const pulse = @import("pulse.zig");

const Trimming = struct { lead: usize = 0, tail: usize = 0 };
fn xing(first: mp3.Frame) ?Trimming {
    const start = first.h.dataStart();
    // LAME keeps Info/Xing at the same offset with or without CRC protection.
    if (first.h.crc) {
        if (xingAt(first.bytes[start - 2 ..])) |trim| return trim;
    }
    return xingAt(first.bytes[start..]);
}

fn xingAt(bytes: []const u8) ?Trimming {
    if (bytes.len < 8) return null;
    const tag = bytes[0..4];
    if (!std.mem.eql(u8, tag, "Info") and !std.mem.eql(u8, tag, "Xing")) return null;
    const flags = std.mem.readInt(u32, bytes[4..8], .big);
    var enc: usize = 8;
    for ([_]usize{ 4, 4, 100, 4 }, 0..) |size, i| {
        if (flags & (@as(u32, 1) << @intCast(i)) != 0) enc += size;
    }
    if (enc + 24 > bytes.len) return .{};
    const name = bytes[enc..][0..4];
    if (!std.mem.eql(u8, name, "LAME") and !std.mem.eql(u8, name, "Lavc") and !std.mem.eql(u8, name, "Lavf")) return .{};
    const gap = std.mem.readInt(u24, bytes[enc + 21 ..][0..3], .big);
    if (gap == 0) return .{};
    return .{ .lead = (gap >> 12) + 529, .tail = (gap & 4095) -| 529 };
}

const Mp3Song = struct {
    data: []const u8,
    frames: []usize,
    audio_bytes: usize,
    format: mp3.Header,
    lead: usize,
    length: usize,
    pub fn load(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !Mp3Song {
        const data = try dir.readFileAlloc(io, path, alloc, .unlimited);
        errdefer alloc.free(data);
        var frames: std.ArrayList(usize) = .empty;
        defer frames.deinit(alloc);
        const audio = mp3.withoutTrailingTags(data);
        var pos = mp3.tagSize(audio);
        const first = try mp3.nextCancelable(audio, &pos, io) orelse return error.NoLayerIIIFrames;
        const trim = xing(first);
        var audio_bytes: usize = if (trim == null) first.h.size else 0;
        if (trim == null) try frames.append(alloc, pos - first.h.size);
        while (try mp3.nextCancelable(audio, &pos, io)) |frame| {
            if (frames.items.len % 256 == 0) try io.checkCancel();
            if (frame.h.rate != first.h.rate or frame.h.channels != first.h.channels) return error.ChangingAudioFormat;
            try frames.append(alloc, pos - frame.h.size);
            audio_bytes += frame.h.size;
        }
        const total = frames.items.len * first.h.samples();
        const gap = trim orelse Trimming{};
        if (total <= gap.lead + gap.tail) return error.EmptyTrack;
        return .{ .data = data, .frames = try frames.toOwnedSlice(alloc), .audio_bytes = audio_bytes, .format = first.h, .lead = gap.lead, .length = total - gap.lead - gap.tail };
    }
    pub fn deinit(s: *Mp3Song, alloc: std.mem.Allocator) void {
        alloc.free(s.data);
        alloc.free(s.frames);
    }
    pub fn prime(s: *const Mp3Song, frame: usize, d: *mp3.Decoder, buf: *[2304]i16) !void {
        d.* = .{};
        // Two complete frames rebuild the hybrid overlap and synthesis history.
        const first = frame -| 2;
        var previous = first;
        var remaining = d.reservoir.len;
        while (remaining > 0 and previous > 0) {
            previous -= 1;
            const bytes = s.data[s.frames[previous]..];
            const h = mp3.Header.parse(bytes).?;
            const n = @min(remaining, h.size - h.dataStart());
            @memcpy(d.reservoir[remaining - n .. remaining], bytes[h.size - n .. h.size]);
            remaining -= n;
        }
        d.available = d.reservoir.len - remaining;
        @memmove(d.reservoir[0..d.available], d.reservoir[remaining..]);
        for (first..frame) |i| try s.decode(i, d, buf);
    }
    pub fn decode(s: *const Mp3Song, i: usize, d: *mp3.Decoder, buf: *[2304]i16) !void {
        const bytes = s.data[s.frames[i]..];
        const h = mp3.Header.parse(bytes).?;
        _ = try d.decode(h, bytes[0..h.size], buf);
    }
};
const SourceInfo = struct {
    format: enum { MP3, WAV, FLAC },
    kbps: u128,

    fn bitrate(bytes: usize, rate: u32, frames: usize) u128 {
        const denominator = @as(u128, frames) * 1000;
        return (@as(u128, bytes) * 8 * rate + denominator / 2) / denominator;
    }

    pub fn label(info: SourceInfo, buf: []u8) ![]const u8 {
        if (info.kbps == 0) return std.fmt.bufPrint(buf, "{s} <1 kbps", .{@tagName(info.format)});
        return std.fmt.bufPrint(buf, "{s} {d} kbps", .{ @tagName(info.format), info.kbps });
    }
};

pub const Song = union(enum) {
    mp3: Mp3Song,
    wav: Wav,
    flac: Flac,

    pub fn load(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !Song {
        const ext = std.fs.path.extension(path);
        if (std.ascii.eqlIgnoreCase(ext, ".flac")) return .{ .flac = try Flac.open(alloc, io, dir, path) };
        if (std.ascii.eqlIgnoreCase(ext, ".wav")) return .{ .wav = try Wav.open(io, dir, path) };
        return .{ .mp3 = try Mp3Song.load(alloc, io, dir, path) };
    }
    pub fn deinit(s: *Song, alloc: std.mem.Allocator) void {
        switch (s.*) {
            .mp3 => |*track| track.deinit(alloc),
            .wav => |track| track.close(),
            .flac => |*track| track.deinit(),
        }
    }
    pub fn rate(s: *const Song) u32 {
        return switch (s.*) {
            inline else => |track| track.format.rate,
        };
    }
    fn sourceInfo(s: *const Song) SourceInfo {
        return switch (s.*) {
            // Count all encoded samples represented by the audio frames, including encoder delay and padding.
            .mp3 => |m| .{ .format = .MP3, .kbps = SourceInfo.bitrate(m.audio_bytes, m.format.rate, m.frames.len * m.format.samples()) },
            .wav => |w| .{ .format = .WAV, .kbps = SourceInfo.bitrate(w.format.container_bytes * w.format.channels, w.format.rate, 1) },
            .flac => |f| .{ .format = .FLAC, .kbps = SourceInfo.bitrate(f.data.len, f.format.rate, f.length) },
        };
    }
    fn outputFormat(s: *const Song) pulse.SampleFormat {
        return switch (s.*) {
            .mp3 => .s16le,
            inline .wav, .flac => |track| if (track.format.depth == 24) .float32le else .s16le,
        };
    }
    fn channels(s: *const Song) usize {
        return switch (s.*) {
            inline else => |track| track.format.channels,
        };
    }
    pub fn length(s: *const Song) usize {
        return switch (s.*) {
            inline else => |track| track.length,
        };
    }
};
const SeekResult = struct { song: Song, failure: ?anyerror = null };

fn prepareFlac(io: std.Io, song: Song, position: usize) SeekResult {
    var result: SeekResult = .{ .song = song };
    result.song.flac.prepareSeek(io, position) catch |err| {
        result.failure = err;
    };
    return result;
}

fn loadTrack(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !Song {
    defer alloc.free(path);
    return Song.load(alloc, io, dir, path);
}

const Pending = union(enum) {
    load: Job(loadTrack),
    seek: Job(prepareFlac),
};

// Future.cancel joins the worker. Perform that join off the desktop thread,
// and preserve the frame index if the replacement is a seek on the same song.
fn cancelPreparation(io: std.Io, work: Pending) ?Song {
    var pending = work;
    return switch (pending) {
        .load => |*load| load.finish(io, true) catch null,
        .seek => |*seek_job| seek_job.finish(io, true).song,
    };
}

pub const Timeline = struct { rate: u32, length: usize };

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
    decoder: mp3.Decoder = .{},
    buffer: [2304]i16 = undefined,
    position: usize = 0,
    decoded_frame: ?usize = null,
    volume: usize = 100,
    pending: ?Pending = null,
    seeking: ?Timeline = null,
    canceling: ?Job(cancelPreparation) = null,
    replacement: union(enum) { stop, load: []const u8, seek: usize } = .stop,

    pub fn timeline(p: *const Player) ?Timeline {
        if (p.song) |*s| return .{ .rate = s.rate(), .length = s.length() };
        return p.seeking;
    }

    pub fn jobFd(p: *const Player) i32 {
        if (p.canceling) |job| return job.fd;
        return switch (p.pending orelse return -1) {
            inline else => |job| job.fd,
        };
    }

    fn finishJob(p: *Player, cancel: bool) !void {
        const job = if (p.pending) |*j| j else return;
        defer p.pending = null;
        switch (job.*) {
            .load => |*load| {
                p.song = try load.finish(p.io, cancel);
                p.source_info = p.song.?.sourceInfo();
            },
            .seek => |*seek_job| {
                const result = seek_job.finish(p.io, cancel);
                p.seeking = null;
                p.song = result.song;
                if (result.failure) |err| return err;
            },
        }
    }

    pub fn prepared(p: *Player) !void {
        errdefer p.stop();
        if (p.canceling != null) return p.startReplacement();
        try p.finishJob(false);
        try p.openStream();
    }

    fn supersede(p: *Player) !void {
        if (p.pending) |work| {
            p.canceling = try Job(cancelPreparation).start(p.io, .{ p.io, work });
            p.pending = null;
        }
    }

    fn startReplacement(p: *Player) !void {
        var old = p.canceling.?.finish(p.io, false);
        p.canceling = null;
        const next = p.replacement;
        p.replacement = .stop;
        if (next == .seek) {
            p.song = old.?;
            p.seeking = null;
            return p.seek(next.seek);
        }
        if (old) |*song| song.deinit(p.alloc);
        if (next == .load) try p.startLoad(next.load);
    }

    fn discardReplacement(p: *Player) void {
        if (p.replacement == .load) p.alloc.free(p.replacement.load);
        p.replacement = .stop;
    }

    pub fn stop(p: *Player) void {
        p.discardReplacement();
        if (p.canceling) |*job| {
            p.song = job.finish(p.io, false);
            p.canceling = null;
        }
        p.finishJob(true) catch {};
        p.clear();
    }

    pub fn stopPlayback(p: *Player) !void {
        try p.supersede();
        p.discardReplacement();
        p.clear();
    }

    fn clear(p: *Player) void {
        p.seeking = null;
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
        if (p.canceling != null) {
            p.replacement = .{ .load = owned_path };
        } else try p.startLoad(owned_path);
        p.track = idx;
    }

    fn startLoad(p: *Player, path: []const u8) !void {
        errdefer p.alloc.free(path);
        p.pending = .{ .load = try Job(loadTrack).start(p.io, .{ p.alloc, p.io, p.dir, path }) };
    }

    pub fn seek(p: *Player, target: usize) !void {
        if (p.seeking) |info| {
            try p.supersede();
            p.position = @min(target, info.length - 1);
            p.replacement = .{ .seek = p.position };
            return;
        }
        const song = p.song orelse return;
        if (p.stream) |*s| s.close();
        p.stream = null;
        errdefer p.stop();
        p.position = @min(target, song.length() - 1);
        if (song == .flac) {
            p.pending = .{ .seek = try Job(prepareFlac).start(p.io, .{ p.io, song, p.position }) };
            p.seeking = .{ .rate = song.rate(), .length = song.length() };
            p.song = null; // Only the worker owns the compressed data and mutable frame index.
            return;
        }
        try p.openStream();
    }

    fn openStream(p: *Player) !void {
        const song = &p.song.?;
        p.decoded_frame = null;
        if (song.* == .mp3) {
            const track = &song.mp3;
            try track.prime((p.position + track.lead) / track.format.samples(), &p.decoder, &p.buffer);
        }
        const speaker_mask = switch (song.*) {
            .wav => |track| track.format.speaker_mask,
            .flac => |track| track.speaker_mask,
            .mp3 => 0,
        };
        p.stream = try pulse.Stream.open(&p.settings, song.rate(), song.channels(), speaker_mask, song.outputFormat());
        if (p.paused) try p.stream.?.pause(true);
    }
    pub fn toggle(p: *Player) !void {
        if (p.stream) |*s| {
            try s.pause(!p.paused);
            p.paused = !p.paused;
        } else if (p.track != null and p.jobFd() >= 0) p.paused = !p.paused;
    }
    fn readSamples(p: *Player, song: *Song, out: []i32) ![]const i32 {
        switch (song.*) {
            inline .wav, .flac => |*track| {
                try track.read(p.position, out);
                return out;
            },
            .mp3 => |track| {
                const channels = track.format.channels;
                const samples_per_frame = track.format.samples();
                const position = p.position + track.lead;
                const frame_index = position / samples_per_frame;
                if (p.decoded_frame != frame_index) {
                    try track.decode(frame_index, &p.decoder, &p.buffer);
                    p.decoded_frame = frame_index;
                }
                const offset = (position % samples_per_frame) * channels;
                const frame_samples = p.buffer[offset .. samples_per_frame * channels];
                const samples = out[0..@min(out.len, frame_samples.len)];
                for (frame_samples[0..samples.len], samples) |sample, *dest| dest.* = sample;
                return samples;
            },
        }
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
            const samples = try p.readSamples(song, pcm[0 .. frames * channels]);
            try s.write(encodePcm(format, p.volume, samples, &bytes));
            p.position += samples.len / channels;
        }
        if (!s.wantsWrite() and p.position == song.length()) try s.drain();
    }
};

fn encodePcm(format: pulse.SampleFormat, volume: usize, samples: []const i32, out: []u8) []const u8 {
    const bytes = out[0 .. samples.len * format.bytesPerSample()];
    switch (format) {
        .s16le => for (samples, 0..) |sample, i| {
            const scaled = @divTrunc(sample * @as(i32, @intCast(volume)), 100);
            std.mem.writeInt(i16, bytes[i * 2 ..][0..2], @intCast(scaled), .little);
        },
        .float32le => {
            // Every signed 24-bit sample divided by 2^23 is exactly representable at unity gain.
            const gain = @as(f64, @floatFromInt(volume)) / (100.0 * 8388608.0);
            for (samples, 0..) |sample, i| {
                const scaled: f32 = @floatCast(@as(f64, @floatFromInt(sample)) * gain);
                std.mem.writeInt(u32, bytes[i * 4 ..][0..4], @bitCast(scaled), .little);
            }
        },
    }
    return bytes;
}

test "tagged folder to trimmed mono and stereo PCM" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{ .iterate = true });
    defer dir.cleanup();
    try dir.dir.createDirPath(io, "nested");
    try dir.dir.writeFile(io, .{ .sub_path = "nested/first.MP3", .data = @embedFile("fixtures/mono.mp3") });
    try dir.dir.writeFile(io, .{ .sub_path = "second.mp3", .data = @embedFile("fixtures/stereo.mp3") });
    try dir.dir.writeFile(io, .{ .sub_path = "ignore.txt", .data = "" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tracks = try @import("library.zig").scan(arena.allocator(), io, dir.dir);
    try std.testing.expectEqual(@as(usize, 2), tracks.len);
    try std.testing.expectEqualStrings("Low rate", tracks[0].title);
    try std.testing.expectEqualStrings("Two tones", tracks[1].title);
    // Signed 16-bit reference samples from FFmpeg's independent decoder.
    const reference = [2][8]i16{ .{ 221, -4390, -5423, -4575, -2025, 3742, -2941, 3339 }, .{ 51, 4343, -4012, -4589, -442, -783, 1117, 4066 } };
    for (tracks, 0..) |track, j| {
        try std.testing.expectEqualStrings("ampz", track.artist);
        try std.testing.expectEqualStrings("Test signals", track.album);
        var song = try Mp3Song.load(std.testing.allocator, io, dir.dir, track.path);
        defer song.deinit(std.testing.allocator);
        const length = song.length * song.format.channels;
        try std.testing.expectEqual(([_]usize{ 3040, 14112 })[j], length);
        var dec: mp3.Decoder = .{};
        var buf: [2304]i16 = undefined;
        var checked: usize = 0;
        const n = song.format.samples() * song.format.channels;
        for (0..song.frames.len) |frame| {
            try song.decode(frame, &dec, &buf);
            for ([_]usize{ 0, 37, 101, 333, 1000, 2000, 2500, length - 1 }, reference[j]) |i, sample| {
                const raw = i + song.lead * song.format.channels;
                if (raw / n == frame) {
                    try std.testing.expect(@abs(@as(i32, buf[raw % n]) - sample) <= 1);
                    checked += 1;
                }
            }
        }
        try std.testing.expectEqual(@as(usize, 8), checked);
    }
}

test "LAME CRC-protected Info frame preserves gapless length" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(io, .{ .sub_path = "crc.mp3", .data = @embedFile("fixtures/crc.mp3") });
    var song = try Mp3Song.load(std.testing.allocator, io, dir.dir, "crc.mp3");
    defer song.deinit(std.testing.allocator);
    try std.testing.expect(song.format.crc);
    try std.testing.expectEqual(@as(usize, 4410), song.length);
    try std.testing.expectEqual(@as(usize, 1105), song.lead);
}

test "stacked APEv2 and ID3v1 tags stay outside the audio frame index" {
    const stereo = @embedFile("fixtures/stereo.mp3").*;
    // An attached binary item containing a valid stream of a different sample rate.
    const value = "sample.mp3\x00" ++ @embedFile("fixtures/mono.mp3").*;
    const item = std.mem.toBytes(std.mem.nativeToLittle(u32, value.len)) ++ "\x02\x00\x00\x00" ++ "Sample\x00" ++ value;
    const common = "APETAGEX" ++ "\xd0\x07\x00\x00" ++ std.mem.toBytes(std.mem.nativeToLittle(u32, item.len + 32)) ++ "\x01\x00\x00\x00";
    const reserved: [8]u8 = @splat(0);
    const header = common ++ "\x00\x00\x00\xa0" ++ reserved;
    const footer = common ++ "\x00\x00\x00\x80" ++ reserved;
    const standalone_footer = common ++ "\x00\x00\x00\x00" ++ reserved;
    const id3v1 = "TAG" ++ @as([125]u8, @splat(0));

    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(io, .{ .sub_path = "art.mp3", .data = stereo ++ header ++ item ++ footer ++ id3v1 });
    var song = try Mp3Song.load(std.testing.allocator, io, dir.dir, "art.mp3");
    defer song.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 7056), song.length);
    try std.testing.expectEqualSlices(u8, &stereo, mp3.withoutTrailingTags(stereo ++ id3v1 ++ item ++ standalone_footer));
    const id3_flags_and_size = "\x04\x00\x10\x00\x00\x00\x02";
    const appended_id3 = "ID3" ++ id3_flags_and_size ++ "\x00\x00" ++ "3DI" ++ id3_flags_and_size;
    try std.testing.expectEqualSlices(u8, &stereo, mp3.withoutTrailingTags(stereo ++ appended_id3));
}

test "appended ID3v2.4 metadata with an embedded TAG marker is indexed once" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{ .iterate = true });
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const title = "TIT2\x00\x00\x00\x10\x00\x00\x03Evening session";
    const comment = "COMM\x00\x00\x00\x7b\x00\x00\x03eng\x00TAG" ++ @as([115]u8, @splat(' '));
    const body = title ++ comment;
    const flags_size = [_]u8{ 4, 0, 0x10, 0, 0, body.len / 128, body.len % 128 };
    const appended = "ID3" ++ flags_size ++ body ++ "3DI" ++ flags_size;
    try std.testing.expectEqualStrings("TAG", appended[appended.len - 128 ..][0..3]);
    const ordinary = @embedFile("fixtures/mono.mp3");
    const audio = ordinary[mp3.tagSize(ordinary)..];
    // A real ID3v1 tag outside the v2.4 footer supplies missing fields.
    var legacy: [128]u8 = @splat(0);
    @memcpy(legacy[0..3], "TAG");
    @memcpy(legacy[33..39], "Artist");
    const combined = try std.mem.concat(alloc, u8, &.{ audio, appended, &legacy });
    try std.testing.expectEqualSlices(u8, audio, mp3.withoutTrailingTags(combined));
    try dir.dir.writeFile(io, .{ .sub_path = "evening.mp3", .data = combined });
    const tracks = try @import("library.zig").scan(alloc, io, dir.dir);
    try std.testing.expectEqualStrings("Evening session", tracks[0].title);
    try std.testing.expectEqualStrings("Artist", tracks[0].artist);
    var song = try Mp3Song.load(std.testing.allocator, io, dir.dir, tracks[0].path);
    defer song.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3040), song.length);
}

test "appended ID3v2.4 updates inherit earlier fields and replacements use the fallback" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{ .iterate = true });
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const title = "TIT2\x00\x00\x00\x06\x00\x00\x03Final";
    const ext = "\x00\x00\x00\x07\x01\x40\x00";
    const update = [_]u8{ 4, 0, 0x50, 0, 0, 0, title.len + ext.len };
    const replacement = [_]u8{ 4, 0, 0x10, 0, 0, 0, title.len };
    const original = @embedFile("fixtures/mono.mp3").*;
    try dir.dir.writeFile(io, .{ .sub_path = "a.mp3", .data = original ++ "ID3" ++ update ++ ext ++ title ++ "3DI" ++ update });
    try dir.dir.writeFile(io, .{ .sub_path = "b.mp3", .data = original ++ "ID3" ++ replacement ++ title ++ "3DI" ++ replacement });
    const tracks = try @import("library.zig").scan(arena.allocator(), io, dir.dir);
    try std.testing.expectEqual(@as(usize, 2), tracks.len);
    for (tracks) |track| {
        try std.testing.expectEqualStrings("Final", track.title);
        try std.testing.expectEqualStrings(if (track.path[0] == 'a') "Test signals" else "Unknown album", track.album);
    }
}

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
    for (0..song.lead / song.format.samples()) |i| try song.decode(i, &p.decoder, &p.buffer);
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

test "seeking in an 8 kbps stereo stream reproduces uninterrupted PCM" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "low.mp3", .data = @embedFile("fixtures/low-bitrate.mp3") });
    var song = try Mp3Song.load(std.testing.allocator, std.testing.io, tmp.dir, "low.mp3");
    defer song.deinit(std.testing.allocator);
    var continuous: mp3.Decoder = .{};
    var seeking: mp3.Decoder = .{};
    var expected: [2304]i16 = undefined;
    var actual: [2304]i16 = undefined;
    try song.prime(250, &seeking, &actual);
    for (0..260) |i| {
        try song.decode(i, &continuous, &expected);
        if (i >= 250) {
            try song.decode(i, &seeking, &actual);
            const n = song.format.samples() * song.format.channels;
            try std.testing.expect(!std.mem.allEqual(i16, expected[0..n], 0));
            try std.testing.expectEqualSlices(i16, expected[0..n], actual[0..n]);
        }
    }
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
    const tracks = try @import("library.zig").scan(arena.allocator(), io, dir.dir);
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

test "FLAC library, duration and sample-exact reads across frames and seeks" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try tmp.dir.createDirPath(t.io, "Solo/Album");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "Solo/Album/Mono.FLAC", .data = @embedFile("fixtures/mono.flac") });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "stereo.flac", .data = @embedFile("fixtures/stereo.flac") });
    const tracks = try @import("library.zig").scan(arena.allocator(), t.io, tmp.dir);
    try t.expectEqual(2, tracks.len);
    try t.expectEqualStrings("ampz", tracks[0].artist);
    try t.expectEqualStrings("Test signals", tracks[0].album);
    try t.expectEqualStrings("Two tones", tracks[0].title);
    try t.expectEqual(2, tracks[0].number);
    try t.expectEqual(1, tracks[0].disc);
    try t.expectEqualStrings("Solo", tracks[1].artist);
    try t.expectEqualStrings("Album", tracks[1].album);
    try t.expectEqualStrings("Mono", tracks[1].title);
    for (tracks, [_][]const u8{ @embedFile("fixtures/stereo.s16le"), @embedFile("fixtures/mono.s16le") }, [_]usize{ 2, 1 }, [_]u32{ 44100, 16000 }) |track, pcm, ch, rate| {
        var song = try Song.load(t.allocator, t.io, tmp.dir, track.path);
        defer song.deinit(t.allocator);
        const length = pcm.len / (ch * 2);
        try t.expectEqual(ch, song.channels());
        try t.expectEqual(rate, song.rate());
        try t.expectEqual(length, song.length());
        var buf: [634]i32 = undefined;
        var pos: usize = 0;
        while (pos < length) {
            const count = @min(317, length - pos);
            const out = buf[0 .. count * ch];
            try song.flac.read(pos, out);
            for (out, pos * ch..) |s, i| try t.expectEqual(std.mem.readInt(i16, pcm[i * 2 ..][0..2], .little), s);
            pos += count;
        }
        for ([_]usize{ length - 1, 0, length / 2, 255, 256, 1023 }) |start| {
            try song.flac.read(start, buf[0..ch]);
            for (buf[0..ch], start * ch..) |s, i| try t.expectEqual(std.mem.readInt(i16, pcm[i * 2 ..][0..2], .little), s);
        }
        try t.expectError(error.InvalidFrameRange, song.flac.read(length, buf[0..ch]));
        try song.flac.read(length, buf[0..0]);
    }
}

test "variable FLAC with unknown duration, speaker assignments and repeated artists" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "variable.flac", .data = @embedFile("fixtures/variable.flac") });
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const tracks = try @import("library.zig").scan(arena.allocator(), t.io, tmp.dir);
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

test "long FLAC title and padded speaker mask survive library scanning and playback" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const original = @embedFile("fixtures/variable.flac");
    const start = 46 + @as(usize, std.mem.readInt(u24, original[43..46], .big));
    const title = @as([9000]u8, @splat('A')) ++ "夜";
    const mask = "WAVEFORMATEXTENSIBLE_CHANNEL_MASK=0x" ++ @as([8200]u8, @splat('0')) ++ "30";
    var metadata: std.Io.Writer.Allocating = .init(alloc);
    const w = &metadata.writer;
    try w.writeInt(u32, 0, .little); // Empty vendor
    try w.writeInt(u32, 3, .little);
    for ([_][]const u8{ "COVERART=" ++ @as([9000]u8, @splat('A')), "TITLE=" ++ title, mask }) |field| {
        try w.writeInt(u32, @intCast(field.len), .little);
        try w.writeAll(field);
    }
    var size: [3]u8 = undefined;
    std.mem.writeInt(u24, &size, @intCast(w.buffered().len), .big);
    const file = try std.mem.concat(alloc, u8, &.{ original[0..43], &size, w.buffered(), original[start..] });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "long.flac", .data = file });
    const tracks = try @import("library.zig").scan(alloc, t.io, tmp.dir);
    try t.expectEqual(title.len, tracks[0].title.len);
    try t.expectEqualStrings(title, tracks[0].title);
    var song = try Song.load(t.allocator, t.io, tmp.dir, "long.flac");
    defer song.deinit(t.allocator);
    try t.expectEqual(0x30, song.flac.speaker_mask);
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
        try p.finishJob(false);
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
    try t.expect(player.canceling != null);
    try player.startReplacement();
    try player.finishJob(false);
    var samples: [2]i32 = undefined;
    const ch = player.song.?.channels();
    try player.song.?.flac.read(1, samples[0..ch]);
    const length = player.timeline().?.length;
    try player.seek(length - 1);
    try t.expect(player.song == null and player.timeline().?.length == length);
    try t.expectEqual(SourceInfo{ .format = .FLAC, .kbps = 940 }, player.source_info.?);
    try player.toggle();
    try player.seek(1);
    try t.expect(player.canceling != null);
    try player.startReplacement();
    try player.finishJob(false);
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
