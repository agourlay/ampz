//! Corpus replay and bounded, coverage-guided tests for the shipped audio readers.
const std = @import("std");
const testing = std.testing;
const mp3 = @import("mp3.zig");
const Song = @import("player.zig").Song;
const Wav = @import("wav.zig").Wav;
const library = @import("library.zig");

const max_input = 16 * 1024;

// Smith.slice's replay format is a little-endian u32 length followed by the bytes.
fn seed(comptime bytes: []const u8) []const u8 {
    if (bytes.len > max_input) @compileError("fixture exceeds parser fuzz input bound");
    return comptime std.mem.toBytes(std.mem.nativeToLittle(u32, bytes.len)) ++ bytes;
}

fn runFuzz(context: anytype, comptime check: fn (@TypeOf(context), *testing.Smith) anyerror!void, options: testing.FuzzInputOptions) !void {
    if (!@import("builtin").fuzz) {
        if (testing.environ.getPosix("AMPZ_FUZZ_REPLAY")) |path| {
            const saved = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(max_input + 4));
            defer testing.allocator.free(saved);
            if (saved.len < 4 or std.mem.readInt(u32, saved[0..4], .little) != saved.len - 4) return error.InvalidFuzzReplay;
            var smith: testing.Smith = .{ .in = saved };
            return check(context, &smith);
        }
    }
    try testing.fuzz(context, check, options);
}

// Audio packet counts from ffprobe -count_packets, excluding the Info/Xing frame.
const mp3_fixtures = [_]struct { file: []const u8, frames: usize }{
    .{ .file = "fixtures/mono.mp3", .frames = 8 },
    .{ .file = "fixtures/stereo.mp3", .frames = 8 },
    .{ .file = "fixtures/low-bitrate.mp3", .frames = 336 },
    .{ .file = "fixtures/crc.mp3", .frames = 5 },
    .{ .file = "fixtures/intensity.mp3", .frames = 22 },
    .{ .file = "fixtures/mixed-intensity.mp3", .frames = 3 },
};
const mp3_corpus = blk: {
    var seeds: [mp3_fixtures.len][]const u8 = undefined;
    for (mp3_fixtures, &seeds) |fixture, *item| item.* = seed(@embedFile(fixture.file));
    break :blk seeds;
};

test "all MP3 corpus files load and decode every indexed audio frame" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (mp3_fixtures) |fixture| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "seed.mp3", .data = @embedFile(fixture.file) });
        var song = try Song.load(testing.allocator, testing.io, tmp.dir, "seed.mp3");
        defer song.deinit(testing.allocator);
        const track = song.mp3;
        try testing.expectEqual(fixture.frames, track.frames.len);
        var decoder: mp3.Decoder = .{};
        var buf: [2304]i16 = undefined;
        for (0..track.frames.len) |i| try track.decode(i, &decoder, &buf);
    }
}

test "fuzz WAV reader" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try runFuzz(tmp.dir, fuzzWav, .{ .corpus = &.{
        seed(@embedFile("fixtures/mono.wav")),   seed(@embedFile("fixtures/stereo-extensible.wav")),
        seed(@embedFile("fixtures/mono24.wav")), seed(@embedFile("fixtures/stereo24.wav")),
        seed(&.{ 3, 4, 4, 1, 0, 7 }),            seed(&.{ 2, 0, 0x80 }),
    } });
}

test "WAV corpus files open with their expected channels and samples" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const expected = [_]i32{ -30000, 20000, -2, 299 };
    const files = .{ @embedFile("fixtures/mono.wav"), @embedFile("fixtures/stereo-extensible.wav") };
    inline for (files, .{ 1, 2 }, .{ 0, 0x30 }) |bytes, channels, mask| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "audio.wav", .data = bytes });
        const wav = try Wav.open(testing.io, tmp.dir, "audio.wav");
        defer wav.close();
        try testing.expectEqual(16000, wav.format.rate);
        try testing.expectEqual(channels, wav.format.channels);
        try testing.expectEqual(mask, wav.format.speaker_mask);
        try testing.expectEqual(expected.len / channels, wav.length);
        var actual: [expected.len]i32 = undefined;
        try wav.read(0, &actual);
        try testing.expectEqualSlices(i32, &expected, &actual);
    }
}

fn fuzzWav(dir: std.Io.Dir, smith: *testing.Smith) !void {
    var input: [max_input]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];
    try dir.writeFile(testing.io, .{ .sub_path = "audio.wav", .data = bytes });
    if (Wav.open(testing.io, dir, "audio.wav")) |wav| {
        defer wav.close();
        const width = wav.format.container_bytes * wav.format.channels;
        try testing.expect(wav.data_start <= bytes.len and wav.length <= (bytes.len - wav.data_start) / width);
        const pcm = bytes[@intCast(wav.data_start)..][0 .. wav.length * width];
        try checkWavReads(wav, pcm);
    } else |err| switch (err) {
        error.InvalidWav, error.UnsupportedWavFormat, error.EmptyTrack => {},
        else => return err,
    }

    // Vary a valid file as well, so arbitrary bytes exercise reads even when
    // they cannot be interpreted as a RIFF header.
    const flags = if (bytes.len > 0) bytes[0] else 0;
    const channels: u16 = 1 + (flags & 1);
    const extensible = flags & 2 != 0;
    const rate = ([_]u32{ 8000, 44100, 48000, 96000 })[(flags >> 2) & 3];
    // Include explicit single-speaker assignments (such as front-left mono)
    // and pairs throughout the 18 positions defined by WAVEFORMATEXTENSIBLE.
    var mask: u32 = 0;
    if (extensible and flags & 16 == 0) {
        const first: u8 = if (bytes.len > 1) bytes[1] % 18 else 0;
        mask = @as(u32, 1) << @intCast(first);
        if (channels == 2) {
            const distance: u8 = if (bytes.len > 2) 1 + bytes[2] % 17 else 1;
            mask |= @as(u32, 1) << @intCast((first + distance) % 18);
        }
    }
    const depth: u16 = if (flags & 64 == 0) 16 else 24;
    const container_bits: u16 = if (depth == 24 and extensible and flags & 128 != 0) 32 else depth;
    const width = container_bits / 8 * channels;
    var pcm: [256]u8 = @splat(0);
    const n = @min(bytes.len, pcm.len);
    @memcpy(pcm[0..n], bytes[0..n]);
    const length = @max(1, n / width);
    const payload = pcm[0 .. length * width];
    var storage: [384]u8 = undefined;
    var w = std.Io.Writer.fixed(&storage);
    try w.writeAll("RIFF\x00\x00\x00\x00WAVEfmt ");
    try w.writeInt(u32, if (extensible) 40 else 16, .little);
    try w.writeInt(u16, if (extensible) 0xfffe else 1, .little);
    try w.writeInt(u16, channels, .little);
    try w.writeInt(u32, rate, .little);
    try w.writeInt(u32, rate * width, .little);
    try w.writeInt(u16, width, .little);
    try w.writeInt(u16, container_bits, .little);
    if (extensible) {
        try w.writeInt(u16, 22, .little);
        try w.writeInt(u16, depth, .little);
        try w.writeInt(u32, mask, .little);
        try w.writeAll("\x01\x00\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71");
    }
    const junk = "JUNK\x03\x00\x00\x00abc\x00";
    if (flags & 32 == 0) try w.writeAll(junk);
    try w.writeAll("data");
    try w.writeInt(u32, @intCast(payload.len), .little);
    try w.writeAll(payload);
    if (payload.len % 2 != 0) try w.writeByte(0);
    if (flags & 32 != 0) try w.writeAll(junk);
    std.mem.writeInt(u32, storage[4..8], @intCast(w.end - 8), .little);
    try dir.writeFile(testing.io, .{ .sub_path = "audio.wav", .data = w.buffered() });
    const wav = try Wav.open(testing.io, dir, "audio.wav");
    defer wav.close();
    try testing.expectEqual(channels, wav.format.channels);
    try testing.expectEqual(rate, wav.format.rate);
    try testing.expectEqual(depth, wav.format.depth);
    try testing.expectEqual(mask, wav.format.speaker_mask);
    try testing.expectEqual(length, wav.length);
    try checkWavReads(wav, payload);
}

fn checkWavReads(wav: Wav, pcm: []const u8) !void {
    try testing.expect(wav.length > 0);
    const ch = wav.format.channels;
    var buf: [max_input / 2]i32 = undefined;
    for ([_]usize{ 0, wav.length - 1, wav.length / 2, 0 }, [_]usize{ wav.length, 1, 1, 1 }) |start, count| {
        const samples = buf[0 .. count * ch];
        try wav.read(start, samples);
        for (samples, start * ch..) |sample, index| {
            const width = wav.format.container_bytes;
            const source = pcm[index * width ..][0..width];
            const expected: i32 = if (wav.format.depth == 16)
                std.mem.readInt(i16, source[0..2], .little)
            else
                std.mem.readInt(i24, source[width - 3 ..][0..3], .little);
            try testing.expectEqual(expected, sample);
        }
    }
    try testing.expectError(error.InvalidFrameRange, wav.read(wav.length, buf[0..ch]));
    try wav.read(wav.length, buf[0..0]);
    if (ch == 2) try testing.expectError(error.InvalidFrameRange, wav.read(0, buf[0..1]));
}

test "fuzz MP3 decoder" {
    try runFuzz({}, fuzzDecoder, .{ .corpus = &mp3_corpus });
}

fn fuzzDecoder(_: void, smith: *testing.Smith) !void {
    var input: [max_input]u8 = undefined;
    const audio = mp3.withoutTrailingTags(input[0..smith.slice(&input)]);
    var offset = mp3.tagSize(audio);
    var decoder: mp3.Decoder = .{};
    var buf: [2304]i16 = undefined;
    for (0..16) |_| {
        const before = offset;
        const frame = mp3.next(audio, &offset) orelse break;
        try testing.expect(offset > before and offset <= audio.len);
        try testing.expect(frame.bytes.len <= offset - before);
        try testing.expectEqual(frame.h.size, frame.bytes.len);
        const samples = decoder.decode(frame.h, frame.bytes, &buf) catch |err| switch (err) {
            error.InvalidFrame => return,
        };
        try testing.expectEqual(frame.h.samples() * frame.h.channels, samples.len);
    }
}

test "fuzz MP3 file" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runFuzz(tmp.dir, fuzzMp3File, .{ .corpus = &(mp3_corpus ++ .{ seed(&.{ 1, 255, 255 }), seed(&.{ 0, 42, 0 }) }) });
}

test "MP3 loader releases allocations when indexing is interrupted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "clip.mp3", .data = @embedFile("fixtures/low-bitrate.mp3") });
    try testing.checkAllAllocationFailures(testing.allocator, loadAndRelease, .{tmp.dir});
}

fn loadAndRelease(alloc: std.mem.Allocator, dir: std.Io.Dir) !void {
    var song = try Song.load(alloc, testing.io, dir, "clip.mp3");
    defer song.deinit(alloc);
    try testing.expect(song.length() > 0);
}

fn scan(dir: std.Io.Dir, arena: std.mem.Allocator) !library.Track {
    const tracks = try library.scan(arena, testing.io, dir);
    try testing.expectEqual(1, tracks.len);
    return tracks[0];
}

fn fuzzMp3File(dir: std.Io.Dir, smith: *testing.Smith) !void {
    var input: [max_input]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try dir.writeFile(testing.io, .{ .sub_path = "audio.mp3", .data = bytes });
    const entry = try scan(dir, arena.allocator());
    if (Song.load(testing.allocator, testing.io, dir, entry.path)) |loaded| {
        var song = loaded;
        defer song.deinit(testing.allocator);
        const track = song.mp3;
        const audio = mp3.withoutTrailingTags(bytes);
        var end = mp3.tagSize(audio);
        for (track.frames) |offset| {
            try testing.expect(offset >= end and offset < audio.len);
            const header = mp3.Header.parse(audio[offset..]) orelse return error.InvalidIndex;
            end = offset + header.size;
            try testing.expect(end <= audio.len);
        }
        try testing.expect(track.length > 0 and track.lead + track.length <= track.frames.len * track.format.samples());
    } else |err| switch (err) {
        error.NoLayerIIIFrames, error.ChangingAudioFormat, error.EmptyTrack => {},
        else => return err,
    }

    // Short inputs also select a sample and supply tag text on a known-good recording.
    if (bytes.len <= 64) try checkTaggedClip(dir, arena.allocator(), bytes);
}

const Clip = struct { audio: []const u8, pcm: []const u8, channels: usize };
const clips = [_]Clip{
    .{ .audio = @embedFile("fixtures/mono.mp3"), .pcm = @embedFile("fixtures/mono.s16le"), .channels = 1 },
    .{ .audio = @embedFile("fixtures/stereo.mp3"), .pcm = @embedFile("fixtures/stereo.s16le"), .channels = 2 },
};

fn checkTaggedClip(dir: std.Io.Dir, arena: std.mem.Allocator, bytes: []const u8) !void {
    const clip = clips[if (bytes.len == 0) 0 else bytes[0] & 1];
    const audio = clip.audio[mp3.tagSize(clip.audio)..];
    var title: [65]u8 = undefined;
    title[0] = 'T';
    for (bytes, title[1..][0..bytes.len]) |b, *c| c.* = 'a' + b % 26;
    const name = title[0 .. 1 + bytes.len];
    const tag_len: u8 = @intCast(11 + name.len);
    const tag = "ID3\x03\x00\x00\x00\x00\x00" ++ .{tag_len};
    const field = "TIT2\x00\x00\x00" ++ .{@as(u8, @intCast(name.len + 1))} ++ "\x00\x00\x00";
    const tail = "TAG" ++ @as([125]u8, @splat(0));
    const file = try std.mem.concat(arena, u8, &.{ tag, field, name, audio, tail });
    try dir.writeFile(testing.io, .{ .sub_path = "audio.mp3", .data = file });
    const entry = try scan(dir, arena);
    try testing.expectEqualStrings(name, entry.title);
    var song = try Song.load(testing.allocator, testing.io, dir, entry.path);
    defer song.deinit(testing.allocator);
    const track = song.mp3;
    try testing.expectEqual(clip.channels, track.format.channels);
    try testing.expectEqual(clip.pcm.len, track.length * clip.channels * 2);
    const audio_start = tag.len + field.len + name.len;
    for (track.frames) |offset| {
        try testing.expect(offset >= audio_start and offset < file.len - tail.len);
        const h = mp3.Header.parse(file[offset..]) orelse return error.InvalidIndex;
        try testing.expect(offset + h.size <= file.len - tail.len);
    }
    const target = if (bytes.len >= 3) std.mem.readInt(u16, bytes[1..3], .little) % track.length else 0;
    const frame = (track.lead + target) / track.format.samples();
    var continuous: mp3.Decoder = .{};
    var seeking: mp3.Decoder = .{};
    var expected: [2304]i16 = undefined;
    var actual: [2304]i16 = undefined;
    for (0..frame + 1) |i| try track.decode(i, &continuous, &expected);
    try track.prime(frame, &seeking, &actual);
    try track.decode(frame, &seeking, &actual);
    const per_frame = track.format.samples();
    const count = per_frame * clip.channels;
    try testing.expectEqualSlices(i16, expected[0..count], actual[0..count]);
    const start = target + track.lead - frame * per_frame;
    const frames = @min(per_frame - start, track.length - target);
    try expectReference(clip, target * clip.channels, actual[start * clip.channels ..][0 .. frames * clip.channels]);
}

fn expectReference(clip: Clip, start: usize, samples: []const i16) !void {
    for (samples, start..) |sample, i| {
        const reference = std.mem.readInt(i16, clip.pcm[i * 2 ..][0..2], .little);
        try testing.expect(@abs(@as(i32, sample) - reference) <= 1);
    }
}

test "complete gapless MP3 output matches FFmpeg PCM" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (clips) |clip| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "clip.mp3", .data = clip.audio });
        var song = try Song.load(testing.allocator, testing.io, tmp.dir, "clip.mp3");
        defer song.deinit(testing.allocator);
        const track = song.mp3;
        try testing.expectEqual(clip.pcm.len, track.length * clip.channels * 2);
        var decoder: mp3.Decoder = .{};
        var buf: [2304]i16 = undefined;
        var checked: usize = 0;
        const per = track.format.samples();
        for (0..track.frames.len) |i| {
            try track.decode(i, &decoder, &buf);
            const first = @min(per, track.lead -| (i * per));
            const end = @min(per, (track.lead + track.length) -| (i * per));
            if (first >= end) continue;
            const samples = buf[first * clip.channels .. end * clip.channels];
            try expectReference(clip, checked, samples);
            checked += samples.len;
        }
        try testing.expectEqual(clip.pcm.len / 2, checked);
    }
}

test "fuzz FLAC reader" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try runFuzz(tmp.dir, fuzzFlac, .{ .corpus = &.{ seed(@embedFile("fixtures/mono.flac")), seed(@embedFile("fixtures/stereo.flac")), seed(@embedFile("fixtures/variable.flac")), seed(@embedFile("fixtures/mono24.flac")), seed(@embedFile("fixtures/stereo24.flac")) } });
}

fn fuzzFlac(dir: std.Io.Dir, smith: *testing.Smith) !void {
    var input: [max_input]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];
    try dir.writeFile(testing.io, .{ .sub_path = "audio.flac", .data = bytes });
    var song = Song.load(testing.allocator, testing.io, dir, "audio.flac") catch |err| switch (err) {
        error.InvalidFlac, error.UnsupportedFlacFormat, error.UnsupportedFlacChannelMask => return,
        else => return err,
    };
    defer song.deinit(testing.allocator);
    const track = &song.flac;
    try testing.expect(track.length != 0);
    var first: [2]i32 = undefined;
    const sample = first[0..track.format.channels];
    try track.read(0, sample);
    var buf: [2]i32 = undefined;
    for ([_]usize{ track.length / 2, track.length - 1, 0 }) |pos| {
        track.read(pos, buf[0..sample.len]) catch |err| switch (err) {
            error.InvalidFlac => return,
            else => return err,
        };
    }
    try testing.expectEqualSlices(i32, sample, buf[0..sample.len]);
    try testing.expectError(error.InvalidFrameRange, track.read(track.length, sample));
}
