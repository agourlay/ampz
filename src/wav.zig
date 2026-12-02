const std = @import("std");

const Format = struct {
    rate: u32,
    channels: usize,
    speaker_mask: u18,
    depth: u16,
    container_bytes: usize,

    fn parse(bytes: []const u8, chunk_size: u32) !Format {
        if (bytes.len < 16) return error.InvalidWav;
        const channels = std.mem.readInt(u16, bytes[2..4], .little);
        const rate = std.mem.readInt(u32, bytes[4..8], .little);
        const bits = std.mem.readInt(u16, bytes[14..16], .little);
        if (channels != 1 and channels != 2) return error.UnsupportedWavFormat;
        var depth = bits;
        var speaker_mask: u18 = 0;
        switch (std.mem.readInt(u16, bytes[0..2], .little)) {
            1 => {}, // WAVE_FORMAT_PCM
            0xfffe => {
                if (bytes.len < 40) return error.InvalidWav;
                const extra = std.mem.readInt(u16, bytes[16..18], .little);
                if (extra < 22 or extra > chunk_size - 18) return error.InvalidWav;
                const pcm_guid = "\x01\x00\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71";
                if (!std.mem.eql(u8, bytes[24..40], pcm_guid)) return error.UnsupportedWavFormat;
                depth = std.mem.readInt(u16, bytes[18..20], .little);
                speaker_mask = std.math.cast(u18, std.mem.readInt(u32, bytes[20..24], .little)) orelse return error.UnsupportedWavFormat;
                if (speaker_mask != 0 and @popCount(speaker_mask) != channels) return error.InvalidWav;
            },
            else => return error.UnsupportedWavFormat,
        }
        if (!((depth == 16 and bits == 16) or (depth == 24 and (bits == 24 or bits == 32)))) return error.UnsupportedWavFormat;
        const container_bytes = bits / 8;
        const alignment = std.mem.readInt(u16, bytes[12..14], .little);
        const byte_rate = std.mem.readInt(u32, bytes[8..12], .little);
        if (rate == 0 or alignment != channels * container_bytes or byte_rate != @as(u64, rate) * alignment) return error.InvalidWav;
        return .{ .rate = rate, .channels = channels, .speaker_mask = speaker_mask, .depth = depth, .container_bytes = container_bytes };
    }
};

pub const Wav = struct {
    file: std.Io.File,
    io: std.Io,
    format: Format,
    data_start: u64,
    length: usize,

    pub fn open(io: std.Io, dir: std.Io.Dir, path: []const u8) !Wav {
        const file = try dir.openFile(io, path, .{});
        errdefer file.close(io);
        var header: [12]u8 = undefined;
        if (try file.readPositionalAll(io, &header, 0) != header.len or
            !std.mem.eql(u8, header[0..4], "RIFF") or !std.mem.eql(u8, header[8..12], "WAVE")) return error.InvalidWav;
        const end = 8 + @as(u64, std.mem.readInt(u32, header[4..8], .little));
        if (end > (try file.stat(io)).size) return error.InvalidWav;

        var format: ?Format = null;
        var data_start: ?u64 = null;
        var data_size: usize = 0;
        var pos: u64 = 12;
        while (pos < end) {
            const chunk = header[0..8];
            if (end - pos < chunk.len or try file.readPositionalAll(io, chunk, pos) != chunk.len) return error.InvalidWav;
            pos += chunk.len;
            const size = std.mem.readInt(u32, chunk[4..8], .little);
            const is_data = std.mem.eql(u8, chunk[0..4], "data");
            const remaining = end - pos;
            // Python's wave writer can omit alignment after the final audio byte.
            const padded = if (is_data and size == remaining) size else @as(u64, size) + (size & 1);
            if (padded > remaining) return error.InvalidWav;
            if (std.mem.eql(u8, chunk[0..4], "fmt ")) {
                if (format != null) return error.InvalidWav;
                var buf: [40]u8 = undefined;
                const bytes = buf[0..@min(size, buf.len)];
                if (try file.readPositionalAll(io, bytes, pos) != bytes.len) return error.InvalidWav;
                format = try Format.parse(bytes, size);
            } else if (is_data) {
                if (data_start != null) return error.InvalidWav;
                data_start = pos;
                data_size = size;
            }
            pos += padded;
        }
        const fmt = format orelse return error.InvalidWav;
        const start = data_start orelse return error.InvalidWav;
        const alignment = fmt.container_bytes * fmt.channels;
        if (data_size % alignment != 0) return error.InvalidWav;
        if (data_size == 0) return error.EmptyTrack;
        return .{ .file = file, .io = io, .format = fmt, .data_start = start, .length = data_size / alignment };
    }

    pub fn close(w: *const Wav) void {
        w.file.close(w.io);
    }

    pub fn read(w: *const Wav, position: usize, samples: []i32) !void {
        const channels = w.format.channels;
        if (samples.len % channels != 0 or position > w.length or samples.len / channels > w.length - position) return error.InvalidFrameRange;
        const width = w.format.container_bytes;
        const offset = w.data_start + position * channels * width;
        const bytes = std.mem.sliceAsBytes(samples)[0 .. samples.len * width];
        if (try w.file.readPositionalAll(w.io, bytes, offset) != bytes.len) return error.InvalidWav;
        // Expand in place from the end so each packed sample is read before
        // a wider output sample can overwrite its bytes.
        var i = samples.len;
        while (i > 0) {
            i -= 1;
            const source = bytes[i * width ..];
            samples[i] = switch (width) {
                2 => std.mem.readInt(i16, source[0..2], .little),
                3 => std.mem.readInt(i24, source[0..3], .little),
                4 => std.mem.readInt(i32, source[0..4], .little) >> 8,
                else => unreachable,
            };
        }
    }
};

test "extensible front-left mono PCM reads individual samples at their frame positions" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const file = "RIFF\x40\x00\x00\x00WAVEfmt \x28\x00\x00\x00" ++
        "\xfe\xff\x01\x00\x80\xbb\x00\x00\x00\x77\x01\x00\x02\x00\x10\x00" ++
        "\x16\x00\x10\x00\x01\x00\x00\x00\x01\x00\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71" ++
        "data\x04\x00\x00\x00\x00\x80\xff\x7f";
    try dir.dir.writeFile(io, .{ .sub_path = "mono.wav", .data = file });
    const wav = try Wav.open(io, dir.dir, "mono.wav");
    defer wav.close();
    try std.testing.expectEqual(48000, wav.format.rate);
    try std.testing.expectEqual(1, wav.format.channels);
    try std.testing.expectEqual(1, wav.format.speaker_mask);
    try std.testing.expectEqual(2, wav.length);
    var sample: [1]i32 = undefined;
    try wav.read(1, &sample);
    try std.testing.expectEqual(32767, sample[0]);
    try wav.read(0, &sample);
    try std.testing.expectEqual(-32768, sample[0]);
    try std.testing.expectError(error.InvalidFrameRange, wav.read(2, &sample));
}

test "packed 24-bit mono accepts an unpadded final data chunk with complete samples" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const file = "RIFF\x2d\x00\x00\x00WAVEfmt \x10\x00\x00\x00" ++
        "\x01\x00\x01\x00\x80\xbb\x00\x00\x80\x32\x02\x00\x03\x00\x18\x00" ++
        "data\x09\x00\x00\x00\x00\x00\x80\xff\xff\xff\xff\xff\x7f";
    try dir.dir.writeFile(io, .{ .sub_path = "odd.wav", .data = file });
    const wav = try Wav.open(io, dir.dir, "odd.wav");
    defer wav.close();
    var samples: [3]i32 = undefined;
    try wav.read(0, &samples);
    try std.testing.expectEqualSlices(i32, &.{ -8388608, -1, 8388607 }, &samples);

    var truncated = file[0 .. file.len - 1].*;
    truncated[4] -= 1; // RIFF ends at EOF, but the data chunk still declares nine bytes.
    try dir.dir.writeFile(io, .{ .sub_path = "truncated.wav", .data = &truncated });
    try std.testing.expectError(error.InvalidWav, Wav.open(io, dir.dir, "truncated.wav"));
}

test "reject unsupported encodings, incomplete chunks and partial sample frames" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const valid = "RIFF\x28\x00\x00\x00WAVEfmt \x10\x00\x00\x00" ++
        "\x01\x00\x02\x00\x44\xac\x00\x00\x10\xb1\x02\x00\x04\x00\x10\x00" ++
        "data\x04\x00\x00\x00\x00\x80\xff\x7f";
    for ([_]struct { offset: usize, byte: u8, err: anyerror }{
        .{ .offset = 0, .byte = 'X', .err = error.InvalidWav },
        .{ .offset = 4, .byte = 255, .err = error.InvalidWav }, // RIFF extends past EOF
        .{ .offset = 16, .byte = 255, .err = error.InvalidWav }, // fmt extends past RIFF
        .{ .offset = 20, .byte = 3, .err = error.UnsupportedWavFormat }, // IEEE float
        .{ .offset = 22, .byte = 6, .err = error.UnsupportedWavFormat },
        .{ .offset = 32, .byte = 2, .err = error.InvalidWav }, // wrong block alignment
        .{ .offset = 34, .byte = 24, .err = error.InvalidWav },
        .{ .offset = 36, .byte = 'J', .err = error.InvalidWav }, // missing data
        .{ .offset = 40, .byte = 3, .err = error.InvalidWav }, // partial stereo frame
    }) |case| {
        var bytes = valid.*;
        bytes[case.offset] = case.byte;
        try dir.dir.writeFile(io, .{ .sub_path = "bad.wav", .data = &bytes });
        try std.testing.expectError(case.err, Wav.open(io, dir.dir, "bad.wav"));
    }
}
