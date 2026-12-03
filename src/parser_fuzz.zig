//! Corpus replay and bounded, coverage-guided tests for the shipped audio readers.
const std = @import("std");
const testing = std.testing;
const mp3 = @import("mp3.zig");
const Song = @import("player.zig").Song;
const Wav = @import("wav.zig").Wav;
const library = @import("library.zig");
const search = @import("search.zig");
const mp3_tags = @import("fixtures/mp3_tags.zig");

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

const stereo_extensible = @embedFile("fixtures/stereo-extensible.wav");

// Field offsets are relative to the fixture's fmt payload, after the RIFF and chunk headers.
fn extensibleWithField(comptime offset: usize, comptime value: anytype) [stereo_extensible.len]u8 {
    var file = stereo_extensible[0..stereo_extensible.len].*;
    std.mem.writeInt(@TypeOf(value), file[20 + offset ..][0..@sizeOf(@TypeOf(value))], value, .little);
    return file;
}

// Keep the declared byte rate consistent so only the rate or alignment check can reject the file.
fn extensibleWithRateAndAlignment(comptime rate: u32, comptime alignment: u16) [stereo_extensible.len]u8 {
    var file = extensibleWithField(4, rate);
    std.mem.writeInt(u32, file[28..32], rate * alignment, .little);
    std.mem.writeInt(u16, file[32..34], alignment, .little);
    return file;
}

fn wavWithChunks(comptime chunks: []const u8) []const u8 {
    const body = "WAVE" ++ chunks;
    return "RIFF" ++ std.mem.toBytes(std.mem.nativeToLittle(u32, body.len)) ++ body;
}

const invalid_wavs = blk: {
    // The fixture contains a 40-byte fmt payload, a padded JUNK chunk, then data.
    const fmt = stereo_extensible[12..60];
    const data = stereo_extensible[72..];
    const pcm = @embedFile("fixtures/mono.wav");
    break :blk [_]struct { bytes: []const u8, err: anyerror }{
        // The odd-sized fmt chunks have their required pad byte before data.
        .{ .bytes = wavWithChunks("fmt \x0f\x00\x00\x00" ++ pcm[20..35] ++ "\x00" ++ pcm[48..]), .err = error.InvalidWav },
        .{ .bytes = wavWithChunks("fmt \x27\x00\x00\x00" ++ stereo_extensible[20..59] ++ "\x00" ++ data), .err = error.InvalidWav },
        .{ .bytes = &extensibleWithRateAndAlignment(0, 4), .err = error.InvalidWav }, // zero sample rate
        .{ .bytes = &extensibleWithField(8, @as(u32, 1)), .err = error.InvalidWav }, // inconsistent byte rate
        .{ .bytes = &extensibleWithRateAndAlignment(16000, 1), .err = error.InvalidWav }, // wrong frame alignment
        .{ .bytes = &extensibleWithField(2, @as(u16, 3)), .err = error.UnsupportedWavFormat }, // unsupported channel count
        .{ .bytes = &extensibleWithField(14, @as(u16, 24)), .err = error.UnsupportedWavFormat }, // 16 valid bits in 24
        .{ .bytes = &extensibleWithField(18, @as(u16, 24)), .err = error.UnsupportedWavFormat }, // 24 valid bits in 16
        .{ .bytes = &extensibleWithField(18, @as(u16, 8)), .err = error.UnsupportedWavFormat }, // unsupported valid depth
        .{ .bytes = &extensibleWithField(16, @as(u16, 21)), .err = error.InvalidWav },
        .{ .bytes = &extensibleWithField(16, @as(u16, 23)), .err = error.InvalidWav }, // exceeds the fmt chunk
        .{ .bytes = &extensibleWithField(24, @as(u32, 3)), .err = error.UnsupportedWavFormat }, // IEEE float GUID
        .{ .bytes = &extensibleWithField(20, @as(u32, (1 << 18) | 1)), .err = error.UnsupportedWavFormat },
        .{ .bytes = &extensibleWithField(20, @as(u32, 1)), .err = error.InvalidWav },
        .{ .bytes = wavWithChunks(fmt ++ fmt ++ data), .err = error.InvalidWav },
        .{ .bytes = wavWithChunks(fmt ++ data ++ data), .err = error.InvalidWav },
        .{ .bytes = wavWithChunks(data), .err = error.InvalidWav }, // missing fmt
        .{ .bytes = wavWithChunks(fmt), .err = error.InvalidWav }, // missing data
        .{ .bytes = wavWithChunks(fmt ++ data ++ "JUN"), .err = error.InvalidWav }, // partial chunk header
        .{ .bytes = stereo_extensible[0 .. stereo_extensible.len - 1], .err = error.InvalidWav }, // RIFF extends past EOF
        .{ .bytes = wavWithChunks(fmt ++ data[0 .. data.len - 1]), .err = error.InvalidWav }, // data extends past RIFF
        .{ .bytes = wavWithChunks(fmt ++ "data\x02\x00\x00\x00\x00\x00"), .err = error.InvalidWav }, // partial stereo frame
        .{ .bytes = wavWithChunks(fmt ++ "data\x00\x00\x00\x00"), .err = error.EmptyTrack },
    };
};

test "invalid WAV corpus files return their expected errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (invalid_wavs) |case| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "audio.wav", .data = case.bytes });
        try testing.expectError(case.err, Wav.open(testing.io, tmp.dir, "audio.wav"));
    }
}

test "fuzz WAV reader" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const invalid_seeds = comptime blk: {
        var seeds: [invalid_wavs.len][]const u8 = undefined;
        for (invalid_wavs, &seeds) |case, *item| item.* = seed(case.bytes);
        break :blk seeds;
    };
    try runFuzz(tmp.dir, fuzzWav, .{ .corpus = &(.{
        seed(@embedFile("fixtures/mono.wav")),   seed(stereo_extensible),
        seed(@embedFile("fixtures/mono24.wav")), seed(@embedFile("fixtures/stereo24.wav")),
        seed(&.{ 3, 4, 4, 1, 0, 7 }),            seed(&.{ 2, 0, 0x80 }),
    } ++ invalid_seeds) });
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
    try testing.expectError(error.InvalidFrameRange, wav.read(wav.length + 1, buf[0..0]));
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
    const stereo = @embedFile("fixtures/stereo.mp3");
    const escaped_seeds = comptime blk: {
        const mono = @embedFile("fixtures/mono.mp3");
        const audio = mono[mp3.tagSize(mono)..];
        var seeds: [mp3_tags.unsynchronised.len][]const u8 = undefined;
        for (mp3_tags.unsynchronised, &seeds) |tag, *item| item.* = seed(tag ++ audio);
        break :blk seeds;
    };
    try runFuzz(tmp.dir, fuzzMp3File, .{ .corpus = &(mp3_corpus ++ escaped_seeds ++ .{
        seed(stereo ++ mp3_tags.ape ++ mp3_tags.id3v1),
        seed(stereo ++ mp3_tags.appended ++ mp3_tags.id3v1),
        seed(&.{ 1, 255, 255 }),
        seed(&.{ 0, 42, 0 }),
        seed(&.{0}),
        seed(&.{1}),
        seed(&.{2}),
        seed(&.{3}),
        seed(&.{4}),
        seed(&.{5}),
        seed(&.{ 2, 1 }),
        seed(&.{ 3, 3 }),
        seed(&.{ 4, 4 }),
        seed(&.{0x40}),
    }) });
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
    const tracks = try library.scan(arena, testing.allocator, testing.io, dir);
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

fn makeTitleTag(arena: std.mem.Allocator, choice: u8, suffix_bytes: []const u8) !struct { data: []const u8, text: []const u8, artist: ?[]const u8 = null } {
    if (choice & 0x40 != 0) return .{
        .data = mp3_tags.unsynchronised[choice % mp3_tags.unsynchronised.len],
        .text = "ÿà",
        .artist = "A",
    };
    // Each wire prefix includes the ID3 encoding byte.
    const latin1 = "\x00Caf\xe9";
    const utf8 = "\x03Café";
    const utf16le = "\x01\xff\xfeC\x00a\x00f\x00\xe9\x00";
    const utf16be = "\x02\x00C\x00a\x00f\x00\xe9";
    const titles = [_]struct { text: []const u8, wire: []const u8 }{
        .{ .text = "Café", .wire = latin1 },
        .{ .text = "Café", .wire = utf8 },
        .{ .text = "Café", .wire = utf16le },
        .{ .text = "Café", .wire = utf16be },
        .{ .text = "Café🎶", .wire = utf16le ++ "\x3c\xd8\xb6\xdf" },
        .{ .text = "Café🎶", .wire = utf16be ++ "\xd8\x3c\xdf\xb6" },
    };
    const title = titles[choice % titles.len];
    // Keep both ID3v2.4 sizes below 128 so they fit in one synchsafe digit.
    var suffix_buf: [40]u8 = undefined;
    const suffix = suffix_buf[0..@min(suffix_bytes.len, suffix_buf.len)];
    var encoded_buf: [100]u8 = undefined;
    var encoded = std.Io.Writer.fixed(&encoded_buf);
    try encoded.writeAll(title.wire);
    for (suffix, suffix_bytes[0..suffix.len]) |*c, b| {
        c.* = 'a' + b % 26;
        switch (title.wire[0]) {
            1 => try encoded.writeInt(u16, c.*, .little),
            2 => try encoded.writeInt(u16, c.*, .big),
            else => try encoded.writeByte(c.*),
        }
    }
    const name = try std.mem.concat(arena, u8, &.{ title.text, suffix });
    // Both versions support Latin-1 and UTF-16 with BOM.
    const version: u8 = if (title.wire[0] <= 1 and choice & 0x80 == 0) 3 else 4;
    const tag = "ID3" ++ .{version} ++ "\x00\x00\x00\x00\x00" ++ .{@as(u8, @intCast(10 + encoded.end))};
    const field = "TIT2\x00\x00\x00" ++ .{@as(u8, @intCast(encoded.end))} ++ "\x00\x00";
    return .{ .data = try std.mem.concat(arena, u8, &.{ tag, field, encoded.buffered() }), .text = name };
}

fn checkTaggedClip(dir: std.Io.Dir, arena: std.mem.Allocator, bytes: []const u8) !void {
    const choice = if (bytes.len == 0) 0 else bytes[0];
    const clip = clips[choice & 1];
    const audio = clip.audio[mp3.tagSize(clip.audio)..];
    const title = try makeTitleTag(arena, choice, if (bytes.len > 0) bytes[1..] else "");
    const tails = [_]struct { bytes: []const u8, title: ?[]const u8 = null }{
        .{ .bytes = mp3_tags.id3v1 },
        .{ .bytes = mp3_tags.ape ++ mp3_tags.id3v1 },
        .{ .bytes = mp3_tags.id3v1 ++ mp3_tags.ape_footer_only },
        .{ .bytes = mp3_tags.id3v1 ++ mp3_tags.appended, .title = "Evening session" },
        .{ .bytes = mp3_tags.appended ++ mp3_tags.ape ++ mp3_tags.id3v1, .title = "Evening session" },
    };
    const stack = if (bytes.len > 1) bytes[1] % tails.len else 0;
    const tail = tails[stack];
    const file = try std.mem.concat(arena, u8, &.{ title.data, audio, tail.bytes });
    const audio_start = title.data.len;
    const stripped = mp3.withoutTrailingTags(file);
    try testing.expect(stripped.len >= audio_start);
    try testing.expectEqualSlices(u8, audio, stripped[audio_start..]);
    try dir.writeFile(testing.io, .{ .sub_path = "audio.mp3", .data = file });
    const entry = try scan(dir, arena);
    try testing.expectEqualStrings(tail.title orelse title.text, entry.title);
    if (tail.title == null) {
        if (title.artist) |artist| try testing.expectEqualStrings(artist, entry.artist);
    }
    var song = try Song.load(testing.allocator, testing.io, dir, entry.path);
    defer song.deinit(testing.allocator);
    const track = song.mp3;
    try testing.expectEqual(clip.channels, track.format.channels);
    try testing.expectEqual(clip.pcm.len, track.length * clip.channels * 2);
    for (track.frames) |offset| {
        try testing.expect(offset >= audio_start and offset < audio_start + audio.len);
        const h = mp3.Header.parse(file[offset..]) orelse return error.InvalidIndex;
        try testing.expect(offset + h.size <= audio_start + audio.len);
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
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runFuzz(tmp.dir, fuzzFlac, .{ .corpus = &.{
        seed(@embedFile("fixtures/mono.flac")),   seed(@embedFile("fixtures/stereo.flac")),   seed(@embedFile("fixtures/variable.flac")),
        seed(@embedFile("fixtures/mono24.flac")), seed(@embedFile("fixtures/stereo24.flac")), seed(&.{ 1, 23, 45 }),
        seed(&.{4}),                              seed(&.{5}),
    } });
}

fn checkFlacTags(dir: std.Io.Dir, arena: std.mem.Allocator, bytes: []const u8) !void {
    const original = @embedFile("fixtures/variable.flac");
    // Replace the final Vorbis comment block, preserving STREAMINFO and all audio frames.
    const audio_start = 46 + @as(usize, std.mem.readInt(u24, original[43..46], .big));
    var title_buf: [65]u8 = undefined;
    title_buf[0] = 'T';
    for (bytes, title_buf[1..][0..bytes.len]) |b, *c| c.* = 'a' + b % 26;
    const title = title_buf[0 .. 1 + bytes.len];
    const artists = [_]struct { name: []const u8, query: ?[]const u8 = null }{
        .{ .name = "Lead" }, .{ .name = "Guest" },
        .{ .name = "Zoë" },
        .{ .name = "東京" },
        .{ .name = "か\u{3099}く", .query = "がく" },
        .{ .name = "がわ", .query = "か\u{3099}わ" },
    };
    const first = if (bytes.len > 0) bytes[0] % artists.len else 0;
    const distance = if (bytes.len > 1) 1 + bytes[1] % (artists.len - 1) else 1;
    const second = (first + distance) % artists.len;
    const number: u16 = if (bytes.len >= 2) std.mem.readInt(u16, bytes[0..2], .little) else 1;
    var number_buf: [5]u8 = undefined;
    const track_number = try std.fmt.bufPrint(&number_buf, "{d}", .{number});
    var metadata: std.Io.Writer.Allocating = .init(arena);
    const w = &metadata.writer;
    try w.writeInt(u32, 0, .little); // empty vendor
    try w.writeInt(u32, 4, .little);
    for ([_][]const u8{ "TITLE=", "ARTIST=", "ARTIST=", "TRACKNUMBER=" }, [_][]const u8{ title, artists[first].name, artists[second].name, track_number }) |key, value| {
        try w.writeInt(u32, @intCast(key.len + value.len), .little);
        try w.writeAll(key);
        try w.writeAll(value);
    }
    var size: [3]u8 = undefined;
    std.mem.writeInt(u24, &size, @intCast(w.end), .big);
    const file = try std.mem.concat(arena, u8, &.{ original[0..43], &size, w.buffered(), original[audio_start..] });
    try dir.writeFile(testing.io, .{ .sub_path = "audio.flac", .data = file });
    const entry = try scan(dir, arena);
    try testing.expectEqualStrings(title, entry.title);
    const names = entry.artistNames();
    try testing.expectEqual(2, names.len);
    try testing.expectEqualStrings(artists[first].name, names[0]);
    try testing.expectEqualStrings(artists[second].name, names[1]);
    try testing.expectEqual(number, entry.number);

    const artist = artists[first].query orelse artists[first].name;
    const query = try std.mem.join(arena, " ", &.{ title, artist });
    try testing.expect(search.matches(&entry, query));
    try testing.expect(search.matches(&entry, try std.mem.join(arena, " ", &.{ artist, title })));
    try testing.expect(!search.matches(&entry, try std.mem.concat(arena, u8, &.{ query, " #" })));
    try testing.expect(!search.matches(&entry, try std.mem.concat(arena, u8, &.{ "# ", query })));
}

fn fuzzFlac(dir: std.Io.Dir, smith: *testing.Smith) !void {
    var input: [max_input]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    if (bytes.len <= 64) try checkFlacTags(dir, arena.allocator(), bytes);
    try dir.writeFile(testing.io, .{ .sub_path = "audio.flac", .data = bytes });
    const entry = try scan(dir, arena.allocator());
    var song = Song.load(testing.allocator, testing.io, dir, entry.path) catch |err| switch (err) {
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
    try testing.expectError(error.InvalidFrameRange, track.prepareSeek(testing.io, track.length));
    for ([_]usize{ track.length - 1, track.length / 2, 0 }) |pos| {
        track.prepareSeek(testing.io, pos) catch |err| switch (err) {
            error.InvalidFlac => return,
            else => return err,
        };
        try track.read(pos, buf[0..sample.len]);
    }
    try testing.expectEqualSlices(i32, sample, buf[0..sample.len]);
    try testing.expectError(error.InvalidFrameRange, track.read(track.length, sample));
}
