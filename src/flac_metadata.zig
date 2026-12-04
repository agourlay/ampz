const std = @import("std");

pub const Format = struct {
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
