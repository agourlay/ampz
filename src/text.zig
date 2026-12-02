const std = @import("std");
const japanese = @import("japanese.zig");
const emoji = @import("emoji.zig");

pub fn nextCodepoint(value: []const u8, pos: *usize) u21 {
    const rest = value[pos.*..];
    pos.* += 1;
    const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch return 0xfffd;
    if (n > rest.len) return 0xfffd;
    const code = std.unicode.utf8Decode(rest[0..n]) catch return 0xfffd;
    pos.* += n - 1;
    return if (code < 32 or code == 127) ' ' else code;
}

fn composeLetter(base: u21, mark: u21) ?u21 {
    if (mark != 0x0308) return japanese.composeKana(base, mark);
    return switch (base) {
        'A' => 'Ä',
        'E' => 'Ë',
        'H' => 'Ḧ',
        'I' => 'Ï',
        'O' => 'Ö',
        'U' => 'Ü',
        'W' => 'Ẅ',
        'X' => 'Ẍ',
        'Y' => 'Ÿ',
        'a' => 'ä',
        'e' => 'ë',
        'h' => 'ḧ',
        'i' => 'ï',
        'o' => 'ö',
        't' => 'ẗ',
        'u' => 'ü',
        'w' => 'ẅ',
        'x' => 'ẍ',
        'y' => 'ÿ',
        else => null,
    };
}

// Compose the same letter forms for painting, editing and search.
pub fn nextComposed(value: []const u8, pos: *usize) u21 {
    const code = nextCodepoint(value, pos);
    if (pos.* < value.len and value[pos.*] >= 0x80) {
        var next = pos.*;
        if (composeLetter(code, nextCodepoint(value, &next))) |composed| {
            pos.* = next;
            return composed;
        }
    }
    return code;
}

pub const Glyph = struct { code: u21, tile: ?*const emoji.Tile = null };

pub fn nextGlyph(value: []const u8, pos: *usize) ?Glyph {
    const start = pos.*;
    const code = nextComposed(value, pos);
    switch (code) {
        0xfe0e, 0xfe0f, 0x200d, 0x200b => return null,
        else => {},
    }
    var glyph: Glyph = .{ .code = code };
    if (emoji.match(value[start..])) |icon| {
        glyph.tile = icon.tile;
        pos.* = start + icon.len;
    }
    // A selector belongs to its base even when requesting a plain text glyph.
    for ([_][]const u8{ "\u{fe0e}", "\u{fe0f}" }) |selector| {
        if (std.mem.startsWith(u8, value[pos.*..], selector)) pos.* += selector.len;
    }
    return glyph;
}

// Include invisible separators following a visible glyph in its editing span.
pub fn nextBoundary(value: []const u8, start: usize) usize {
    var end = start;
    while (end < value.len) if (nextGlyph(value, &end) != null) break;
    while (end < value.len) {
        var next = end;
        if (nextGlyph(value, &next) != null) break;
        end = next;
    }
    return end;
}
