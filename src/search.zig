const std = @import("std");
const Track = @import("library.zig").Track;

const unicode = @import("text.zig");

fn nextSearch(text: []const u8, pos: *usize) ?u21 {
    while (pos.* < text.len) {
        const c = unicode.nextComposed(text, pos);
        if (c == 0x200b) continue;
        return if (c < 128) std.ascii.toLower(@intCast(c)) else c;
    }
    return null;
}

fn needsComposition(s: []const u8) bool {
    for ([_][]const u8{ "\u{200b}", "\u{0308}", "\u{3099}", "\u{309a}" }) |mark| {
        if (std.mem.find(u8, s, mark) != null) return true;
    }
    return false;
}

fn contains(field: []const u8, word: []const u8, normalize_word: bool) bool {
    if (!normalize_word and !needsComposition(field)) return std.ascii.findIgnoreCase(field, word) != null;
    var start: usize = 0;
    var needle: usize = 0;
    const first = nextSearch(word, &needle) orelse return true;
    while (nextSearch(field, &start)) |c| {
        if (c != first) continue;
        var pos = start;
        var i = needle;
        while (nextSearch(word, &i)) |wanted| {
            if (nextSearch(field, &pos) != wanted) break;
        } else return true;
    }
    return false;
}

pub const Term = struct {
    text: []const u8,
    normalize: bool,

    fn init(text: []const u8) Term {
        return .{ .text = text, .normalize = needsComposition(text) };
    }

    fn matches(term: Term, track: *const Track) bool {
        for ([_][]const u8{ track.title, track.artist, track.album, track.path }) |field| {
            if (contains(field, term.text, term.normalize)) return true;
        }
        return false;
    }
};

pub fn matchesTerms(track: *const Track, terms: []const Term) bool {
    for (terms) |term| if (!term.matches(track)) return false;
    return true;
}

pub const Input = struct {
    pub const capacity = 1024;
    data: [capacity]u8 = undefined,
    len: usize = 0,
    cursor: usize = 0,

    pub fn text(input: *const Input) []const u8 {
        return input.data[0..input.len];
    }

    // Each pair of adjacent terms needs at least one separator byte.
    pub const TermBuffer = [(capacity + 1) / 2]Term;

    pub fn terms(input: *const Input, buffer: *TermBuffer) []const Term {
        var words = std.mem.tokenizeAny(u8, input.text(), " \t\n\r");
        var count: usize = 0;
        while (words.next()) |word| {
            buffer[count] = Term.init(word);
            count += 1;
        }
        return buffer[0..count];
    }

    pub fn insert(input: *Input, value: []const u8) bool {
        if (value.len == 0 or value.len > capacity - input.len or !std.unicode.utf8ValidateSlice(value)) return false;
        @memmove(input.data[input.cursor + value.len ..][0 .. input.len - input.cursor], input.data[input.cursor..input.len]);
        for (value, input.data[input.cursor..][0..value.len]) |byte, *out| out.* = if (byte < 32 or byte == 127) ' ' else byte;
        input.len += value.len;
        input.cursor += value.len;
        input.snapCursor();

        return true;
    }

    // Inserting or erasing bytes can join glyphs across the edit.
    fn snapCursor(input: *Input) void {
        var pos: usize = 0;
        while (pos < input.cursor) pos = unicode.nextBoundary(input.text(), pos);
        input.cursor = pos;
    }

    pub fn move(input: *Input, forward: bool) void {
        var boundary: usize = 0;
        while (boundary < input.len) {
            const next = unicode.nextBoundary(input.text(), boundary);
            if ((forward and next > input.cursor) or (!forward and next >= input.cursor)) {
                input.cursor = if (forward) next else boundary;
                return;
            }
            boundary = next;
        }
    }

    pub fn erase(input: *Input, forward: bool) bool {
        const old = input.cursor;
        input.move(forward);
        const begin = @min(old, input.cursor);
        const end = @max(old, input.cursor);
        @memmove(input.data[begin..][0 .. input.len - end], input.data[end..input.len]);
        input.len -= end - begin;
        input.cursor = begin;
        input.snapCursor();
        return end > begin;
    }
};

pub fn matches(track: *const Track, query: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, query, " \t\n\r");
    while (words.next()) |word| if (!Term.init(word).matches(track)) return false;
    return true;
}

test "all search terms can match different fields in any order" {
    const track: Track = .{ .title = "東京 Nights", .artist = "Quartet", .album = "Live", .path = "sets/2025/show.mp3" };
    try std.testing.expect(matches(&track, "  LIVE art  東京 2025 niG "));
    try std.testing.expect(matches(&track, "  "));
    try std.testing.expect(!matches(&track, "quartet daylight"));
}

test "prepare every term of a full search input and match composed text" {
    const track: Track = .{ .title = "live", .artist = "が", .album = "", .path = "" };
    var input: Input = .{};
    const words: [Input.capacity / 2][2]u8 = @splat("L ".*);
    try std.testing.expect(input.insert(std.mem.asBytes(&words)));
    var buffer: Input.TermBuffer = undefined;
    const terms = input.terms(&buffer);
    try std.testing.expectEqual(Input.capacity / 2, terms.len);
    try std.testing.expect(matchesTerms(&track, terms));
    input = .{};
    try std.testing.expect(input.insert("か\u{3099} LIVE"));
    try std.testing.expect(matchesTerms(&track, input.terms(&buffer)));
}

test "insert and delete preserve UTF-8 at the cursor" {
    var input: Input = .{};
    try std.testing.expect(input.insert("東🎵"));
    input.move(false);
    try std.testing.expect(input.insert("京"));
    try std.testing.expect(input.erase(true));
    try std.testing.expectEqualStrings("東京", input.text());
    try std.testing.expect(input.erase(false));
    try std.testing.expectEqualStrings("東", input.text());
    try std.testing.expect(!input.insert("\xff"));
}

test "equivalent visible words match in either spelling" {
    const t = Track{ .path = "", .artist = "山\u{200b}川", .album = "ü", .title = "か\u{3099} u\u{0308}" };
    try std.testing.expect(matches(&t, "山川 が ü"));
    try std.testing.expect(matches(&t, "u\u{0308}"));
    try std.testing.expect(!matches(&t, "山中"));
}
test "cursor movement and deletion follow rendered glyphs" {
    for ([_][]const u8{ "u\u{0308}", "か\u{3099}", "👩🏽‍🎤", "♥\u{fe0e}" }) |glyph| {
        var input: Input = .{};
        try std.testing.expect(input.insert(glyph));
        input.move(false);
        try std.testing.expectEqual(0, input.cursor);
        input.move(true);
        try std.testing.expectEqual(glyph.len, input.cursor);
        try std.testing.expect(input.erase(false));
        try std.testing.expectEqual(0, input.len);
    }
}
