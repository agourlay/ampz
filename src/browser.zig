const std = @import("std");
const search = @import("search.zig");
const Track = @import("track.zig").Track;

pub const Pane = enum {
    artists,
    albums,
    tracks,

    pub fn next(p: Pane, reverse: bool) Pane {
        return switch (p) {
            .artists => if (reverse) .tracks else .albums,
            .albums => if (reverse) .artists else .tracks,
            .tracks => if (reverse) .albums else .artists,
        };
    }
};

fn byName(_: void, a: []const u8, b: []const u8) bool {
    return std.ascii.lessThanIgnoreCase(a, b);
}
pub const TrackRows = struct {
    indices: std.ArrayList(usize) = .empty,
    credit: union(enum) { none, single: []const u8, various } = .none,

    pub fn collect(
        alloc: std.mem.Allocator,
        tracks: []const Track,
        artist: ?[]const u8,
        album: ?[]const u8,
        query: search.Input,
        reuse: std.ArrayList(usize),
        obsolete: ?*const std.atomic.Value(bool),
    ) !TrackRows {
        var rows: TrackRows = .{ .indices = reuse };
        errdefer rows.indices.deinit(alloc);
        rows.indices.clearRetainingCapacity();
        var buffer: search.Input.TermBuffer = undefined;
        const terms = query.terms(&buffer);
        for (tracks, 0..) |*track, i| {
            // The desktop discards partial or completed results after superseding this request.
            if (i % 64 == 0) if (obsolete) |flag| if (flag.load(.acquire)) break;
            if (artist) |a| if (!track.hasArtist(a)) continue;
            if (album) |name| {
                if (!std.mem.eql(u8, name, track.album)) continue;
                switch (rows.credit) {
                    .none => rows.credit = .{ .single = track.artist },
                    .single => |name_on_album| if (!std.mem.eql(u8, name_on_album, track.artist)) {
                        rows.credit = .various;
                    },
                    .various => {},
                }
            }
            if (search.matchesTerms(track, terms)) try rows.indices.append(alloc, i);
        }
        return rows;
    }
};

pub const Status = enum { ready, scanning, filtering, failed };

pub const View = struct {
    alloc: std.mem.Allocator,
    tracks: []const Track,
    artists: std.ArrayList([]const u8) = .empty,
    albums: std.ArrayList([]const u8) = .empty,
    filtered: TrackRows = .{},
    query: search.Input = .{},
    artist: ?[]const u8 = null,
    album: ?[]const u8 = null,
    panes: std.EnumArray(Pane, struct { cursor: usize = 0, scroll: usize = 0 }) = .initFill(.{}),
    pub fn deinit(v: *View) void {
        v.artists.deinit(v.alloc);
        v.albums.deinit(v.alloc);
        v.filtered.indices.deinit(v.alloc);
    }

    pub fn init(alloc: std.mem.Allocator, tracks: []const Track) !View {
        var view: View = .{ .alloc = alloc, .tracks = tracks };
        errdefer view.deinit();
        try view.rebuildNames(.artist);
        try view.rebuildNames(.album);
        try view.filter();
        return view;
    }

    pub fn rebuildNames(v: *View, field: enum { artist, album }) !void {
        const list = switch (field) {
            .artist => &v.artists,
            .album => &v.albums,
        };
        list.clearRetainingCapacity();
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(v.alloc);
        for (v.tracks) |t| {
            if (field == .album) if (v.artist) |a| {
                if (!t.hasArtist(a)) continue;
            };
            const values = if (field == .artist) t.artistNames() else (&t.album)[0..1];
            for (values) |value| {
                const entry = try seen.getOrPut(v.alloc, value);
                if (!entry.found_existing) try list.append(v.alloc, value);
            }
        }
        std.mem.sort([]const u8, list.items, {}, byName);
    }
    pub fn filter(v: *View) !void {
        const reuse = v.filtered.indices;
        v.filtered = .{};
        v.filtered = try TrackRows.collect(v.alloc, v.tracks, v.artist, v.album, v.query, reuse, null);
        v.panes.set(.tracks, .{});
    }
    pub fn total(v: *const View, p: Pane) usize {
        return switch (p) {
            .artists => v.artists.items.len + 1,
            .albums => v.albums.items.len + 1,
            .tracks => v.filtered.indices.items.len,
        };
    }
    pub fn hasEmptySearch(v: *const View, status: Status) bool {
        return status == .ready and v.tracks.len != 0 and v.filtered.indices.items.len == 0 and v.query.len != 0;
    }

    pub fn selectedTrack(v: *const View) ?*const Track {
        const row = v.panes.get(.tracks).cursor;
        if (row >= v.filtered.indices.items.len) return null;
        return &v.tracks[v.filtered.indices.items[row]];
    }

    pub fn reveal(v: *View, p: Pane, visible_rows: usize) void {
        const pane = v.panes.getPtr(p);
        const count = @max(1, visible_rows);
        pane.scroll = std.math.clamp(pane.scroll, (pane.cursor + 1) -| count, pane.cursor);
    }
    pub fn select(v: *View, p: Pane, i: usize) !void {
        v.panes.getPtr(p).cursor = i;
        switch (p) {
            .artists => {
                v.artist = if (i == 0) null else v.artists.items[i - 1];
                v.album = null;
                v.panes.set(.albums, .{});
                try v.rebuildNames(.album);
            },
            .albums => v.album = if (i == 0) null else v.albums.items[i - 1],
            .tracks => {},
        }
    }
};

test "artist selection narrows albums and resets the track selection" {
    const tracks = [_]Track{
        .{ .path = "1.mp3", .artist = "A", .album = "One", .title = "First" },
        .{ .path = "2.mp3", .artist = "A", .album = "Two", .title = "Second" },
        .{ .path = "3.mp3", .artist = "B", .album = "Two", .title = "Third" },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var view: View = .{ .alloc = arena.allocator(), .tracks = &tracks };
    try view.rebuildNames(.artist);
    try view.select(.artists, 2);
    try view.filter();
    try std.testing.expectEqual(@as(usize, 1), view.albums.items.len);
    try std.testing.expectEqualStrings("Two", view.albums.items[0]);
    try std.testing.expectEqualSlices(usize, &.{2}, view.filtered.indices.items);
    try view.select(.artists, 0);
    try view.filter();
    try view.select(.tracks, 2);
    try view.select(.albums, 2);
    try view.filter();
    try std.testing.expectEqualSlices(usize, &.{ 1, 2 }, view.filtered.indices.items);
    try std.testing.expectEqual(@as(usize, 0), view.panes.get(.tracks).cursor);
}

test "album artist columns stay stable when a query narrows mixed credits" {
    const t = std.testing;
    const tracks = [_]Track{
        .{ .title = "First", .artist = "A", .album = "Solo", .path = "1.wav" },
        .{ .title = "Second", .artist = "A", .album = "Shared", .path = "2.wav" },
        .{ .title = "Third", .artist = "A, B", .artists = &.{ "A", "B" }, .album = "Shared", .path = "3.wav" },
    };
    var view: View = .{ .alloc = t.allocator, .tracks = &tracks, .album = "Solo" };
    defer view.deinit();
    try view.filter();
    try t.expectEqualStrings("A", view.filtered.credit.single);
    try t.expect(view.filtered.credit == .single);
    view.album = "Shared";
    try t.expect(view.query.insert("second"));
    try view.filter();
    try t.expectEqualSlices(usize, &.{1}, view.filtered.indices.items);
    try t.expect(view.filtered.credit == .various);
    view.artist = "B";
    try view.filter();
    try t.expectEqual(0, view.filtered.indices.items.len);
    try t.expectEqualStrings("A, B", view.filtered.credit.single);
    try t.expect(view.filtered.credit == .single);
}

test "guest artist filter and search find a duet by either performer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tracks = [_]Track{
        .{ .artist = "Lead, Guest", .artists = &.{ "Lead", "Guest" }, .album = "Duets", .title = "Nightfall", .path = "1.mp3" },
        .{ .artist = "Lead", .album = "Solo", .title = "Morning", .path = "2.mp3" },
    };
    var view: View = .{ .alloc = arena.allocator(), .tracks = &tracks };
    try view.rebuildNames(.artist);
    try std.testing.expectEqual(2, view.artists.items.len);
    try std.testing.expectEqualStrings("Guest", view.artists.items[0]);
    try std.testing.expect(view.query.insert("gue night"));
    try view.select(.artists, 1);
    try view.filter();
    try std.testing.expectEqualStrings("Duets", view.albums.items[0]);
    try std.testing.expectEqualSlices(usize, &.{0}, view.filtered.indices.items);
}
