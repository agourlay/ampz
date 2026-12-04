const std = @import("std");
const mp3 = @import("mp3.zig");
const Wav = @import("wav.zig").Wav;
const Flac = @import("flac.zig").Flac;
const SampleFormat = @import("pcm.zig").SampleFormat;
const format = @import("audio_format.zig");
const AudioFormat = format.AudioFormat;
pub const Timeline = format.Timeline;
pub const SourceInfo = format.SourceInfo;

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
pub const Song = union(enum) {
    mp3: Mp3Song,
    wav: Wav,
    flac: Flac,

    pub fn load(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !Song {
        return switch (AudioFormat.fromPath(path) orelse .MP3) {
            .MP3 => .{ .mp3 = try Mp3Song.load(alloc, io, dir, path) },
            .WAV => .{ .wav = try Wav.open(io, dir, path) },
            .FLAC => .{ .flac = try Flac.open(alloc, io, dir, path) },
        };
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
    pub fn sourceInfo(s: *const Song) SourceInfo {
        return switch (s.*) {
            // Count all encoded samples represented by the audio frames, including encoder delay and padding.
            .mp3 => |m| SourceInfo.fromAudio(.MP3, m.audio_bytes, m.format.rate, m.frames.len * m.format.samples()),
            .wav => |w| SourceInfo.fromAudio(.WAV, w.format.container_bytes * w.format.channels, w.format.rate, 1),
            .flac => |f| SourceInfo.fromAudio(.FLAC, f.data.len, f.format.rate, f.length),
        };
    }
    pub fn outputFormat(s: *const Song) SampleFormat {
        return switch (s.*) {
            .mp3 => .s16le,
            inline .wav, .flac => |track| if (track.format.depth == 24) .float32le else .s16le,
        };
    }
    pub fn speakerMask(s: *const Song) u18 {
        return switch (s.*) {
            .wav => |track| track.format.speaker_mask,
            .flac => |track| track.speaker_mask,
            .mp3 => 0,
        };
    }
    pub fn channels(s: *const Song) usize {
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

pub const SampleReader = struct {
    decoder: mp3.Decoder = .{},
    buffer: [2304]i16 = undefined,
    frame: union(enum) { empty, primed: usize, decoded: usize } = .empty,

    /// Reset when switching songs. Prime MP3 history before opening the output stream.
    pub fn reset(reader: *SampleReader, song: *const Song, position: usize) !void {
        reader.frame = .empty;
        if (position > song.length()) return error.InvalidFrameRange;
        if (song.* == .mp3 and position < song.length()) {
            const track = &song.mp3;
            const index = (position + track.lead) / track.format.samples();
            try track.prime(index, &reader.decoder, &reader.buffer);
            reader.frame = .{ .primed = index };
        }
    }

    fn decodeFrame(reader: *SampleReader, track: *const Mp3Song, index: usize) !void {
        if (reader.frame == .decoded and reader.frame.decoded == index) return;
        const ready = switch (reader.frame) {
            .empty => false,
            .primed => |primed| index == primed,
            .decoded => |previous| index == previous + 1,
        };
        reader.frame = .empty;
        if (!ready) try track.prime(index, &reader.decoder, &reader.buffer);
        try track.decode(index, &reader.decoder, &reader.buffer);
        reader.frame = .{ .decoded = index };
    }

    pub fn read(reader: *SampleReader, song: *Song, frame_position: usize, out: []i32) ![]const i32 {
        switch (song.*) {
            inline .wav, .flac => |*track| {
                try track.read(frame_position, out);
                return out;
            },
            .mp3 => |*track| {
                const channels = track.format.channels;
                if (out.len % channels != 0 or frame_position > track.length or out.len / channels > track.length - frame_position) return error.InvalidFrameRange;
                if (out.len == 0) return out;
                const samples_per_frame = track.format.samples();
                const position = frame_position + track.lead;
                try reader.decodeFrame(track, position / samples_per_frame);
                const offset = (position % samples_per_frame) * channels;
                const frame_samples = reader.buffer[offset .. samples_per_frame * channels];
                const samples = out[0..@min(out.len, frame_samples.len)];
                for (frame_samples[0..samples.len], samples) |sample, *dest| dest.* = sample;
                return samples;
            },
        }
    }
};

test "MP3 sample reads preserve PCM across jumps and respect trimmed frame ranges" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "stereo.mp3", .data = @embedFile("fixtures/stereo.mp3") });
    var song = try Song.load(t.allocator, t.io, tmp.dir, "stereo.mp3");
    defer song.deinit(t.allocator);

    var reader: SampleReader = .{};
    try reader.reset(&song, 0);
    const reference = @embedFile("fixtures/stereo.s16le");
    var buffer: [24]i32 = undefined;
    for ([_]usize{ 0, 4000, 317, song.length() - buffer.len / 2 }) |position| {
        const samples = try reader.read(&song, position, &buffer);
        try t.expectEqual(buffer.len, samples.len);
        for (samples, position * 2..) |sample, index| {
            const expected = std.mem.readInt(i16, reference[index * 2 ..][0..2], .little);
            try t.expect(@abs(sample - expected) <= 1);
        }
    }
    try t.expectEqual(0, (try reader.read(&song, song.length(), buffer[0..0])).len);
    try t.expectError(error.InvalidFrameRange, reader.read(&song, song.length(), buffer[0..2]));
    try t.expectError(error.InvalidFrameRange, reader.read(&song, 0, buffer[0..1]));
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
    const tracks = try @import("library.zig").scan(arena.allocator(), std.testing.allocator, io, dir.dir);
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
    const tags = @import("fixtures/mp3_tags.zig");

    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(io, .{ .sub_path = "art.mp3", .data = stereo ++ tags.ape ++ tags.id3v1 });
    var song = try Mp3Song.load(std.testing.allocator, io, dir.dir, "art.mp3");
    defer song.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 7056), song.length);
    try std.testing.expectEqualSlices(u8, &stereo, mp3.withoutTrailingTags(stereo ++ tags.id3v1 ++ tags.ape_footer_only));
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

    const appended = @import("fixtures/mp3_tags.zig").appended;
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
    const tracks = try @import("library.zig").scan(alloc, std.testing.allocator, io, dir.dir);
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
    const tracks = try @import("library.zig").scan(arena.allocator(), std.testing.allocator, io, dir.dir);
    try std.testing.expectEqual(@as(usize, 2), tracks.len);
    for (tracks) |track| {
        try std.testing.expectEqualStrings("Final", track.title);
        try std.testing.expectEqualStrings(if (track.path[0] == 'a') "Test signals" else "Unknown album", track.album);
    }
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

test "FLAC library, duration and sample-exact reads across frames and seeks" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try tmp.dir.createDirPath(t.io, "Solo/Album");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "Solo/Album/Mono.FLAC", .data = @embedFile("fixtures/mono.flac") });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "stereo.flac", .data = @embedFile("fixtures/stereo.flac") });
    const tracks = try @import("library.zig").scan(arena.allocator(), t.allocator, t.io, tmp.dir);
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
        try t.expectError(error.InvalidFrameRange, song.flac.read(length, buf[0..ch]));
        try song.flac.read(length, buf[0..0]);

        // The first seek must build its own index, independently of sequential playback.
        var seek_song = try Song.load(t.allocator, t.io, tmp.dir, track.path);
        defer seek_song.deinit(t.allocator);
        for ([_]usize{ length - 1, 0, length / 2, 255, 256, 1023 }) |start| {
            try seek_song.flac.prepareSeek(t.io, start);
            try t.expect(seek_song.flac.indexed > start);
            try seek_song.flac.read(start, buf[0..ch]);
            for (buf[0..ch], start * ch..) |s, i| try t.expectEqual(std.mem.readInt(i16, pcm[i * 2 ..][0..2], .little), s);
        }
        try t.expectError(error.InvalidFrameRange, seek_song.flac.prepareSeek(t.io, length));
    }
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
    const tracks = try @import("library.zig").scan(alloc, t.allocator, t.io, tmp.dir);
    try t.expectEqual(title.len, tracks[0].title.len);
    try t.expectEqualStrings(title, tracks[0].title);
    var song = try Song.load(t.allocator, t.io, tmp.dir, "long.flac");
    defer song.deinit(t.allocator);
    try t.expectEqual(0x30, song.flac.speaker_mask);
}
