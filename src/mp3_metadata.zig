const std = @import("std");

pub fn tagSize(data: []const u8) usize {
    if (data.len < 10 or !std.mem.eql(u8, data[0..3], "ID3")) return 0;
    var size: usize = 0;
    for (data[6..10]) |v| {
        if (v >= 128) return 0;
        size = size * 128 + v;
    }
    return 10 + size + @as(usize, if (data[3] == 4 and data[5] & 16 != 0) 10 else 0);
}

pub const TagSource = union(enum) {
    bytes: []const u8,
    file: struct { handle: std.Io.File, io: std.Io },

    fn readAt(source: TagSource, offset: u64, out: []u8) bool {
        switch (source) {
            .bytes => |bytes| {
                if (offset > bytes.len or out.len > bytes.len - offset) return false;
                @memcpy(out, bytes[@intCast(offset)..][0..out.len]);
                return true;
            },
            .file => |file| return (file.handle.readPositionalAll(file.io, out, offset) catch 0) == out.len,
        }
    }
};

pub const TrailingTag = struct {
    kind: enum { id3v1, id3v2, ape },
    start: u64,

    // Both library scanning and playback use the same footer validation. Looking
    // up a tag reads only its boundaries, even when it contains large artwork.
    pub fn endingAt(source: TagSource, end: u64) ?TrailingTag {
        if (end < 20) return null;
        var buf: [128]u8 = undefined;
        const tail = buf[0..@as(usize, @intCast(@min(buf.len, end)))];
        if (!source.readAt(end - tail.len, tail)) return null;

        const id3 = tail[tail.len - 10 ..][0..10];
        if (std.mem.eql(u8, id3[0..4], "3DI\x04") and id3[5] & 0x10 != 0) {
            var expected = id3.*;
            @memcpy(expected[0..3], "ID3");
            const size = tagSize(&expected);
            var header: [10]u8 = undefined;
            if (size >= 20 and size <= end and source.readAt(end - size, &header) and std.mem.eql(u8, &header, &expected))
                return .{ .kind = .id3v2, .start = end - size };
        }
        if (tail.len >= 32) {
            const footer = tail[tail.len - 32 ..][0..32];
            if (std.mem.eql(u8, footer[0..8], "APETAGEX")) {
                const version = std.mem.readInt(u32, footer[8..12], .little);
                const size = std.mem.readInt(u32, footer[12..16], .little);
                const flags = std.mem.readInt(u32, footer[20..24], .little);
                if ((version == 1000 or version == 2000) and size >= 32 and size <= end and flags & (1 << 29) == 0) {
                    var start = end - size;
                    var header: [32]u8 = undefined;
                    if (flags & (1 << 31) != 0 and start >= 32 and source.readAt(start - 32, &header) and
                        std.mem.eql(u8, header[0..20], footer[0..20]) and
                        std.mem.readInt(u32, header[20..24], .little) == (flags | (1 << 29))) start -= 32;
                    return .{ .kind = .ape, .start = start };
                }
            }
        }
        // Check the three-byte ID3v1 signature only after ruling out a footer.
        if (tail.len == 128 and std.mem.eql(u8, tail[0..3], "TAG")) return .{ .kind = .id3v1, .start = end - 128 };
        return null;
    }
};

pub fn withoutTrailingTags(data: []const u8) []const u8 {
    var end: u64 = data.len;
    while (TrailingTag.endingAt(.{ .bytes = data }, end)) |tag| end = tag.start;
    return data[0..@intCast(end)];
}
