const std = @import("std");
const japanese = @import("japanese.zig");
const emoji = @import("emoji.zig");
const unicode = @import("text.zig");

pub const Letter = struct {
    code: u21,
    width: usize,
    glyph: union(enum) { font, bitmap: *const japanese.Bitmap, emoji: *const emoji.Tile } = .font,
};

// U+29F8 BIG SOLIDUS, a tall slash missing from the X11 fixed fonts.
// The eight-pixel stroke spans the full 16-row bitmap.
const big_solidus: japanese.Bitmap = blk: {
    var bitmap: japanese.Bitmap = @splat(0);
    for (0..16) |row| bitmap[2 * row] = @as(u8, 1) << @intCast(row / 2);
    break :blk bitmap;
};

// U+0964 DEVANAGARI DANDA, an upright punctuation stroke.
const danda: japanese.Bitmap = blk: {
    var bitmap: japanese.Bitmap = @splat(0);
    for (4..15) |row| bitmap[2 * row] = 0x20;
    break :blk bitmap;
};

fn nextLetter(value: []const u8, pos: *usize, pitch: usize) ?Letter {
    const glyph = unicode.nextGlyph(value, pos) orelse return null;
    const code = glyph.code;
    if (code == '⧸') return .{ .code = code, .glyph = .{ .bitmap = &big_solidus }, .width = 9 };
    if (code == '।') return .{ .code = code, .glyph = .{ .bitmap = &danda }, .width = 6 };
    if (glyph.tile) |tile| return .{ .code = code, .glyph = .{ .emoji = tile }, .width = 16 };
    if (japanese.lookup(code)) |bitmap| return .{
        .code = code,
        .glyph = .{ .bitmap = bitmap },
        .width = if (code >= 0xff61 and code <= 0xff9f) 8 else 16,
    };
    return .{ .code = code, .width = pitch };
}

// An editing cursor can sit between code points drawn as one glyph. Keep the
// glyph together and draw the caret at its trailing edge in that case.
pub fn inputViewport(text: []const u8, cursor: usize, width: usize, pitch: usize) struct { start: usize, end: usize, caret: usize } {
    var end: usize = 0;
    var start: usize = 0;
    var pixels: usize = 0;
    while (end < cursor) {
        if (nextLetter(text, &end, pitch)) |letter| pixels += letter.width;
        while (pixels > width) {
            if (nextLetter(text, &start, pitch)) |letter| pixels -= letter.width;
        }
    }
    // Include whole glyphs to the right of the caret in the same visible slice.
    var remaining = width - pixels;
    while (end < text.len) {
        var next = end;
        if (nextLetter(text, &next, pitch)) |letter| {
            if (letter.width > remaining) break;
            remaining -= letter.width;
        }
        end = next;
    }
    return .{ .start = start, .end = end, .caret = pixels };
}

pub fn inputHit(text: []const u8, x: usize, pitch: usize) usize {
    var pos: usize = 0;
    var pixels: usize = 0;
    while (pos < text.len) {
        const start = pos;
        const letter = nextLetter(text, &pos, pitch) orelse continue;
        if (pixels + (letter.width + 1) / 2 > x) return if (pixels == 0) 0 else start;
        pixels += letter.width;
    }
    return text.len;
}

pub fn fitLabel(value: []const u8, width: usize, pitch: usize, buf: *[240]Letter) []const Letter {
    var used: usize = 0;
    var pos: usize = 0;
    var n: usize = 0;
    while (pos < value.len) {
        const letter = nextLetter(value, &pos, pitch) orelse continue;
        if (n == buf.len or letter.width > width - used) break;
        buf[n] = letter;
        used += letter.width;
        n += 1;
    } else return buf[0..n];
    if (width >= 3 * pitch) {
        while (n > buf.len - 3 or width - used < 3 * pitch) {
            n -= 1;
            used -= buf[n].width;
        }
        @memset(buf[n..][0..3], .{ .code = '.', .width = pitch });
        n += 3;
    }
    return buf[0..n];
}

test "mixed Japanese and Latin labels fit the column in pixels" {
    var buf: [240]Letter = undefined;
    const chars = fitLabel("A東京か\u{3099}ﾝ𠮷", 78, 6, &buf);
    try std.testing.expectEqual(6, chars.len);
    for (chars, [_]u21{ 'A', '東', '京', 'が', 'ﾝ', '𠮷' }, [_]usize{ 6, 16, 16, 16, 8, 16 }) |c, code, width| {
        try std.testing.expectEqual(code, c.code);
        try std.testing.expectEqual(width, c.width);
        try std.testing.expectEqual(code != 'A', c.glyph == .bitmap);
    }
    const clipped = fitLabel("東京の空", 50, 6, &buf);
    try std.testing.expectEqual(5, clipped.len);
    try std.testing.expectEqual(@as(u21, '京'), clipped[1].code);
    for (clipped[2..]) |c| try std.testing.expectEqual(@as(u21, '.'), c.code);
}

test "big solidus glyphs fit beside emoji and fullwidth quotes" {
    var buf: [240]Letter = undefined;
    for ([_]usize{ 6, 9 }) |pitch| {
        const letters = fitLabel("🎶⧸⧸＂A＂", 240, pitch, &buf);
        try std.testing.expectEqual(6, letters.len);
        try std.testing.expect(letters[0].glyph == .emoji);
        for (letters[1..3]) |slash| {
            try std.testing.expectEqual(@as(u21, '⧸'), slash.code);
            try std.testing.expect(slash.glyph.bitmap == &big_solidus);
            try std.testing.expectEqual(9, slash.width);
        }
        try std.testing.expect(letters[3].glyph == .bitmap and letters[5].glyph == .bitmap);
    }
}

test "search clicks choose the nearest caret around big solidus glyphs" {
    const text = "界⧸⧸";
    const start = "界".len;
    const middle = "界⧸".len;
    const x = inputViewport(text, start, 100, 6).caret;
    try std.testing.expectEqual(start, inputHit(text, x + 4, 6));
    try std.testing.expectEqual(middle, inputHit(text, x + 5, 6));
    try std.testing.expectEqual(middle, inputHit(text, x + 9 + 4, 6));
    try std.testing.expectEqual(text.len, inputHit(text, x + 9 + 5, 6));
}

test "search viewport keeps a composed glyph together across the caret" {
    const text = "Au\u{0308}Z";
    for ([_]usize{ "Au".len, "Au\u{0308}".len }) |cursor| {
        const view = inputViewport(text, cursor, 6, 6);
        try std.testing.expectEqualStrings("u\u{0308}", text[view.start..view.end]);
        try std.testing.expectEqualStrings("Z", text[view.end..]);
        try std.testing.expectEqual(6, view.caret);
    }
}

test "search viewport preserves text presentation and excludes a clipped glyph from clicks" {
    const text = "♥\u{fe0e}Z山";
    const view = inputViewport(text, "♥".len, 20, 6);
    const visible = text[view.start..view.end];
    try std.testing.expectEqualStrings("♥\u{fe0e}Z", visible);
    try std.testing.expectEqual(6, view.caret);
    try std.testing.expectEqual(visible.len, inputHit(visible, 20, 6));
}

test "a full label only ellipsizes when another visible glyph follows" {
    var buf: [240]Letter = undefined;
    const letters: [buf.len]u8 = @splat('A');
    const label = letters ++ "\u{200b}";
    for ([_]usize{ 6, 9 }) |pitch| {
        const full = fitLabel(label, buf.len * pitch, pitch, &buf);
        try std.testing.expectEqual(buf.len, full.len);
        for (full) |letter| try std.testing.expectEqual(@as(u21, 'A'), letter.code);
        const clipped = fitLabel(label ++ "B", buf.len * pitch, pitch, &buf);
        for (clipped[buf.len - 3 ..]) |letter| try std.testing.expectEqual(@as(u21, '.'), letter.code);
    }
}

test "danda and Hangul fit alongside Latin letters in both fonts" {
    const label = "A।가흩힣।B";
    var buf: [240]Letter = undefined;
    for ([_]usize{ 6, 9 }) |pitch| {
        var text = (try std.unicode.Utf8View.init(label)).iterator();
        var width: usize = 0;
        const letters = fitLabel(label, 100, pitch, &buf);
        for (letters) |letter| {
            const code = text.nextCodepoint() orelse return error.UnexpectedGlyph;
            try std.testing.expectEqual(code, letter.code);
            const expected_width: usize = switch (code) {
                '।' => 6,
                0xac00...0xd7a3 => 16,
                else => pitch,
            };
            try std.testing.expectEqual(expected_width, letter.width);
            if (code > 127) {
                const bitmap = letter.glyph.bitmap;
                try std.testing.expect(!std.mem.allEqual(u8, bitmap, 0));
            }
            width += expected_width;
        }
        try std.testing.expect(text.nextCodepoint() == null);
        try std.testing.expectEqual(letters.len, fitLabel(label, width, pitch, &buf).len);
        const clipped = fitLabel(label, width - 1, pitch, &buf);
        try std.testing.expectEqual(@as(u21, '.'), clipped[clipped.len - 1].code);
    }
}

test "zero-width spaces, decomposed umlauts and the reference mark fit in both fonts" {
    var buf: [240]Letter = undefined;
    for ([_]usize{ 6, 9 }) |pitch| {
        const spaced = fitLabel("\u{200b}山\u{200b}川\u{200b}", 32, pitch, &buf);
        try std.testing.expectEqual(2, spaced.len);
        try std.testing.expectEqual(@as(u21, '山'), spaced[0].code);
        try std.testing.expectEqual(@as(u21, '川'), spaced[1].code);

        const accented = fitLabel("u\u{0308}Z", 2 * pitch, pitch, &buf);
        try std.testing.expectEqual(2, accented.len);
        try std.testing.expectEqual(@as(u21, 'ü'), accented[0].code);
        try std.testing.expectEqual(@as(u21, 'Z'), accented[1].code);

        const mark = fitLabel("※", 16, pitch, &buf);
        try std.testing.expectEqual(1, mark.len);
        try std.testing.expectEqual(16, mark[0].width);
        const bitmap = mark[0].glyph.bitmap;
        try std.testing.expect(!std.mem.allEqual(u8, bitmap, 0));
    }
}

test "color emoji sequences fit as one glyph alongside Japanese and emoticons" {
    var buf: [240]Letter = undefined;
    const letters = fitLabel("夜👩🏽‍🎤🇯🇵1️⃣❤️:-)", 98, 6, &buf);
    try std.testing.expectEqual(8, letters.len);
    try std.testing.expect(letters[0].glyph == .bitmap);
    for (letters[1..5]) |letter| {
        try std.testing.expect(letter.glyph == .emoji);
        try std.testing.expectEqual(16, letter.width);
    }
    for (letters[5..], ":-)") |letter, ascii| try std.testing.expectEqual(ascii, letter.code);
    const clipped = fitLabel("👩🏽‍🎤🇯🇵🎶🎶", 34, 6, &buf);
    try std.testing.expectEqual(4, clipped.len);
    try std.testing.expect(clipped[0].glyph == .emoji);
    for (clipped[1..]) |letter| try std.testing.expectEqual(@as(u21, '.'), letter.code);
    const text_heart = fitLabel("♥\u{fe0e}", 6, 6, &buf);
    try std.testing.expectEqual(1, text_heart.len);
    try std.testing.expect(text_heart[0].glyph != .emoji);
}
