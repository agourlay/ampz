//! Native FLAC, RFC 9639. Positions and block sizes count samples per channel.
const std = @import("std");

const Format = struct {
    rate: u32,
    channels: usize,
    depth: u6,
    min_block: usize,
    max_block: usize,
};

pub const Metadata = struct {
    format: Format,
    total: u64,
    audio: u64,
    comments: ?struct { start: u64, end: u64 } = null,

    pub fn read(io: std.Io, file: std.Io.File, size: u64) !Metadata {
        var prefix: [42]u8 = undefined;
        if (try file.readPositionalAll(io, &prefix, 0) != prefix.len or
            !std.mem.eql(u8, prefix[0..4], "fLaC") or prefix[4] & 127 != 0 or
            std.mem.readInt(u24, prefix[5..8], .big) != 34) return error.InvalidFlac;
        const info = prefix[8..];
        const fields = std.mem.readInt(u64, info[10..18], .big);
        var meta: Metadata = .{
            .format = .{
                .rate = @intCast(fields >> 44),
                .channels = @intCast(1 + ((fields >> 41) & 7)),
                .depth = @intCast(1 + ((fields >> 36) & 31)),
                .min_block = std.mem.readInt(u16, info[0..2], .big),
                .max_block = std.mem.readInt(u16, info[2..4], .big),
            },
            .total = @as(u36, @truncate(fields)),
            .audio = prefix.len,
        };
        if (meta.format.rate == 0 or meta.format.min_block < 16 or meta.format.min_block > meta.format.max_block) return error.InvalidFlac;
        var last = prefix[4] & 128 != 0;
        while (!last) {
            var header: [4]u8 = undefined;
            if (try file.readPositionalAll(io, &header, meta.audio) != header.len) return error.InvalidFlac;
            last = header[0] & 128 != 0;
            const start = meta.audio + 4;
            const len = std.mem.readInt(u24, header[1..4], .big);
            if (start > size or len > size - start) return error.InvalidFlac;
            meta.audio = start + len;
            switch (header[0] & 127) {
                0, 127 => return error.InvalidFlac,
                4 => {
                    if (meta.comments != null) return error.InvalidFlac;
                    meta.comments = .{ .start = start, .end = meta.audio };
                },
                else => {},
            }
        }
        return meta;
    }
};

// MSB-first fields. The byte cursor always points at the next unread byte,
// with up to seven low bits of the preceding byte still available.
const Bits = struct {
    data: []const u8,
    pos: usize = 0,
    left: u3 = 0,

    fn read(b: *Bits, n: u6) !u32 {
        var value: u64 = if (b.left == 0) 0 else b.data[b.pos - 1] & ((@as(u8, 1) << b.left) - 1);
        var available: u6 = b.left;
        while (available < n) {
            if (b.pos == b.data.len) return error.InvalidFlac;
            value = (value << 8) | b.data[b.pos];
            b.pos += 1;
            available += 8;
        }
        b.left = @intCast(available - n);
        return @intCast(value >> b.left);
    }

    fn signed(b: *Bits, width: u6) !i32 {
        if (width == 0) return 0;
        const shift: u5 = @intCast(32 - width);
        return @as(i32, @bitCast((try b.read(width)) << shift)) >> shift;
    }

    fn unary(b: *Bits) !u32 {
        var zeros: u32 = 0;
        while (true) {
            if (b.left == 0) {
                if (b.pos == b.data.len) return error.InvalidFlac;
                const byte = b.data[b.pos];
                b.pos += 1;
                if (byte != 0) {
                    const leading = @clz(byte);
                    b.left = @intCast(7 - leading);
                    return std.math.add(u32, zeros, leading) catch error.InvalidFlac;
                }
                zeros = std.math.add(u32, zeros, 8) catch return error.InvalidFlac;
            } else {
                if (try b.read(1) != 0) return zeros;
                zeros = std.math.add(u32, zeros, 1) catch return error.InvalidFlac;
            }
        }
    }
};

fn codedNumber(b: *Bits) !u64 {
    const first: u8 = @intCast(try b.read(8));
    const count = @clz(~first);
    if (count == 0) return first;
    if (count == 1 or count == 8) return error.InvalidFlac;
    var value: u64 = first & (@as(u8, 127) >> @intCast(count));
    for (1..count) |_| {
        const byte = try b.read(8);
        if (byte >> 6 != 2) return error.InvalidFlac;
        value = (value << 6) | (byte & 63);
    }
    const minima = [_]u64{ 0, 0, 128, 0x800, 0x10000, 0x200000, 0x4000000, 0x80000000 };
    if (value < minima[count]) return error.InvalidFlac;
    return value;
}

fn residual(b: *Bits, param: u5) !i32 {
    const quotient = try b.unary();
    if (quotient > @as(u32, std.math.maxInt(u32)) >> param) return error.InvalidFlac;
    const folded = (quotient << param) | try b.read(param);
    if (folded == std.math.maxInt(u32)) return error.InvalidFlac;
    const magnitude: i32 = @intCast(folded >> 1);
    return if (folded & 1 == 0) magnitude else ~magnitude;
}

fn subframe(b: *Bits, samples: []i32, depth: u6) !void {
    const header = try b.read(8);
    if (header >= 128) return error.InvalidFlac;
    var width = depth;
    if (header & 1 != 0) {
        const zeros = try b.unary();
        if (zeros >= depth - 1) return error.InvalidFlac;
        width -= @intCast(zeros + 1);
    }
    const kind = header >> 1;
    switch (kind) {
        0 => @memset(samples, try b.signed(width)),
        1 => for (samples) |*s| {
            s.* = try b.signed(width);
        },
        8...12, 32...63 => {
            const order = if (kind >= 32) kind - 31 else kind - 8;
            if (order > samples.len) return error.InvalidFlac;
            for (samples[0..order]) |*s| s.* = try b.signed(width);
            var coeff: [32]i32 = undefined;
            var shift: u6 = 0;
            if (kind >= 32) {
                const precision = try b.read(4) + 1;
                if (precision == 16) return error.InvalidFlac;
                const quantization = try b.signed(5);
                if (quantization < 0) return error.InvalidFlac;
                shift = @intCast(quantization);
                for (coeff[0..order]) |*c| c.* = try b.signed(@intCast(precision));
            } else {
                const fixed = [5][4]i32{ .{ 0, 0, 0, 0 }, .{ 1, 0, 0, 0 }, .{ 2, -1, 0, 0 }, .{ 3, -3, 1, 0 }, .{ 4, -6, 4, -1 } };
                coeff[0..4].* = fixed[order];
            }

            const method = try b.read(2);
            if (method > 1) return error.InvalidFlac;
            const param_bits: u6 = @intCast(4 + method);
            const partitions = @as(usize, 1) << @intCast(try b.read(4));
            const per = samples.len / partitions;
            // FFmpeg can use an empty first residual partition when all its
            // samples are warm-ups. Its Rice parameter is still present.
            if (samples.len % partitions != 0 or per < order) return error.InvalidFlac;
            const limit = @as(i64, 1) << @intCast(width - 1);
            var i: usize = order;
            for (0..partitions) |p| {
                const param: u5 = @intCast(try b.read(param_bits));
                const escape = param == (@as(u32, 1) << @intCast(param_bits)) - 1;
                const raw: u6 = if (escape) @intCast(try b.read(5)) else 0;
                while (i < (p + 1) * per) : (i += 1) {
                    const delta = if (escape) try b.signed(raw) else try residual(b, param);
                    var prediction: i64 = 0;
                    for (coeff[0..order], 0..) |c, k| prediction += @as(i64, c) * samples[i - 1 - k];
                    const value = (prediction >> shift) + delta;
                    if (value < -limit or value >= limit) return error.InvalidFlac;
                    samples[i] = @intCast(value);
                }
            }
        },
        else => return error.InvalidFlac,
    }
    if (depth != width) for (samples) |*s| {
        s.* <<= @intCast(depth - width);
    };
}

const Frame = struct { size: usize, count: usize, variable: bool, number: u64 };

fn decode(data: []const u8, format: Format, scratch: []i32) !Frame {
    if (data.len < 6 or data[0] != 255 or data[1] & 0xfe != 0xf8 or data[3] & 1 != 0) return error.InvalidFlac;
    const assignment = data[3] >> 4;
    const channels: usize = switch (assignment) {
        0 => 1,
        1, 8...10 => 2,
        else => return error.InvalidFlac,
    };
    const depth: u6 = switch ((data[3] >> 1) & 7) {
        0 => format.depth,
        4 => 16,
        6 => 24,
        else => return error.InvalidFlac,
    };
    if (channels != format.channels or depth != format.depth) return error.InvalidFlac;
    var b: Bits = .{ .data = data, .pos = 4 };
    const number = try codedNumber(&b);
    const variable = data[1] & 1 != 0;
    const block_code = data[2] >> 4;
    const count: usize = switch (block_code) {
        0 => return error.InvalidFlac,
        1 => 192,
        2...5 => @as(usize, 576) << @intCast(block_code - 2),
        6 => 1 + try b.read(8),
        7 => 1 + try b.read(16),
        else => @as(usize, 256) << @intCast(block_code - 8),
    };
    if (count > format.max_block) return error.InvalidFlac;
    const rates = [_]u32{ 0, 88200, 176400, 192000, 8000, 16000, 22050, 24000, 32000, 44100, 48000, 96000 };
    const rate_code = data[2] & 15;
    const rate = switch (rate_code) {
        0 => format.rate,
        1...11 => rates[rate_code],
        12 => (try b.read(8)) * 1000,
        13 => try b.read(16),
        14 => (try b.read(16)) * 10,
        else => return error.InvalidFlac,
    };
    const crc8 = std.hash.crc.@"CRC-8/SMBUS".hash(data[0..b.pos]);
    if (rate != format.rate or try b.read(8) != crc8) return error.InvalidFlac;
    for (0..channels) |ch| {
        const side = if (assignment == 9) ch == 0 else assignment >= 8 and ch == 1;
        try subframe(&b, scratch[ch * count ..][0..count], depth + @intFromBool(side));
    }
    if (try b.read(b.left) != 0) return error.InvalidFlac;
    const crc16 = std.hash.crc.@"CRC-16/UMTS".hash(data[0..b.pos]);
    if (try b.read(16) != crc16) return error.InvalidFlac;
    const limit = @as(i32, 1) << @intCast(depth - 1);
    if (assignment >= 8) for (scratch[0..count], scratch[count..][0..count]) |*left, *right| {
        switch (assignment) {
            8 => right.* = left.* - right.*,
            9 => left.* += right.*,
            10 => {
                const mid = left.*;
                const side = right.*;
                right.* = mid - (side >> 1);
                left.* = right.* + side;
            },
            else => unreachable,
        }
        if (left.* < -limit or left.* >= limit or right.* < -limit or right.* >= limit) return error.InvalidFlac;
    };
    return .{ .size = b.pos, .count = count, .variable = variable, .number = number };
}

pub const Comments = struct {
    reader: std.Io.File.Reader,
    end: u64,
    remaining: u32,

    next_field: u64 = 0,

    const Key = enum { title, artist, album, track, disc, speaker_mask };
    const keys = std.StaticStringMapWithEql(Key, std.ascii.eqlIgnoreCase).initComptime(.{
        .{ "TITLE", .title },       .{ "ARTIST", .artist },   .{ "ALBUM", .album },
        .{ "TRACKNUMBER", .track }, .{ "DISCNUMBER", .disc }, .{ "WAVEFORMATEXTENSIBLE_CHANNEL_MASK", .speaker_mask },
    });

    pub fn init(meta: Metadata, io: std.Io, file: std.Io.File, buffer: []u8) !Comments {
        const span = meta.comments orelse return .{ .reader = file.reader(io, buffer), .end = 0, .remaining = 0 };
        var c: Comments = .{ .reader = file.reader(io, buffer), .end = span.end, .remaining = 0 };
        try c.reader.seekTo(span.start);
        const vendor = try c.length();
        if (vendor > c.end - c.reader.logicalPos()) return error.InvalidFlac;
        try c.reader.seekBy(vendor);
        c.remaining = try c.length();
        c.next_field = c.reader.logicalPos();
        return c;
    }

    fn length(c: *Comments) !u32 {
        if (c.end - c.reader.logicalPos() < 4) return error.InvalidFlac;
        return std.mem.readInt(u32, try c.reader.interface.takeArray(4), .little);
    }

    // Inspect just the key. An unread value (including artwork) is skipped on
    // the next call without copying it into memory.
    pub fn next(c: *Comments) !?Key {
        while (c.remaining != 0) {
            c.remaining -= 1;
            try c.reader.seekTo(c.next_field);
            const size = try c.length();
            const start = c.reader.logicalPos();
            if (size > c.end - start) return error.InvalidFlac;
            c.next_field = start + size;
            const prefix = try c.reader.interface.peek(@min(keys.max_len + 1, size));
            const eq = std.mem.findScalar(u8, prefix, '=') orelse continue;
            const key = keys.get(prefix[0..eq]) orelse continue;
            c.reader.interface.toss(eq + 1);
            return key;
        }
        return null;
    }

    pub fn readValue(c: *Comments, alloc: std.mem.Allocator) ![]u8 {
        return c.reader.interface.readAllocAll(alloc, @intCast(c.next_field - c.reader.logicalPos()));
    }
};

pub const Flac = struct {
    format: Format,
    speaker_mask: u18,
    length: usize,
    alloc: std.mem.Allocator,
    data: []const u8,
    scratch: []i32,
    frames: std.ArrayList(Entry) = .empty,
    indexed: usize = 0,
    next_offset: usize = 0,
    cached: ?usize = null,
    sample_numbered: bool = false,

    const Entry = struct { start: usize, offset: usize, count: usize };

    pub fn open(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !Flac {
        const file = try dir.openFile(io, path, .{});
        defer file.close(io);
        const size = (try file.stat(io)).size;
        const meta = try Metadata.read(io, file, size);
        if (meta.format.channels > 2 or (meta.format.depth != 16 and meta.format.depth != 24)) return error.UnsupportedFlacFormat;
        if (size <= meta.audio) return error.InvalidFlac;
        var buffer: [8192]u8 = undefined;
        var comments = try Comments.init(meta, io, file, &buffer);
        var mask: u18 = 0;
        while (try comments.next()) |key| {
            if (key != .speaker_mask) continue;
            const raw = try comments.readValue(alloc);
            defer alloc.free(raw);
            const value = std.mem.trim(u8, raw, " \t\r\n");
            if (!std.ascii.startsWithIgnoreCase(value, "0x") or value.len == 2) return error.InvalidFlac;
            for (value[2..]) |digit| if (!std.ascii.isHex(digit)) return error.InvalidFlac;
            mask = std.fmt.parseInt(u18, value[2..], 16) catch return error.UnsupportedFlacChannelMask;
            if (@popCount(mask) != meta.format.channels) return error.UnsupportedFlacChannelMask;
        }
        const data = try alloc.alloc(u8, std.math.cast(usize, size - meta.audio) orelse return error.FileTooBig);
        errdefer alloc.free(data);
        if (try file.readPositionalAll(io, data, meta.audio) != data.len) return error.InvalidFlac;
        const scratch = try alloc.alloc(i32, meta.format.channels * meta.format.max_block);
        errdefer alloc.free(scratch);
        var song: Flac = .{
            .format = meta.format,
            .speaker_mask = mask,
            .length = std.math.cast(usize, meta.total) orelse return error.FileTooBig,
            .alloc = alloc,
            .data = data,
            .scratch = scratch,
        };
        errdefer song.frames.deinit(alloc);
        try song.indexNext();
        if (song.length == 0) {
            while (song.next_offset < data.len) {
                try io.checkCancel();
                try song.indexNext();
            }
            song.length = song.indexed;
        }
        return song;
    }

    pub fn deinit(s: *Flac) void {
        s.frames.deinit(s.alloc);
        s.alloc.free(s.scratch);
        s.alloc.free(s.data);
    }

    fn indexNext(s: *Flac) !void {
        s.cached = null;
        const frame = try decode(s.data[s.next_offset..], s.format, s.scratch);
        if ((s.data[1] & 1 != 0) != frame.variable) return error.InvalidFlac;
        // Pre-2007 variable-block streams leave the strategy bit clear. When
        // STREAMINFO allows different block sizes, the second frame number
        // distinguishes a sample offset from a frame ordinal (RFC 9639 B.1).
        const ordinal = s.frames.items.len;
        const legacy = ordinal == 1 and s.format.min_block != s.format.max_block and frame.number == s.indexed;
        const sample_numbered = frame.variable or s.sample_numbered or legacy;
        if (sample_numbered) {
            if (frame.number != s.indexed) return error.InvalidFlac;
        } else if (frame.number != ordinal or frame.number > std.math.maxInt(u31)) return error.InvalidFlac;
        const end = s.next_offset + frame.size;
        const last = end == s.data.len;
        if (frame.count < s.format.min_block and !last) return error.InvalidFlac;
        if (!sample_numbered and ordinal != 0) {
            const block = s.frames.items[0].count;
            if (frame.count > block or (!last and frame.count != block)) return error.InvalidFlac;
        }
        const samples = std.math.add(usize, s.indexed, frame.count) catch return error.InvalidFlac;
        if (s.length != 0 and (samples > s.length or (samples == s.length) != last)) return error.InvalidFlac;
        try s.frames.append(s.alloc, .{ .start = s.indexed, .offset = s.next_offset, .count = frame.count });
        s.sample_numbered = sample_numbered;
        s.cached = ordinal;
        s.indexed = samples;
        s.next_offset = end;
    }

    pub fn prepareSeek(s: *Flac, io: std.Io, position: usize) !void {
        if (position >= s.length) return error.InvalidFrameRange;
        while (position >= s.indexed) {
            try io.checkCancel();
            try s.indexNext();
        }
        _ = try s.frameAt(position);
    }

    fn frameAt(s: *Flac, pos: usize) !Entry {
        while (pos >= s.indexed) try s.indexNext();
        if (s.cached) |i| {
            const e = s.frames.items[i];
            if (pos >= e.start and pos - e.start < e.count) return e;
        }
        const entries = s.frames.items;
        const i = std.sort.partitionPoint(Entry, entries, pos, struct {
            fn before(p: usize, e: Entry) bool {
                return e.start <= p;
            }
        }.before) - 1;
        const e = entries[i];
        s.cached = null;
        _ = try decode(s.data[e.offset..], s.format, s.scratch);
        s.cached = i;
        return e;
    }

    pub fn read(s: *Flac, position: usize, out: []i32) !void {
        const ch = s.format.channels;
        if (out.len % ch != 0 or position > s.length or out.len / ch > s.length - position) return error.InvalidFrameRange;
        var written: usize = 0;
        while (written < out.len) {
            const pos = position + written / ch;
            const e = try s.frameAt(pos);
            const offset = pos - e.start;
            const n = @min((out.len - written) / ch, e.count - offset);
            for (0..ch) |c| {
                for (s.scratch[c * e.count + offset ..][0..n], 0..) |sample, i|
                    out[written + i * ch + c] = sample;
            }
            written += n * ch;
        }
    }
};

test "FLAC rejects unsupported STREAMINFO, incomplete metadata and damaged frames" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const source = @embedFile("fixtures/mono.flac");
    var bytes = source.*;
    for ([_]struct { pos: usize, flip: u8, err: anyerror }{
        .{ .pos = 0, .flip = 255, .err = error.InvalidFlac },
        .{ .pos = 20, .flip = 4, .err = error.UnsupportedFlacFormat }, // Channel count
        .{ .pos = 21, .flip = 16, .err = error.UnsupportedFlacFormat }, // Sample depth
        .{ .pos = 43, .flip = 128, .err = error.InvalidFlac }, // Metadata length
    }) |case| {
        bytes[case.pos] ^= case.flip;
        try tmp.dir.writeFile(t.io, .{ .sub_path = "clip.flac", .data = &bytes });
        try t.expectError(case.err, Flac.open(t.allocator, t.io, tmp.dir, "clip.flac"));
        bytes[case.pos] ^= case.flip;
    }
    // A bad final CRC is detected when seeking into the unindexed tail.
    bytes[bytes.len - 1] ^= 1;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "clip.flac", .data = &bytes });
    var track = try Flac.open(t.allocator, t.io, tmp.dir, "clip.flac");
    defer track.deinit();
    var first: [1]i32 = undefined;
    var result: [1]i32 = undefined;
    try track.read(0, &first);
    try t.expectError(error.InvalidFlac, track.read(track.length - 1, &result));
    try track.read(0, &result);
    try t.expectEqual(first, result);
}

test "explicitly unassigned FLAC channels cannot use the default speaker layout" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var file = @embedFile("fixtures/variable.flac").*;
    const pos = std.mem.indexOf(u8, &file, "0X0030").?;
    @memcpy(file[pos..][0..6], "0X0000");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "unassigned.flac", .data = &file });
    if (Flac.open(t.allocator, t.io, tmp.dir, "unassigned.flac")) |track| {
        var unexpected = track;
        defer unexpected.deinit();
        return error.ExpectedUnsupportedChannelMask;
    } else |err| try t.expectEqual(error.UnsupportedFlacChannelMask, err);
}

test "legacy variable-block FLAC indexes sample offsets with a clear strategy bit" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    // Mono, 32 kHz, 53 samples. Three constant subframes start at 0, 16, 48.
    const streaminfo = "\x00\x10\x00\x20" ++ @as([6]u8, @splat(0)) ++
        "\x07\xd0\x00\xf0\x00\x00\x00\x35" ++ @as([16]u8, @splat(0));
    const file = "fLaC\x80\x00\x00\x22" ++ streaminfo ++
        "\xff\xf8\x68\x08\x00\x0f\x26\x00\x00\x6f\x6f\xe2" ++
        "\xff\xf8\x68\x08\x10\x1f\x01\x00\xff\x22\x87\xdd" ++
        "\xff\xf8\x68\x08\x30\x04\xee\x00\x01\x4d\x4a\x74";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "legacy.flac", .data = file });
    var track = try Flac.open(t.allocator, t.io, tmp.dir, "legacy.flac");
    defer track.deinit();
    try t.expectEqual(53, track.length);
    var samples: [2]i32 = undefined;
    try track.read(47, &samples);
    try t.expectEqualSlices(i32, &.{ -222, 333 }, &samples);
    try track.read(15, &samples);
    try t.expectEqualSlices(i32, &.{ 111, -222 }, &samples);
}

test "24-bit predictor can fill the first Rice partition with warm-ups" {
    // First-order prediction, four single-sample partitions. The first
    // partition has a Rice parameter and zero residuals. The rest store -1, 0, 0.
    var bits: Bits = .{ .data = "\x12\x12\x34\x57\x09\xc1\x18\x20" };
    var samples: [4]i32 = undefined;
    try subframe(&bits, &samples, 24);
    try std.testing.expectEqualSlices(i32, &.{ 0x123457, 0x123456, 0x123456, 0x123456 }, &samples);
}
