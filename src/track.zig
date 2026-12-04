const std = @import("std");

pub const Track = struct {
    path: []const u8,
    title: []const u8,
    artist: []const u8,
    album: []const u8,
    artists: []const []const u8 = &.{},
    number: u16 = 0,
    disc: u16 = 0,

    pub fn fromPath(path: []const u8) Track {
        const parent = std.fs.path.dirname(path) orelse "";
        const grandparent = std.fs.path.dirname(parent) orelse "";
        return .{
            .path = path,
            .title = std.fs.path.stem(path),
            .album = if (parent.len > 0) std.fs.path.basename(parent) else "Unknown album",
            .artist = if (grandparent.len > 0) std.fs.path.basename(grandparent) else "Unknown artist",
        };
    }

    pub fn artistNames(t: *const Track) []const []const u8 {
        return if (t.artists.len != 0) t.artists else (&t.artist)[0..1];
    }

    pub fn hasArtist(t: *const Track, artist: []const u8) bool {
        for (t.artistNames()) |name| if (std.mem.eql(u8, name, artist)) return true;
        return false;
    }

    pub fn less(_: void, a: Track, b: Track) bool {
        const artist = std.ascii.orderIgnoreCase(a.artistNames()[0], b.artistNames()[0]);
        if (artist != .eq) return artist == .lt;
        const album = std.ascii.orderIgnoreCase(a.album, b.album);
        if (album != .eq) return album == .lt;
        if (a.disc != b.disc) return a.disc < b.disc;
        if (a.number != b.number) return a.number < b.number;
        const title = std.ascii.orderIgnoreCase(a.title, b.title);
        return if (title == .eq) std.mem.lessThan(u8, a.path, b.path) else title == .lt;
    }

    pub fn setArtists(track: *Track, alloc: std.mem.Allocator, names: *std.ArrayList([]const u8)) !void {
        switch (names.items.len) {
            0 => {},
            1 => {
                track.artist = names.items[0];
                track.artists = &.{};
            },
            else => {
                const credit = try std.mem.join(alloc, ", ", names.items);
                errdefer alloc.free(credit);
                track.artists = try names.toOwnedSlice(alloc);
                track.artist = credit;
            },
        }
    }

    pub fn parseNumber(s: []const u8) u16 {
        return std.fmt.parseInt(u16, std.mem.sliceTo(s, '/'), 10) catch 0;
    }
};

test "artist update keeps the existing credit if taking ownership of the list fails" {
    const t = std.testing;
    var failing = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
    const alloc = failing.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    try names.ensureTotalCapacityPrecise(alloc, 4);
    names.appendSliceAssumeCapacity(&.{ "New", "Guest" });
    // The display credit can be allocated, then shrinking the list fails.
    failing.fail_index = failing.alloc_index + 1;
    var track = Track.fromPath("Original/Album/Track.mp3");
    try t.expectError(error.OutOfMemory, track.setArtists(alloc, &names));
    try t.expectEqualStrings("Original", track.artist);
    try t.expect(track.hasArtist("Original"));
    try t.expectEqual(2, names.items.len);
}
