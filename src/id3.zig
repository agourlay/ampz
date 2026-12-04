const std = @import("std");
const tags = @import("mp3_metadata.zig");
const Track = @import("track.zig").Track;
const Allocator = std.mem.Allocator;

const Encoding = enum(u8) { latin1, utf16, utf16be, utf8, _ };

fn textValue(alloc: Allocator, encoding: Encoding, raw: []const u8) ![]const u8 {
    return decodeText(alloc, encoding, raw, false);
}

fn decodeText(alloc: Allocator, encoding: Encoding, raw: []const u8, default_le: bool) ![]const u8 {
    const value = std.mem.trim(u8, std.mem.sliceTo(raw, 0), " \r\n\t");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    switch (encoding) {
        .utf8 => return if (std.unicode.utf8ValidateSlice(value)) alloc.dupe(u8, value) else "",
        .latin1 => for (value) |v| {
            var buf: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(v, &buf);
            try out.appendSlice(alloc, buf[0..n]);
        },
        .utf16, .utf16be => try appendUtf16(alloc, &out, raw, default_le),
        _ => return "",
    }
    const trimmed = std.mem.trim(u8, out.items, " \r\n\t");
    @memmove(out.items[0..trimmed.len], trimmed);
    out.shrinkRetainingCapacity(trimmed.len);
    return out.toOwnedSlice(alloc);
}
fn appendUtf16(alloc: Allocator, out: *std.ArrayList(u8), raw: []const u8, default_le: bool) !void {
    const le = std.mem.startsWith(u8, raw, &.{ 255, 254 });
    const bom = le or std.mem.startsWith(u8, raw, &.{ 254, 255 });
    var i: usize = if (bom) 2 else 0;
    const endian: std.builtin.Endian = if (le or (!bom and default_le)) .little else .big;
    while (i + 2 <= raw.len) {
        const unit = std.mem.readInt(u16, raw[i..][0..2], endian);
        i += 2;
        if (unit == 0) break;
        var code: u21 = unit;
        if (std.unicode.utf16IsHighSurrogate(unit) and i + 2 <= raw.len) {
            const low = std.mem.readInt(u16, raw[i..][0..2], endian);
            code = std.unicode.utf16DecodeSurrogatePair(&.{ unit, low }) catch 0xfffd;
            if (std.unicode.utf16IsLowSurrogate(low)) i += 2;
        }
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(code, &buf) catch continue;
        try out.appendSlice(alloc, buf[0..n]);
    }
}

fn readArtists(alloc: Allocator, track: *Track, encoding: Encoding, raw: []const u8) !void {
    const wide = encoding == .utf16 or encoding == .utf16be;
    const step: usize = if (wide) 2 else 1;
    const little = encoding == .utf16 and std.mem.startsWith(u8, raw, "\xff\xfe");
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    var start: usize = 0;
    while (start < raw.len) {
        var end = start;
        while (end + step <= raw.len and !std.mem.allEqual(u8, raw[end..][0..step], 0)) end += step;
        const name = try decodeText(alloc, encoding, raw[start..end], little);
        if (name.len != 0) try names.append(alloc, name);
        start = end + step;
    }
    try track.setArtists(alloc, &names);
}

// In v2.2/v2.3, stored frame lengths count bytes before the whole tag was
// escaped. Track the previous byte across reads, including skipped frames.
fn isStuffing(previous_ff: *bool, byte: u8) bool {
    const stuffed = previous_ff.* and byte == 0;
    previous_ff.* = byte == 0xff;
    return stuffed;
}

const TagBody = struct {
    file: *std.Io.File.Reader,
    end: u64,
    unsync: bool,
    previous_ff: bool = false,

    fn read(body: *TagBody, dst: []u8) !void {
        if (dst.len > body.end - body.file.logicalPos()) return error.EndOfStream;
        if (!body.unsync) return body.file.interface.readSliceAll(dst);
        for (dst) |*out| {
            while (body.file.logicalPos() < body.end) {
                const byte = try body.file.interface.takeByte();
                if (!isStuffing(&body.previous_ff, byte)) {
                    out.* = byte;
                    break;
                }
            } else return error.EndOfStream;
        }
    }

    fn skip(body: *TagBody, length: usize) !void {
        if (length > body.end - body.file.logicalPos()) return error.EndOfStream;
        if (!body.unsync) return body.file.seekBy(@intCast(length));
        var scratch: [4096]u8 = undefined;
        var left = length;
        while (left > 0) {
            const n = @min(left, scratch.len);
            try body.read(scratch[0..n]);
            left -= n;
        }
    }
};

const TagField = enum { title, artist, album, number, disc };
const tag_fields = std.StaticStringMap(TagField).initComptime(.{
    .{ "TT2", .title }, .{ "TIT2", .title }, .{ "TP1", .artist }, .{ "TPE1", .artist },
    .{ "TAL", .album }, .{ "TALB", .album }, .{ "TRK", .number }, .{ "TRCK", .number },
    .{ "TPA", .disc },  .{ "TPOS", .disc },
});

pub fn readTags(alloc: Allocator, io: std.Io, file: std.Io.File, track: *Track) !void {
    var end = (file.stat(io) catch return).size;
    const Span = struct { start: u64, end: u64 };
    var appended: std.ArrayList(Span) = .empty;
    defer appended.deinit(alloc);
    const source: tags.TagSource = .{ .file = .{ .handle = file, .io = io } };
    var legacy_offset: ?u64 = null;
    while (tags.TrailingTag.endingAt(source, end)) |tag| {
        switch (tag.kind) {
            .id3v2 => try appended.append(alloc, .{ .start = tag.start, .end = end }),
            .id3v1 => if (legacy_offset == null) {
                legacy_offset = tag.start;
            },
            .ape => {},
        }
        end = tag.start;
    }
    if (legacy_offset) |offset| {
        var tag: [128]u8 = undefined;
        if ((file.readPositionalAll(io, &tag, offset) catch 0) == tag.len) {
            inline for (.{ "title", "artist", "album" }, .{ 3, 33, 63 }) |field, field_offset| {
                const text = try textValue(alloc, .latin1, tag[field_offset..][0..30]);
                if (text.len > 0) @field(track, field) = text;
            }
            if (tag[125] == 0) track.number = tag[126];
        }
    }
    const fallback = track.*;
    try readId3v2(alloc, io, file, 0, end, track, &fallback);
    while (appended.pop()) |span| try readId3v2(alloc, io, file, span.start, span.end, track, &fallback);
}

fn readId3v2(alloc: Allocator, io: std.Io, file: std.Io.File, start_offset: u64, end: u64, track: *Track, fallback: *const Track) !void {
    var header: [10]u8 = undefined;
    if (end - start_offset < header.len or (file.readPositionalAll(io, &header, start_offset) catch 0) != header.len) return;
    const version = header[3];
    const flags = header[5];
    const total = tags.tagSize(&header);
    if (total == 0 or version < 2 or version > 4) return;
    if (version == 2 and flags & 0x40 != 0) return; // compressed tag
    const footer: usize = if (version == 4 and flags & 0x10 != 0) 10 else 0;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    reader.seekTo(start_offset + 10) catch return;
    var body: TagBody = .{
        .file = &reader,
        .end = start_offset + @min(total - footer, end - start_offset),
        .unsync = version < 4 and flags & 0x80 != 0,
    };
    const update = if (flags & 0x40 != 0) readExtendedHeader(&body, version) catch return else false;
    // A later ID3v2 tag replaces earlier ID3v2 fields unless marked as an update.
    if (!update) track.* = fallback.*;
    const prefix: usize = if (version == 2) 6 else 10;
    while (true) {
        body.read(header[0..prefix]) catch return;
        if (header[0] == 0) return;
        const id = header[0..if (version == 2) @as(usize, 3) else 4];
        const length: usize = switch (version) {
            2 => std.mem.readInt(u24, header[3..6], .big),
            3 => std.mem.readInt(u32, header[4..8], .big),
            else => syncSize(header[4..8]),
        };
        const format: u8 = if (version == 2) 0 else header[9];
        const supported: u8 = if (version == 4) 0x43 else 0x20;
        var data: [8192]u8 = undefined;
        if (length < 2 or length > data.len or format & ~supported != 0) {
            body.skip(length) catch return;
            continue;
        }
        const field = tag_fields.get(id) orelse {
            body.skip(length) catch return;
            continue;
        };
        body.read(data[0..length]) catch return;
        const payload = textPayload(data[0..length], version, flags, format) orelse continue;
        try applyText(alloc, track, field, version, payload);
    }
}
fn readExtendedHeader(body: *TagBody, version: u8) !bool {
    var header: [4]u8 = undefined;
    try body.read(&header);
    // v2.3 excludes the size field itself, v2.4 includes it.
    if (version == 3) {
        try body.skip(std.mem.readInt(u32, &header, .big));
        return false;
    }
    const size = syncSize(&header);
    if (size < 6) return error.InvalidExtendedHeader;
    try body.read(header[0..2]);
    if (header[0] != 1) return error.InvalidExtendedHeader;
    try body.skip(size - 6);
    return header[1] & 0x40 != 0;
}

fn textPayload(data: []u8, version: u8, flags: u8, format: u8) ?[]const u8 {
    var n = data.len;
    if (version == 4 and (flags & 0x80 != 0 or format & 0x02 != 0)) {
        // v2.4 stores each frame's escaped length, even if all frames are escaped.
        var previous_ff = false;
        n = 0;
        for (data) |byte| {
            if (isStuffing(&previous_ff, byte)) continue;
            data[n] = byte;
            n += 1;
        }
    }
    const grouped = format & (if (version == 4) @as(u8, 0x40) else 0x20) != 0;
    var start: usize = @intFromBool(grouped);
    if (version == 4 and format & 1 != 0) start += 4; // data length indicator
    return if (start < n) data[start..n] else null;
}

fn applyText(alloc: Allocator, track: *Track, field: TagField, version: u8, payload: []const u8) !void {
    const encoding: Encoding = @fromBackingInt(payload[0]);
    if (field == .artist and version == 4) {
        try readArtists(alloc, track, encoding, payload[1..]);
        return;
    }
    const text = try textValue(alloc, encoding, payload[1..]);
    if (text.len == 0) return;
    switch (field) {
        .title => track.title = text,
        .artist => {
            track.artist = text;
            track.artists = &.{};
        },
        .album => track.album = text,
        .number => track.number = Track.parseNumber(text),
        .disc => track.disc = Track.parseNumber(text),
    }
}
fn syncSize(bytes: []const u8) usize {
    var n: usize = 0;
    for (bytes) |b| n = n * 128 + (b & 127);
    return n;
}

test "latin1 and UTF16 tags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectEqualStrings("Björk", try textValue(alloc, .latin1, "Bj\xf6rk"));
    try std.testing.expectEqualStrings("東京", try textValue(alloc, .utf16, &.{ 254, 255, 0x67, 0x71, 0x4e, 0xac, 0, 0 }));
    try std.testing.expectEqual(@as(u16, 3), Track.parseNumber("03/14"));
}

test "UTF-16 titles decode supplementary glyphs and preserve text after an unpaired surrogate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectEqualStrings("🎶!", try textValue(alloc, .utf16, "\xff\xfe\x3c\xd8\xb6\xdf!\x00"));
    try std.testing.expectEqualStrings("🎶!", try textValue(alloc, .utf16be, "\xd8\x3c\xdf\xb6\x00!"));
    try std.testing.expectEqualStrings("�A", try textValue(alloc, .utf16be, "\xd8\x3c\x00A"));
}

test "ID3 unsynchronisation preserves text and subsequent frame boundaries" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (@import("fixtures/mp3_tags.zig").unsynchronised) |tag| {
        try dir.dir.writeFile(io, .{ .sub_path = "tagged.mp3", .data = tag });
        const file = try dir.dir.openFile(io, "tagged.mp3", .{});
        defer file.close(io);
        var track: Track = .{ .path = "", .title = "", .artist = "", .album = "" };
        try readTags(arena.allocator(), io, file, &track);
        try std.testing.expectEqualStrings("ÿà", track.title);
        try std.testing.expectEqualStrings("A", track.artist);
    }
}

test "v2.4 artist lists retain distinct names and inherited UTF-16 byte order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var track: Track = .{ .path = "", .artist = "", .title = "", .album = "" };
    for ([_][]const u8{ "A\x00Guest", "\xff\xfeA\x00\x00\x00G\x00u\x00e\x00s\x00t\x00", "\x00A\x00\x00\x00G\x00u\x00e\x00s\x00t" }, [_]Encoding{ .utf8, .utf16, .utf16be }) |raw, encoding| {
        try readArtists(arena.allocator(), &track, encoding, raw);
        try std.testing.expect(track.hasArtist("Guest"));
        try std.testing.expectEqualStrings("A, Guest", track.artist);
    }
}

test "track numbers trim whitespace across ID3 text encodings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ " 03/12 ", "\xff\xfe \x000\x003\x00/\x001\x002\x00 \x00", "\x00 \x000\x003\x00/\x001\x002\x00 ", " 03/12 " }, 0..) |raw, encoding| {
        const decoded = try textValue(arena.allocator(), @fromBackingInt(@intCast(encoding)), raw);
        try std.testing.expectEqualStrings("03/12", decoded);
        try std.testing.expectEqual(3, Track.parseNumber(decoded));
    }
}
