const std = @import("std");
const X = @import("x11.zig");
const Display = X.Display;
const Track = @import("library.zig").Track;
const Player = @import("player.zig").Player;
const sock = @import("socket.zig");
const logo = @import("logo.zig");
const search = @import("search.zig");
const theme = @import("theme.zig");
const row_h = 31;
const header_h = 53;
const Rect = struct {
    x: usize,
    y: usize,
    w: usize,
    h: usize,

    fn outline(r: Rect, d: *Display) !void {
        try d.rect(r.x, r.y, r.w, 1, theme.focus_outline);
        try d.rect(r.x, r.y + r.h - 1, r.w, 1, theme.focus_outline);
        try d.rect(r.x, r.y, 1, r.h, theme.focus_outline);
        try d.rect(r.x + r.w - 1, r.y, 1, r.h, theme.focus_outline);
    }

    fn hit(r: Rect, x: usize, y: usize, padding: usize) bool {
        return x >= r.x -| padding and x < r.x + r.w + padding and
            y >= r.y -| padding and y < r.y + r.h + padding;
    }
};
const previous_button: Rect = .{ .x = 22, .y = 34, .w = 16, .h = 14 };
const play_button: Rect = .{ .x = 51, .y = 19, .w = 44, .h = 44 };
const next_button: Rect = .{ .x = 108, .y = 34, .w = 16, .h = 14 };

fn scalePosition(position: usize, from: usize, to: usize) usize {
    // Round to the nearest pixel when drawing and the nearest value when clicking.
    return @intCast((std.math.mulWide(usize, position, to) + from / 2) / from);
}

const Slider = struct {
    rail: Rect,
    hit_area: Rect,

    fn xAt(s: Slider, value: usize, maximum: usize) usize {
        return s.rail.x + scalePosition(value, maximum, s.rail.w - 1);
    }

    fn valueAt(s: Slider, x: usize, y: usize, maximum: usize) ?usize {
        if (!s.hit_area.hit(x, y, 0)) return null;
        return s.dragValue(x, maximum);
    }

    fn dragValue(s: Slider, x: usize, maximum: usize) usize {
        const span = s.rail.w - 1;
        return scalePosition(@min(x -| s.rail.x, span), span, maximum);
    }

    fn seekTarget(s: Slider, x: usize, length: usize) usize {
        return @min(s.dragValue(x, length), length - 1);
    }
};

test "progress and seek scale at full sample precision" {
    const samples = 4 * 60 * 44100;
    try std.testing.expectEqual(463, scalePosition(samples * 3 / 4, samples, 617));
    try std.testing.expectEqual(10566846, scalePosition(616, 617, samples));
    try std.testing.expectEqual(samples, scalePosition(617, 617, samples));
    try std.testing.expectEqual(617, scalePosition(std.math.maxInt(usize), std.math.maxInt(usize), 617));
}

test "transport buttons accept clicks near their glyphs" {
    for ([_]Rect{ previous_button, play_button, next_button }) |button| {
        const x = button.x + button.w / 2;
        try std.testing.expect(button.hit(x, button.y + button.h / 2, 4));
        try std.testing.expect(!button.hit(x, 2, 6));
        try std.testing.expect(!button.hit(x, 80, 6));
    }
}

const Pane = enum {
    artists,
    albums,
    tracks,

    fn next(p: Pane, reverse: bool) Pane {
        return switch (p) {
            .artists => if (reverse) .tracks else .albums,
            .albums => if (reverse) .artists else .tracks,
            .tracks => if (reverse) .albums else .artists,
        };
    }
};
const Layout = struct {
    w: usize,
    h: usize,
    side: usize,
    split: usize,
    bottom: usize,
    fn make(d: *const Display) Layout {
        const w: usize = @max(560, d.width);
        const h: usize = @max(420, d.height);
        return .{ .w = w, .h = h, .side = @min(244, w / 4), .split = header_h + (h - header_h - 84) / 2, .bottom = h - 84 };
    }
    fn start(l: Layout, p: Pane) usize {
        return switch (p) {
            .artists => header_h + 39,
            .albums => l.split + 39,
            .tracks => header_h + 68,
        };
    }
    fn searchBox(l: Layout) Rect {
        return .{ .x = 125, .y = 10, .w = @min(440, l.w - 235), .h = 33 };
    }
    fn progressBar(l: Layout) Slider {
        const left = 151;
        const rail: Rect = .{ .x = left, .y = l.bottom + 50, .w = l.w - 132 - left + 1, .h = 3 };
        return .{ .rail = rail, .hit_area = .{ .x = rail.x, .y = rail.y - 12, .w = rail.w, .h = 27 } };
    }
    fn volumeSlider(l: Layout) Slider {
        const rail: Rect = .{ .x = l.w - 99, .y = l.bottom + 49, .w = 78, .h = 3 };
        return .{ .rail = rail, .hit_area = .{ .x = rail.x - 9, .y = rail.y - 12, .w = rail.w + 17, .h = 27 } };
    }
    fn clearSearchButton(l: Layout, pitch: usize) Rect {
        return .{ .x = l.side + 18, .y = l.start(.tracks) + 71, .w = "Clear search".len * pitch + 24, .h = 32 };
    }
    fn paneBounds(l: Layout, pane: Pane) Rect {
        return switch (pane) {
            .artists => .{ .x = 0, .y = header_h, .w = l.side, .h = l.split - header_h },
            .albums => .{ .x = 0, .y = l.split, .w = l.side, .h = l.bottom - l.split },
            .tracks => .{ .x = l.side, .y = header_h, .w = l.w - l.side, .h = l.bottom - header_h },
        };
    }
    fn rows(l: Layout, p: Pane) usize {
        return ((if (p == .artists) l.split else l.bottom) - l.start(p)) / row_h;
    }
};
test "slider endpoints and click targets follow the window size" {
    const t = std.testing;
    var display: Display = undefined;
    for ([_][2]u16{ .{ 560, 420 }, .{ 900, 600 }, .{ 1280, 800 } }) |size| {
        display.width = size[0];
        display.height = size[1];
        const layout = Layout.make(&display);
        const progress = layout.progressBar();
        const volume = layout.volumeSlider();
        for ([_]Slider{ progress, volume }, [_]usize{ 10_584_000, 100 }) |slider, maximum| {
            const first = slider.rail.x;
            const last = first + slider.rail.w - 1;
            const y = slider.rail.y;
            try t.expectEqual(first, slider.xAt(0, maximum));
            try t.expectEqual(last, slider.xAt(maximum, maximum));
            try t.expectEqual(0, slider.valueAt(first, y, maximum).?);
            try t.expectEqual(maximum, slider.valueAt(last, y, maximum).?);
            for (first..last + 1) |x| {
                const value = slider.valueAt(x, y, maximum).?;
                try t.expectEqual(x, slider.xAt(value, maximum));
            }
            try t.expect(slider.valueAt(first, slider.hit_area.y - 1, maximum) == null);
            try t.expect(slider.valueAt(last, slider.hit_area.y + slider.hit_area.h, maximum) == null);
        }
        try t.expect(progress.valueAt(progress.rail.x - 1, progress.rail.y, 100) == null);
        try t.expect(progress.valueAt(progress.rail.x + progress.rail.w, progress.rail.y, 100) == null);
        // The volume thumb extends beyond the rail at either end.
        try t.expectEqual(0, volume.valueAt(volume.rail.x - 5, volume.rail.y, 100).?);
        try t.expectEqual(100, volume.valueAt(volume.rail.x + volume.rail.w + 3, volume.rail.y, 100).?);
    }
}

test "slider drags preview a seek until release and apply volume immediately" {
    const t = std.testing;
    var display: Display = .{ .fd = -1, .base = 1, .window = 2, .gc = 3, .pixmap = 4, .depth = 24, .font_normal = 5, .font_bold = 6 };
    var player: Player = .{ .alloc = t.allocator, .io = t.io, .dir = .cwd(), .settings = .{ .path = "" }, .seeking = .{ .rate = 100, .length = 1000 }, .position = 200 };
    var app: App = .{ .display = &display, .v = .{ .alloc = t.allocator, .tracks = &.{} }, .folder = "", .p = &player };
    const l = Layout.make(&display);
    const seek = l.progressBar();
    try app.click(1, seek.xAt(1000, 1000), seek.rail.y - 10, 0);
    try t.expectEqual(999, app.drag.seek);
    app.dragPointer(@bitCast(@as(i16, -12)), false);
    try t.expectEqual(0, app.drag.seek);
    try t.expectEqual(200, player.position);
    app.dragPointer(@intCast(l.w + 20), false);
    const preview = app.drag.seek;
    try t.expectEqual(999, preview);
    app.dragPointer(@intCast(l.w + 20), true);
    try t.expectEqual(preview, player.position);
    try t.expect(app.drag == .none);
    const volume = l.volumeSlider();
    try app.click(1, volume.rail.x, volume.rail.y + 12, 0);
    try t.expectEqual(0, player.volume);
    app.dragPointer(@intCast(volume.xAt(50, 100)), false);
    try t.expectEqual(volume.dragValue(volume.xAt(50, 100), 100), player.volume);
    app.dragPointer(@intCast(l.w + 20), true);
    try t.expectEqual(100, player.volume);
    app.dragPointer(0, false);
    try t.expectEqual(100, player.volume);
}

test "a seek drag holds the finished track while a volume drag allows normal completion" {
    const t = std.testing;
    const sound = try @import("test_socket.zig").pair();
    defer sock.close(sound[1]);
    var player: Player = .{ .alloc = t.allocator, .io = t.io, .dir = .cwd(), .settings = .{ .path = "" }, .track = 0, .stream = .{ .fd = sound[0], .channel = 1, .credit = 0, .finished = true } };
    defer player.stop();
    const tracks = [_]Track{.{ .path = "a.wav", .artist = "A", .album = "One", .title = "First" }};
    var app: App = .{ .display = undefined, .v = .{ .alloc = t.allocator, .tracks = &tracks }, .p = &player, .folder = "", .drag = .{ .seek = 100 } };
    defer app.v.deinit();
    try app.v.filter();
    app.advanceIfFinished();
    try t.expectEqual(@as(?usize, 0), player.track);
    try t.expect(player.stream.?.finished);
    app.drag = .volume;
    app.advanceIfFinished();
    try t.expectEqual(null, player.track);
}

test "unmapping cancels the slider gesture without committing a seek" {
    const t = std.testing;
    var display: Display = .{ .fd = -1, .base = 1, .window = 2, .gc = 3, .pixmap = 4, .depth = 24, .font_normal = 5, .font_bold = 6 };
    defer display.pending.deinit(t.allocator);
    var player: Player = .{ .alloc = t.allocator, .io = t.io, .dir = .cwd(), .settings = .{ .path = "" }, .seeking = .{ .rate = 100, .length = 1000 }, .position = 200 };
    var app: App = .{ .display = &display, .v = .{ .alloc = t.allocator, .tracks = &.{} }, .folder = "", .p = &player };
    const layout = Layout.make(&display);
    var unmap: [32]u8 = @splat(0);
    unmap[0] = 18;
    std.mem.writeInt(u32, unmap[4..8], display.window, .little);
    std.mem.writeInt(u32, unmap[8..12], display.window, .little);
    for ([_]Slider{ layout.progressBar(), layout.volumeSlider() }) |slider| {
        try app.click(1, slider.rail.x, slider.rail.y, 0);
        app.dragPointer(@intCast(slider.xAt(50, 100)), false);
        const volume = player.volume;
        app.dirty = false;
        try display.pending.append(t.allocator, .{ .header = unmap });
        try t.expect(try app.event());
        try t.expect(app.drag == .none and !app.drag_dirty and app.dirty);
        app.dragPointer(0, true);
        try t.expectEqual(200, player.position);
        try t.expectEqual(volume, player.volume);
    }
}

test "a drag survives while viewable and held, and recovers when its grab is lost" {
    const t = std.testing;
    const fds = try @import("test_socket.zig").pair();
    defer sock.close(fds[0]);
    defer sock.close(fds[1]);
    var display: Display = .{ .fd = fds[0], .base = 1, .window = 2, .gc = 3, .pixmap = 4, .depth = 24, .font_normal = 5, .font_bold = 6, .sequence = 65534 };
    var player: Player = .{ .alloc = t.allocator, .io = t.io, .dir = .cwd(), .settings = .{ .path = "" }, .position = 200 };
    var app: App = .{ .display = &display, .v = .{ .alloc = t.allocator, .tracks = &.{} }, .folder = "", .p = &player };
    try t.expectEqual(-1, try app.dragPollTimeout());
    for ([_]u8{ 2, 1, 2 }, [_]u16{ 256, 256, 0 }) |map_state, buttons| {
        app.drag = .{ .seek = 100 };
        app.next_drag_check_ms = 0;
        try t.expectEqual(-1, try app.dragPollTimeout());
        var requests: [16]u8 = undefined;
        try sock.read(fds[1], &requests);
        try t.expectEqual(3, requests[0]);
        try t.expectEqual(38, requests[8]);
        try t.expectEqual(display.window, X.u32at(&requests, 4));
        try t.expectEqual(display.window, X.u32at(&requests, 12));
        const seq = app.drag_check.?;
        var attrs: [44]u8 = @splat(0);
        attrs[0] = 1;
        std.mem.writeInt(u16, attrs[2..4], seq -% 1, .little);
        std.mem.writeInt(u32, attrs[4..8], 3, .little);
        attrs[26] = map_state;
        var pointer: [32]u8 = @splat(0);
        pointer[0] = 1;
        std.mem.writeInt(u16, pointer[2..4], seq, .little);
        std.mem.writeInt(u16, pointer[24..26], buttons, .little);
        try sock.write(fds[1], &attrs);
        try sock.write(fds[1], &pointer);
        try t.expect(try app.event());
        try t.expect(try app.event());
        try t.expect(app.drag_check == null);
        try t.expectEqual(map_state == 2 and buttons != 0, app.drag == .seek);
        try t.expectEqual(200, player.position);
    }
}

fn waitForTestFilter(app: *App) !void {
    var fds = [_]sock.linux.pollfd{.{ .fd = app.filter_job.?.fd, .events = sock.linux.POLL.IN }};
    try std.testing.expectEqual(1, sock.linux.poll(&fds, 1, 5000));
    try std.testing.expect(fds[0].revents & sock.linux.POLL.IN != 0);
}

fn finishTestFilters(app: *App) !void {
    while (app.filter_job != null) {
        try waitForTestFilter(app);
        app.filterReady();
    }
    try std.testing.expect(!app.filter_failed);
}

test "scrolling the focused track list keeps the keyboard cursor visible" {
    const t = std.testing;
    const tracks: [12]Track = @splat(.{ .path = "a.wav", .artist = "A", .album = "One", .title = "First" });
    var display: Display = .{ .fd = -1, .base = 1, .window = 2, .gc = 3, .pixmap = 4, .depth = 24, .font_normal = 5, .font_bold = 6, .width = 560, .height = 420 };
    var player: Player = .{ .alloc = t.allocator, .io = t.io, .dir = .cwd(), .settings = .{ .path = "" }, .track = 0 };
    var app: App = .{ .display = &display, .v = .{ .alloc = t.allocator, .tracks = &tracks }, .p = &player, .folder = "" };
    defer app.v.deinit();
    try app.v.filter();
    const layout = Layout.make(&display);
    const pane = app.v.panes.getPtr(.tracks);
    try t.expect(try app.key('/', 0, 0));
    try t.expect(try app.key('F', 0, 0));
    defer app.stopFilter();
    try finishTestFilters(&app);
    try app.click(5, layout.side + 20, layout.start(.tracks), 0);
    try t.expect(pane.cursor < pane.scroll);
    const volume = layout.volumeSlider();
    try app.click(1, volume.rail.x, volume.rail.y, 0);
    app.dragPointer(@intCast(volume.rail.x), true);
    try t.expect(!app.searching and app.pane == .tracks);
    try t.expectEqualStrings("F", app.v.query.text());
    try t.expectEqual(0, pane.cursor);
    try t.expectEqual(0, pane.scroll);
    try app.click(5, layout.side + 20, layout.start(.tracks), 0);
    try t.expectEqual(3, pane.scroll);
    try t.expectEqual(pane.scroll, pane.cursor);
    try app.click(1, layout.side + 20, layout.start(.tracks) + row_h * (layout.rows(.tracks) - 1), 0);
    try app.click(4, layout.side + 20, layout.start(.tracks), 0);
    try t.expectEqual(0, pane.scroll);
    try t.expectEqual(layout.rows(.tracks) - 1, pane.cursor);
    try t.expectEqual(@as(?usize, 0), player.track);
}

fn byName(_: void, a: []const u8, b: []const u8) bool {
    return std.ascii.lessThanIgnoreCase(a, b);
}
const TrackRows = struct {
    indices: std.ArrayList(usize) = .empty,
    album_artist: ?[]const u8 = null,
    mixed_artists: bool = false,

    fn collect(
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
                if (rows.album_artist) |credit| {
                    if (!std.mem.eql(u8, credit, track.artist)) rows.mixed_artists = true;
                } else rows.album_artist = track.artist;
            }
            if (search.matchesTerms(track, terms)) try rows.indices.append(alloc, i);
        }
        return rows;
    }
};

const View = struct {
    alloc: std.mem.Allocator,
    tracks: []const Track,
    artists: std.ArrayList([]const u8) = .empty,
    albums: std.ArrayList([]const u8) = .empty,
    filtered: TrackRows = .{},
    query: search.Input = .{},
    artist: ?[]const u8 = null,
    album: ?[]const u8 = null,
    panes: std.EnumArray(Pane, struct { cursor: usize = 0, scroll: usize = 0 }) = .initFill(.{}),
    fn deinit(v: *View) void {
        v.artists.deinit(v.alloc);
        v.albums.deinit(v.alloc);
        v.filtered.indices.deinit(v.alloc);
    }

    fn load(alloc: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, stopping: *const std.atomic.Value(bool)) !View {
        const tracks = try @import("library.zig").scanWhile(arena, alloc, io, dir, stopping);
        var view: View = .{ .alloc = alloc, .tracks = tracks };
        errdefer view.deinit();
        try view.names("artist", &view.artists);
        try view.names("album", &view.albums);
        try view.filter();
        return view;
    }

    fn names(v: *View, comptime field: []const u8, list: *std.ArrayList([]const u8)) !void {
        list.clearRetainingCapacity();
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(v.alloc);
        for (v.tracks) |t| {
            if (comptime std.mem.eql(u8, field, "album")) if (v.artist) |a| {
                if (!t.hasArtist(a)) continue;
            };
            const values = if (comptime std.mem.eql(u8, field, "artist")) t.artistNames() else (&t.album)[0..1];
            for (values) |value| {
                const entry = try seen.getOrPut(v.alloc, value);
                if (!entry.found_existing) try list.append(v.alloc, value);
            }
        }
        std.mem.sort([]const u8, list.items, {}, byName);
    }
    fn filter(v: *View) !void {
        const reuse = v.filtered.indices;
        v.filtered = .{};
        v.filtered = try TrackRows.collect(v.alloc, v.tracks, v.artist, v.album, v.query, reuse, null);
        v.panes.set(.tracks, .{});
    }
    fn total(v: *const View, p: Pane) usize {
        return switch (p) {
            .artists => v.artists.items.len + 1,
            .albums => v.albums.items.len + 1,
            .tracks => v.filtered.indices.items.len,
        };
    }
    fn reveal(v: *View, l: Layout, p: Pane) void {
        const pane = v.panes.getPtr(p);
        const count = @max(1, l.rows(p));
        pane.scroll = std.math.clamp(pane.scroll, (pane.cursor + 1) -| count, pane.cursor);
    }
    fn select(v: *View, p: Pane, i: usize) !void {
        v.panes.getPtr(p).cursor = i;
        switch (p) {
            .artists => {
                v.artist = if (i == 0) null else v.artists.items[i - 1];
                v.album = null;
                v.panes.set(.albums, .{});
                try v.names("album", &v.albums);
            },
            .albums => v.album = if (i == 0) null else v.albums.items[i - 1],
            .tracks => {},
        }
    }
};

const App = struct {
    const FilterJob = @import("job.zig").Job(TrackRows.collect);
    const TrackAction = union(enum) { activate, play, previous, next, toggle, move: isize };

    display: *Display,
    v: View,
    p: *Player,
    folder: []const u8,
    pane: Pane = .tracks,
    searching: bool = false,
    paste: enum { idle, selection, property } = .idle,
    accept_paste: bool = false,
    last_click: ?usize = null,
    last_time: u32 = 0,
    title_track: ?usize = null,
    message: []const u8 = "",
    dirty: bool = true,
    scanning: bool = false,
    filter_job: ?FilterJob = null,
    filter_obsolete: std.atomic.Value(bool) = .init(false),
    pending_actions: std.ArrayList(TrackAction) = .empty,
    filter_failed: bool = false,
    drag: union(enum) { none, volume, seek: usize } = .none,
    drag_dirty: bool = false,
    drag_check: ?u16 = null, // Sequence of QueryPointer, immediately after GetWindowAttributes.
    next_drag_check_ms: i64 = 0,

    fn focusPane(a: *App, pane: Pane) void {
        a.searching = false;
        a.accept_paste = false;
        a.last_click = null;
        a.pane = pane;
        a.v.reveal(Layout.make(a.display), pane);
        a.dirty = true;
    }

    fn play(a: *App, row: usize) void {
        if (row >= a.v.filtered.indices.items.len) return;
        if (a.drag == .seek) a.drag = .none;
        const id = a.v.filtered.indices.items[row];
        a.v.panes.getPtr(.tracks).cursor = row;
        a.v.reveal(Layout.make(a.display), .tracks);
        a.message = "";
        a.p.play(id, a.v.tracks[id].path) catch |err| a.failed(err);
        a.dirty = true;
    }
    fn failed(a: *App, err: anyerror) void {
        if (a.drag == .seek) a.drag = .none;
        a.p.stop();
        a.message = switch (err) {
            error.ConnectionFailed, error.SocketUnavailable => "Cannot reach the sound server",
            error.SoundRequestRejected => "Sound server refused playback",
            error.NoLayerIIIFrames => "No supported MP3 frames in this file",
            error.UnsupportedFlacChannelMask => "Unsupported FLAC speaker assignment",
            error.InvalidFlac => "Invalid or incomplete FLAC file",
            error.UnsupportedFlacFormat => "Unsupported FLAC format (requires 16- or 24-bit mono or stereo)",
            error.InvalidWav => "Invalid or incomplete WAV file",
            error.UnsupportedWavFormat => "WAV playback requires 16- or 24-bit mono or stereo PCM",
            error.FileNotFound => "Track file is missing",
            else => @errorName(err),
        };
        a.dirty = true;
    }
    fn step(a: *App, forward: bool) void {
        if (a.v.filtered.indices.items.len == 0) return;
        const id = a.p.track orelse {
            a.play(a.v.panes.get(.tracks).cursor);
            return;
        };
        const row = std.mem.findScalar(usize, a.v.filtered.indices.items, id) orelse {
            a.play(a.v.panes.get(.tracks).cursor);
            return;
        };
        if (forward) {
            if (row + 1 < a.v.filtered.indices.items.len) a.play(row + 1) else a.p.stopPlayback() catch |err| a.failed(err);
        } else a.play(row -| 1);
        a.dirty = true;
    }
    fn advanceIfFinished(a: *App) void {
        const stream = if (a.p.stream) |*s| s else return;
        if (!stream.finished or a.p.paused or a.drag == .seek or a.filter_job != null) return;
        if (a.v.filtered.indices.items.len == 0) a.p.stop() else a.step(true);
        a.dirty = true;
    }
    fn toggle(a: *App) void {
        if (a.p.track == null) a.play(a.v.panes.get(.tracks).cursor) else a.p.toggle() catch |err| a.failed(err);
        a.dirty = true;
    }
    fn seek(a: *App, target: usize) void {
        a.p.seek(target) catch |err| a.failed(err);
        a.dirty = true;
    }
    fn sidebar(a: *App, l: Layout, pane: Pane) !void {
        const d = a.display;
        const v = &a.v;
        const artist = pane == .artists;
        const top = if (artist) header_h else l.split;
        const list = if (artist) v.artists.items else v.albums.items;
        const choice = if (artist) v.artist else v.album;
        try d.label(18, top + 25, l.side - 30, theme.text, .bold, if (artist) "Artists" else "Albums");
        const first = v.panes.get(pane).scroll;
        for (0..l.rows(pane)) |r| {
            const i = first + r;
            if (i > list.len) break;
            const y = l.start(pane) + r * row_h;
            const s = if (i == 0) (if (artist) "All artists" else "All albums") else list[i - 1];
            const selected = if (choice) |val| i != 0 and std.mem.eql(u8, val, s) else i == 0;
            if (selected) {
                try d.rect(8, y, l.side - 16, row_h - 2, theme.filter_selection);
                try d.rect(8, y, 3, row_h - 2, theme.filter_marker);
            }
            if (!a.searching and a.pane == pane and i == v.panes.get(pane).cursor) {
                const cursor: Rect = .{ .x = 8, .y = y, .w = l.side - 16, .h = row_h - 2 };
                try cursor.outline(d);
            }
            try d.label(20, y + 19, l.side - 36, if (selected) theme.text else theme.muted, .normal, s);
        }
    }
    fn drawSearch(a: *App, box: Rect) !void {
        const d = a.display;
        const input = &a.v.query;
        try d.rect(box.x, box.y, box.w, box.h, if (a.searching) theme.accent else theme.slider_rail);
        try d.rect(box.x + 1, box.y + 1, box.w - 2, box.h - 2, theme.canvas);
        const x = box.x + 10;
        const width = box.w - 36;
        if (input.len == 0) {
            try d.label(x + 3, 31, width, theme.muted, .normal, "Search tracks (Ctrl+F)");
        } else {
            try d.label(box.x + box.w - 17, 31, 12, theme.muted, .normal, "x");
        }
        const view = X.inputViewport(input.text(), input.cursor, width, d.normal_pitch);
        try d.label(x, 31, width, theme.text, .normal, input.text()[view.start..view.end]);
        if (a.searching) try d.rect(x + view.caret, 18, 1, 16, theme.accent);
    }
    fn requestFilter(a: *App) void {
        a.filter_failed = false;
        a.last_click = null;
        a.pending_actions.clearRetainingCapacity();
        a.v.panes.set(.tracks, .{});
        a.dirty = true;
        if (a.filter_job != null) {
            a.filter_obsolete.store(true, .release);
        } else if (a.v.tracks.len != 0) a.startFilter();
    }

    fn startFilter(a: *App) void {
        const v = &a.v;
        a.filter_obsolete.store(false, .release);
        a.filter_job = FilterJob.start(a.p.io, .{
            v.alloc, v.tracks, v.artist, v.album, v.query, v.filtered.indices, &a.filter_obsolete,
        }) catch |err| {
            v.filtered.indices.clearRetainingCapacity();
            v.filtered.album_artist = null;
            v.filtered.mixed_artists = false;
            return a.filterFailed(err);
        };
        v.filtered = .{}; // The worker now owns the reusable row buffer.
    }

    fn moveCursor(a: *App, pane: Pane, delta: isize) void {
        const cursor = &a.v.panes.getPtr(pane).cursor;
        cursor.* = if (delta < 0) cursor.* -| @abs(delta) else @min(a.v.total(pane) -| 1, cursor.* +| @abs(delta));
        a.v.reveal(Layout.make(a.display), pane);
        a.last_click = null;
    }

    fn trackAction(a: *App, action: TrackAction) !void {
        // Pausing the current track is independent of the result set unless
        // an earlier command is still waiting to change the playing track.
        if (a.filter_job != null and !(action == .toggle and a.p.track != null and a.pending_actions.items.len == 0)) {
            try a.pending_actions.append(a.v.alloc, action);
        } else a.applyTrackAction(action);
    }

    fn applyTrackAction(a: *App, action: TrackAction) void {
        switch (action) {
            .activate => if (a.v.filtered.indices.items.len != 0) {
                if (a.searching) a.focusPane(.tracks);
                a.play(a.v.panes.get(.tracks).cursor);
            },
            .play => a.play(a.v.panes.get(.tracks).cursor),
            .previous, .next => a.step(action == .next),
            .toggle => a.toggle(),
            .move => |delta| a.moveCursor(.tracks, delta),
        }
    }

    fn filterFailed(a: *App, err: anyerror) void {
        std.log.err("cannot filter library ({s})", .{@errorName(err)});
        a.pending_actions.clearRetainingCapacity();
        a.filter_failed = true;
        a.dirty = true;
    }

    fn filterReady(a: *App) void {
        const result = a.filter_job.?.finish(a.p.io, false);
        a.filter_job = null;
        a.v.filtered = result catch |err| {
            if (a.filter_obsolete.load(.acquire)) return a.startFilter();
            return a.filterFailed(err);
        };
        if (a.filter_obsolete.load(.acquire)) return a.startFilter();
        a.dirty = true;
        for (a.pending_actions.items) |action| a.applyTrackAction(action);
        a.pending_actions.clearRetainingCapacity();
    }

    fn stopFilter(a: *App) void {
        a.pending_actions.deinit(a.v.alloc);
        a.pending_actions = .empty;
        if (a.filter_job) |*job| {
            a.filter_obsolete.store(true, .release);
            if (job.finish(a.p.io, true)) |result| {
                var indices = result.indices;
                indices.deinit(a.v.alloc);
            } else |_| {}
            a.filter_job = null;
        }
    }

    fn pick(a: *App, pane: Pane, row: usize) !void {
        try a.v.select(pane, row);
        if (pane != .tracks) a.requestFilter();
    }

    fn drawTracks(a: *App, l: Layout, count: []const u8) !void {
        const d = a.display;
        const v = &a.v;
        const left = l.side + 18;
        const right = l.w - 18;
        const title_x = left + 14;
        const width = right - title_x;
        const album_view = v.album != null;
        const artist_x = if (!album_view) title_x + width * 47 / 100 else if (v.filtered.mixed_artists) title_x + width * 69 / 100 else right;
        const album_x = if (album_view) right else title_x + width * 73 / 100;
        const count_width = count.len * d.normal_pitch;
        const header_right = if (album_view) right - count_width - 12 else right;
        try d.label(left, header_h + 27, header_right - left, theme.text, .bold, v.album orelse v.artist orelse "All tracks");
        if (album_view) {
            try d.label(right - count_width, header_h + 27, count_width, theme.muted, .normal, count);
            const credit = if (v.filtered.mixed_artists) v.artist orelse "Various artists" else v.filtered.album_artist orelse "";
            try d.label(left, header_h + 54, artist_x - left - 12, theme.muted, .normal, credit);
        } else {
            try d.label(title_x, header_h + 54, artist_x - title_x, theme.muted, .normal, "Title");
            try d.label(album_x, header_h + 54, right - album_x, theme.muted, .normal, "Album");
        }
        if (artist_x < album_x) try d.label(artist_x, header_h + 54, album_x - artist_x, theme.muted, .normal, "Artist");
        try d.rect(left, l.start(.tracks) - 1, right - left, 1, theme.divider);
        for (0..l.rows(.tracks)) |r| {
            const row = v.panes.get(.tracks).scroll + r;
            if (row >= v.filtered.indices.items.len) break;
            const idx = v.filtered.indices.items[row];
            const t = v.tracks[idx];
            const y = l.start(.tracks) + r * row_h;
            const selected = row == v.panes.get(.tracks).cursor;
            const current = a.p.track == idx;
            if (current or selected) {
                const bounds: Rect = .{ .x = l.side + 5, .y = y + 1, .w = l.w - l.side - 10, .h = row_h - 2 };
                try d.rect(bounds.x, bounds.y, bounds.w, bounds.h, if (current) theme.current_track else theme.track_selection);
                if (selected and !a.searching and a.pane == .tracks) try bounds.outline(d);
            } else try d.rect(left, y + row_h - 1, right - left, 1, theme.row_rule);
            if (current) {
                try d.rect(left - 1, y + 8, 3, 15, theme.accent);
                if (a.p.paused) try d.rect(left - 1, y + 14, 3, 3, theme.current_track);
            }
            const title_right = if (artist_x == right) right else artist_x - 12;
            try d.label(title_x, y + 20, title_right - title_x, theme.text, .normal, t.title);
            if (artist_x < album_x) try d.label(artist_x, y + 20, album_x - artist_x - 12, theme.muted, .normal, t.artist);
            if (!album_view) try d.label(album_x, y + 20, right - album_x, theme.muted, .normal, t.album);
        }
        if (v.filtered.indices.items.len != 0) return;
        const y = l.start(.tracks) + 32;
        if (!a.hasEmptySearch()) {
            const message = if (a.scanning) "Scanning music folder…" else if (a.filter_job != null) "Filtering tracks…" else if (a.filter_failed) "Could not filter tracks." else if (v.tracks.len == 0) "No MP3, WAV, or FLAC files in this folder." else "No tracks match the current filters.";
            try d.label(left, y, right - left, theme.muted, .normal, message);
            return;
        }
        var buf: [search.Input.capacity + 32]u8 = undefined;
        const message = try std.fmt.bufPrint(&buf, "No matches for “{s}”", .{v.query.text()});
        try d.label(left, y, right - left, theme.text, .bold, message);
        const scope = if (album_view) "Album: " else if (v.artist != null) "Artist: " else "";
        const scope_width = scope.len * d.normal_pitch;
        try d.label(left, y + 22, scope_width, theme.muted, .normal, scope);
        try d.label(left + scope_width, y + 22, right - left - scope_width, theme.muted, .normal, v.album orelse v.artist orelse "All tracks");
        const button = l.clearSearchButton(d.normal_pitch);
        try d.rect(button.x, button.y, button.w, button.h, theme.filter_selection);
        try d.label(button.x + 12, button.y + 20, button.w - 24, theme.text, .normal, "Clear search");
    }

    fn hasEmptySearch(a: *const App) bool {
        return !a.scanning and !a.filter_failed and a.filter_job == null and a.v.tracks.len != 0 and a.v.filtered.indices.items.len == 0 and a.v.query.len != 0;
    }

    fn clearSearch(a: *App) void {
        a.v.query = .{};
        a.accept_paste = false;
        a.requestFilter();
    }

    fn draw(a: *App) !void {
        const l = Layout.make(a.display);
        const d = a.display;
        const v = &a.v;
        if (a.title_track != a.p.track) {
            try d.setTitle(if (a.p.track) |id| v.tracks[id].title else null);
            a.title_track = a.p.track;
        }
        var buf: [160]u8 = undefined;
        try d.rect(0, 0, l.w, l.h, theme.canvas);
        try d.rect(0, 0, l.w, header_h, theme.chrome);
        for (0..logo.size) |row| {
            var col: usize = 0;
            while (col < logo.size) {
                const start = col;
                const color = logo.headerColor(col, row);
                col += 1;
                while (col < logo.size and logo.headerColor(col, row) == color) col += 1;
                if (color != theme.chrome) try d.rect(16 + start, (header_h - logo.size) / 2 + row, col - start, 1, color);
            }
        }
        try d.label(59, 32, 90, theme.text, .bold, "ampz");
        try a.drawSearch(l.searchBox());
        const total = v.filtered.indices.items.len;
        const count = if (a.filter_job != null) "" else try std.fmt.bufPrint(&buf, "{d} {s}", .{ total, if (total == 1) "track" else "tracks" });
        const count_w = count.len * d.normal_pitch;
        if (v.album == null) try d.label(l.w - 20 - count_w, 32, count_w, theme.muted, .normal, count);
        const folder_x = l.searchBox().x + l.searchBox().w + 16;
        const folder_right = if (v.album != null) l.w - 20 else l.w - 32 - count_w;
        const folder_w = folder_right -| folder_x;
        if (folder_w >= 60) try d.label(folder_x, 32, folder_w, theme.muted, .normal, a.folder);
        try d.rect(0, header_h, l.side, l.bottom - header_h, theme.sidebar);
        try d.rect(l.side - 1, header_h, 1, l.bottom - header_h, theme.divider);
        try d.rect(0, l.split, l.side, 1, theme.divider);
        try a.sidebar(l, .artists);
        try a.sidebar(l, .albums);
        try a.drawTracks(l, count);
        if (!a.searching and (a.pane != .tracks or total == 0)) try l.paneBounds(a.pane).outline(d);
        const y = l.bottom;
        try d.rect(0, y, l.w, 84, theme.chrome);
        try d.glyph(.left, previous_button.x + 4, y + previous_button.y, 12, previous_button.h, theme.text, theme.chrome);
        try d.glyph(.capsule, previous_button.x, y + previous_button.y, 3, previous_button.h, theme.text, theme.chrome);
        try d.glyph(.capsule, play_button.x, y + play_button.y, play_button.w, play_button.h, theme.accent, theme.chrome);
        if (a.p.track != null and !a.p.paused) {
            try d.glyph(.capsule, play_button.x + 16, y + play_button.y + 14, 4, 16, theme.chrome, theme.accent);
            try d.glyph(.capsule, play_button.x + 24, y + play_button.y + 14, 4, 16, theme.chrome, theme.accent);
        } else try d.glyph(.right, play_button.x + 18, y + play_button.y + 13, 13, 18, theme.chrome, theme.accent);
        try d.glyph(.right, next_button.x, y + next_button.y, 12, next_button.h, theme.text, theme.chrome);
        try d.glyph(.capsule, next_button.x + 13, y + next_button.y, 3, next_button.h, theme.text, theme.chrome);
        const track = if (a.p.track) |id| &v.tracks[id] else if (v.filtered.indices.items.len != 0) &v.tracks[v.filtered.indices.items[v.panes.get(.tracks).cursor]] else null;
        const progress = l.progressBar();
        const rail = progress.rail;
        const name = if (a.message.len > 0) a.message else if (track) |t| t.title else "No track selected";
        try d.label(rail.x, y + 24, rail.w, if (a.message.len > 0) theme.accent else theme.text, .bold, name);
        if (track) |t| try d.label(rail.x, y + 41, rail.w, theme.muted, .normal, t.artist);
        try a.drawProgress(l);
        try a.drawVolume(l);
        try d.present();
        a.dirty = false;
        a.drag_dirty = false;
    }

    fn drawVolume(a: *App, l: Layout) !void {
        const d = a.display;
        const volume = l.volumeSlider();
        const volume_rail = volume.rail;
        const area = volume.hit_area;
        try d.rect(area.x, l.bottom + 18, area.w, 48, theme.chrome);
        var buf: [16]u8 = undefined;
        const label = if (a.drag == .volume) try std.fmt.bufPrint(&buf, "Volume {d}%", .{a.p.volume}) else "Volume";
        try d.label(volume_rail.x, l.bottom + 34, 94, theme.muted, .normal, label);
        const thumb = volume.xAt(a.p.volume, 100);
        try d.rect(volume_rail.x, volume_rail.y, (thumb - volume_rail.x) -| 4, volume_rail.h, theme.accent);
        try d.rect(thumb + 4, volume_rail.y, (volume_rail.x + volume_rail.w) -| (thumb + 4), volume_rail.h, theme.slider_rail);
        try d.glyph(.capsule, thumb - 5, volume_rail.y - 4, 10, 10, theme.accent, theme.chrome);
    }
    fn drawProgress(a: *App, l: Layout) !void {
        const d = a.display;
        const progress = l.progressBar();
        const rail = progress.rail;
        const y = l.bottom;
        const timeline = a.p.timeline();
        const preview = a.drag == .seek and timeline != null;
        const position = if (preview) a.drag.seek else a.p.position;
        const elapsed = if (timeline) |t| position / t.rate else 0;
        const length = if (timeline) |t| t.length / t.rate else 0;
        var buf: [64]u8 = undefined;
        const clock = try std.fmt.bufPrint(&buf, "{d}:{d:0>2} / {d}:{d:0>2}", .{ elapsed / 60, elapsed % 60, length / 60, length % 60 });
        const clock_offset = rail.w -| clock.len * d.normal_pitch;
        try d.rect(rail.x, y + 55, rail.w, 24, theme.chrome);
        try d.label(rail.x + clock_offset, y + 70, rail.w - clock_offset, if (preview) theme.accent else theme.muted, .normal, clock);
        if (a.p.source_info) |info| {
            const label = try info.label(&buf);
            try d.label(rail.x, y + 70, clock_offset -| 12, theme.muted, .normal, label);
        }
        if (preview) try d.rect(rail.x, rail.y - 3, rail.w, 9, theme.chrome);
        try d.rect(rail.x, rail.y, rail.w, rail.h, theme.slider_rail);
        if (timeline) |t| {
            const x = progress.xAt(position, t.length);
            if (position > 0) try d.rect(rail.x, rail.y, x - rail.x + 1, rail.h, theme.accent);
            if (preview) try d.rect(std.math.clamp(x - 2, rail.x, rail.x + rail.w - 5), rail.y - 3, 5, 9, theme.accent);
        }
    }

    fn updateProgress(a: *App) !void {
        const l = Layout.make(a.display);
        try a.drawProgress(l);
        const rail = l.progressBar().rail;
        const top = if (a.drag == .seek) rail.y - 3 else rail.y;
        try a.display.presentArea(rail.x, top, rail.w, l.bottom + 79 - top);
    }

    fn click(a: *App, button: u8, x: usize, y: usize, time: u32) !void {
        const l = Layout.make(a.display);
        a.dirty = true;
        if (button == 1) {
            const box = l.searchBox();
            a.accept_paste = false;
            if (box.hit(x, y, 0)) {
                a.searching = true;
                const input = &a.v.query;
                if (x >= box.x + box.w - 25 and input.len != 0) {
                    a.clearSearch();
                } else {
                    const view = X.inputViewport(input.text(), input.cursor, box.w - 36, a.display.normal_pitch);
                    input.cursor = view.start + X.inputHit(input.text()[view.start..view.end], x -| (box.x + 10), a.display.normal_pitch);
                }
                a.last_click = null;
                return;
            }
            if (a.hasEmptySearch() and l.clearSearchButton(a.display.normal_pitch).hit(x, y, 0)) {
                a.clearSearch();
                a.focusPane(.tracks);
                return;
            }
            if (a.searching and (y < header_h or y >= l.bottom)) a.focusPane(a.pane);
        }
        if (y >= l.bottom) {
            if (button != 1) return;
            const dy = y - l.bottom;
            if (previous_button.hit(x, dy, 6)) {
                try a.trackAction(.previous);
            } else if (play_button.hit(x, dy, 4)) {
                try a.trackAction(.toggle);
            } else if (next_button.hit(x, dy, 6)) {
                try a.trackAction(.next);
            } else if (l.volumeSlider().valueAt(x, y, 100)) |value| {
                a.drag = .volume;
                a.p.volume = value;
            } else if (a.p.timeline()) |timeline| {
                const slider = l.progressBar();
                if (slider.hit_area.hit(x, y, 0)) a.drag = .{ .seek = slider.seekTarget(x, timeline.length) };
            }
            return;
        }
        if (y < header_h) return;
        const pane: Pane = if (x >= l.side) .tracks else if (y < l.split) .artists else .albums;
        const list = a.v.panes.getPtr(pane);
        const total = a.v.total(pane);
        const rows = l.rows(pane);
        if (button == 4 or button == 5) {
            list.scroll = if (button == 4) list.scroll -| 3 else @min(total -| rows, list.scroll + 3);
            if (pane == a.pane and !a.searching) {
                list.cursor = std.math.clamp(list.cursor, list.scroll, list.scroll + rows - 1);
            }
            return;
        }
        if (button != 1) return;
        const r = (y -| l.start(pane)) / row_h;
        const i = list.scroll + r;
        if (y < l.start(pane) or r >= rows or i >= total) {
            a.focusPane(pane);
            return;
        }
        if (a.searching or a.pane != pane) a.last_click = null;
        a.searching = false;
        a.pane = pane;
        try a.pick(pane, i);
        if (pane == .tracks and a.last_click == i and time -% a.last_time < 450) {
            a.play(i);
            a.last_click = null;
        } else a.last_click = if (pane == .tracks) i else null;
        a.last_time = time;
    }

    fn dragPointer(a: *App, raw_x: u16, release: bool) void {
        // An implicit X11 button grab keeps delivering signed window coordinates outside the window.
        const x: usize = @intCast(@max(0, @as(i16, @bitCast(raw_x))));
        const l = Layout.make(a.display);
        switch (a.drag) {
            .none => return,
            .volume => a.p.volume = l.volumeSlider().dragValue(x, 100),
            .seek => if (a.p.timeline()) |timeline| {
                const target = l.progressBar().seekTarget(x, timeline.length);
                if (release) a.seek(target) else a.drag = .{ .seek = target };
            },
        }
        a.drag_dirty = !release;
        if (release) {
            a.drag = .none;
            a.dirty = true;
        }
    }

    fn cancelDrag(a: *App) void {
        if (a.drag == .none) return;
        a.drag = .none;
        a.drag_dirty = false;
        a.dirty = true;
    }

    fn dragPollTimeout(a: *App) !i32 {
        // Hiding a window-manager frame can revoke our grab without delivering
        // either UnmapNotify or ButtonRelease to the client window.
        if (a.drag == .none or a.drag_check != null) return -1;
        const now = std.Io.Clock.awake.now(a.p.io).toMilliseconds();
        if (now < a.next_drag_check_ms) return @intCast(a.next_drag_check_ms - now);
        a.drag_check = try a.display.requestDragState();
        a.next_drag_check_ms = now + 250;
        return -1;
    }
    fn key(a: *App, sym: u32, state: u16, time: u32) !bool {
        const ctrl = state & 4 != 0;
        if ((ctrl and (sym == 'f' or sym == 'F')) or (!a.searching and sym == '/')) {
            a.searching = true;
            a.v.query.cursor = a.v.query.len;
            a.dirty = true;
            return true;
        }
        if (a.searching) {
            const input = &a.v.query;
            a.dirty = true;
            if (ctrl) {
                switch (sym) {
                    'u', 'U' => a.clearSearch(),
                    'v', 'V' => if (a.paste == .idle) {
                        try a.display.requestPaste(time);
                        a.paste = .selection;
                        a.accept_paste = true;
                    },
                    else => {},
                }
                return true;
            }
            switch (sym) {
                0xff1b => {
                    a.clearSearch();
                    a.focusPane(a.pane);
                },
                0xff0d, 0xff8d => try a.trackAction(.activate),
                0xff09, 0xfe20, 0xff54 => a.focusPane(.tracks),
                0xff51, 0xff53 => input.move(sym == 0xff53),
                0xff50 => input.cursor = 0,
                0xff57 => input.cursor = input.len,
                0xff08, 0xffff => if (input.erase(sym == 0xffff)) a.requestFilter(),
                else => {
                    const cp = @import("keysym.zig").codepoint(sym) orelse return true;
                    var bytes: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cp, &bytes) catch return true;
                    if (input.insert(bytes[0..len])) a.requestFilter();
                },
            }
            if (!a.searching) a.accept_paste = false;
            return true;
        }
        switch (sym) {
            'q', 'Q' => return false,
            0xff1b => if (a.v.query.len != 0) {
                a.clearSearch();
            },
            ' ' => try a.trackAction(.toggle),
            0xff09, 0xfe20 => a.focusPane(a.pane.next(sym == 0xfe20 or state & 1 != 0)),
            0xff0d, 0xff8d => {
                const row = a.v.panes.get(a.pane).cursor;
                if (a.pane == .tracks) {
                    try a.trackAction(.play);
                } else {
                    try a.pick(a.pane, row);
                    a.focusPane(a.pane.next(false));
                }
            },
            0xff52, 0xff54, 0xff55, 0xff56 => {
                const l = Layout.make(a.display);
                const distance: isize = if (sym == 0xff55 or sym == 0xff56) @intCast(l.rows(a.pane)) else 1;
                const delta = if (sym == 0xff52 or sym == 0xff55) -distance else distance;
                if (a.pane == .tracks) try a.trackAction(.{ .move = delta }) else a.moveCursor(a.pane, delta);
            },
            0xff51, 0xff53 => if (a.p.timeline()) |timeline| {
                const delta = @as(usize, timeline.rate) *| 5;
                a.seek(if (sym == 0xff51) a.p.position -| delta else a.p.position +| delta);
            },
            else => {},
        }
        a.dirty = true;
        return true;
    }
    fn event(a: *App) !bool {
        const packet = try a.display.nextEvent() orelse return true;
        const e = packet.header;
        switch (e[0] & 127) {
            0 => {
                std.log.err("X11 error {d} for request {d}", .{ e[1], e[10] });
                return error.X11RequestFailed;
            },
            1 => {
                if (e[0] != 1) return true;
                if (a.drag_check) |pointer| {
                    const seq = X.u16at(&e, 2);
                    if (seq == pointer -% 1) {
                        if (e[26] != 2) a.cancelDrag(); // map-state is not Viewable.
                        return true;
                    }
                    if (seq == pointer) {
                        a.drag_check = null;
                        if (X.u16at(&e, 24) & (1 << 8) == 0) a.cancelDrag();
                        return true;
                    }
                }
                if (a.paste != .property) return error.UnexpectedDisplayReply;
                a.paste = .idle;
                const words = X.u32at(&e, 4);
                const len = X.u32at(&e, 16);
                if (a.accept_paste and e[1] == 8 and X.u32at(&e, 8) == a.display.utf8_atom and
                    X.u32at(&e, 12) == 0 and len <= words * 4 and a.v.query.insert(packet.data[0..len])) a.requestFilter();
            },
            2 => {
                const state = X.u16at(&e, 28);
                return a.key(a.display.keySym(e[1], state), state, X.u32at(&e, 4));
            },
            31 => { // SelectionNotify
                if (a.paste == .selection and X.u32at(&e, 8) == a.display.window and
                    X.u32at(&e, 12) == a.display.clipboard and X.u32at(&e, 16) == a.display.utf8_atom)
                {
                    a.paste = .idle;
                    if (a.accept_paste and X.u32at(&e, 20) == 9) {
                        try a.display.requestPasteData(search.Input.capacity);
                        a.paste = .property;
                    }
                }
            },
            4 => try a.click(e[1], X.u16at(&e, 24), X.u16at(&e, 26), X.u32at(&e, 4)),
            5 => if (e[1] == 1) a.dragPointer(X.u16at(&e, 24), true),
            6 => a.dragPointer(X.u16at(&e, 24), false),
            12 => a.dirty = true,
            17 => return false,
            18 => a.cancelDrag(), // UnmapNotify
            22 => {
                try a.display.resize(X.u16at(&e, 20), X.u16at(&e, 22));
                const l = Layout.make(a.display);
                inline for (.{ Pane.artists, Pane.albums, Pane.tracks }) |p| {
                    const scroll = &a.v.panes.getPtr(p).scroll;
                    scroll.* = @min(scroll.*, a.v.total(p) -| l.rows(p));
                }
                if (!a.searching) a.v.reveal(l, a.pane);
                a.dirty = true;
            },
            34 => if (e[4] == 1) try a.display.refreshKeys(e[5], e[6]), // MappingKeyboard
            33 => if (X.u32at(&e, 8) == a.display.protocols and X.u32at(&e, 12) == a.display.delete_atom) return false,
            else => {},
        }
        return true;
    }
};
pub fn run(alloc: std.mem.Allocator, display: *Display, folder: []const u8, player: *Player) !void {
    var app: App = .{ .display = display, .folder = folder, .p = player, .v = .{ .alloc = alloc, .tracks = &.{} } };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    defer app.v.deinit();
    defer app.stopFilter();
    var stopping = std.atomic.Value(bool).init(false);
    const Scan = @import("job.zig").Job(View.load);
    var scan: ?Scan = try Scan.start(player.io, .{ alloc, arena.allocator(), player.io, player.dir, &stopping });
    app.scanning = true;
    defer if (scan) |*job| {
        stopping.store(true, .release);
        if (job.finish(player.io, true)) |result| {
            var unused = result;
            unused.deinit();
        } else |_| {}
    };
    display.interactive = true;
    defer display.interactive = false;
    var progress_dirty = false;
    while (true) {
        const before = player.position;
        player.pump() catch |err| app.failed(err);
        if (player.timeline()) |t| {
            if (player.position / t.rate != before / t.rate) progress_dirty = true;
        }
        app.advanceIfFinished();
        if (!display.wantsWrite() and app.dirty) {
            try app.draw();
            progress_dirty = false;
        } else if (!display.wantsWrite() and (app.drag_dirty or progress_dirty)) {
            if (progress_dirty or app.drag == .seek) try app.updateProgress();
            if (app.drag_dirty and app.drag == .volume) {
                const l = Layout.make(display);
                try app.drawVolume(l);
                const area = l.volumeSlider().hit_area;
                try display.presentArea(area.x, l.bottom + 18, l.w - area.x, 48);
            }
            app.drag_dirty = false;
            progress_dirty = false;
        }
        var fds = [_]sock.linux.pollfd{
            .{ .fd = display.fd, .events = sock.linux.POLL.IN },
            .{ .fd = -1, .events = sock.linux.POLL.IN },
            .{ .fd = if (scan) |*job| job.fd else -1, .events = sock.linux.POLL.IN },
            .{ .fd = player.jobFd(), .events = sock.linux.POLL.IN },
            .{ .fd = if (app.filter_job) |*job| job.fd else -1, .events = sock.linux.POLL.IN },
        };
        if (player.stream) |*s| {
            fds[1].fd = s.fd;
            if (s.wantsWrite()) fds[1].events |= sock.linux.POLL.OUT;
        }
        const timeout = try app.dragPollTimeout();
        if (display.wantsWrite()) fds[0].events |= sock.linux.POLL.OUT;
        const queued = display.hasPending();
        const rc = sock.linux.poll(&fds, fds.len, if (queued) 0 else timeout);
        switch (sock.linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.DesktopPollFailed,
        }
        if (fds[1].revents & sock.linux.POLL.OUT != 0) {
            if (player.stream) |*s| s.flush() catch |err| app.failed(err);
        }
        if (fds[1].revents & (sock.linux.POLL.IN | sock.linux.POLL.ERR | sock.linux.POLL.HUP | sock.linux.POLL.NVAL) != 0) {
            if (player.stream) |*s| {
                s.event() catch |err| app.failed(err);
            }
        }
        if (fds[2].revents != 0) {
            const result = scan.?.finish(player.io, false);
            scan = null;
            var loaded = try result;
            loaded.query = app.v.query;
            app.v.deinit();
            app.v = loaded;
            if (app.v.query.len != 0) app.requestFilter();
            app.scanning = false;
            app.dirty = true;
        }
        if (fds[3].revents != 0) {
            player.prepared() catch |err| app.failed(err);
            app.dirty = true;
        }
        if (fds[4].revents != 0) app.filterReady();
        if (fds[0].revents & sock.linux.POLL.OUT != 0) try display.flushOutput();
        if (queued or fds[0].revents & (sock.linux.POLL.IN | sock.linux.POLL.ERR | sock.linux.POLL.HUP | sock.linux.POLL.NVAL) != 0) {
            if (!try app.event()) return;
        }
    }
}

test "artist selection narrows albums and resets the track selection" {
    const tracks = [_]Track{
        .{ .path = "1.mp3", .artist = "A", .album = "One", .title = "First" },
        .{ .path = "2.mp3", .artist = "A", .album = "Two", .title = "Second" },
        .{ .path = "3.mp3", .artist = "B", .album = "Two", .title = "Third" },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var view: View = .{ .alloc = arena.allocator(), .tracks = &tracks };
    try view.names("artist", &view.artists);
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

test "keyboard browses artists and albums before applying filters" {
    const t = std.testing;
    const tracks = [_]Track{
        .{ .path = "a", .artist = "A", .album = "One", .title = "First" },
        .{ .path = "b", .artist = "B", .album = "One", .title = "Second" },
        .{ .path = "c", .artist = "B", .album = "Two", .title = "Third" },
        .{ .path = "d", .artist = "C", .album = "Two", .title = "Fourth" },
        .{ .path = "e", .artist = "D", .album = "Two", .title = "Fifth" },
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var display: Display = .{ .fd = -1, .base = 1, .window = 2, .gc = 3, .pixmap = 4, .depth = 24, .font_normal = 5, .font_bold = 6, .height = 420 };
    var player: Player = .{ .alloc = arena.allocator(), .io = t.io, .dir = .cwd(), .settings = .{ .path = "" }, .track = 0 };
    var app: App = .{ .display = &display, .p = &player, .folder = "Music", .v = .{ .alloc = arena.allocator(), .tracks = &tracks } };
    try app.v.names("artist", &app.v.artists);
    try app.v.names("album", &app.v.albums);
    try app.v.filter();
    defer app.stopFilter();

    try t.expectEqual(Pane.tracks, app.pane);
    try t.expect(try app.key(0xff09, 0, 0)); // Tab
    try t.expectEqual(Pane.artists, app.pane);
    try t.expect(try app.key(0xff56, 0, 0)); // Page Down
    try t.expectEqual(3, app.v.panes.get(.artists).cursor);
    try t.expectEqual(1, app.v.panes.get(.artists).scroll);
    try t.expect(try app.key(0xff52, 0, 0)); // Up to B
    try t.expectEqual(tracks.len, app.v.filtered.indices.items.len);
    try t.expect(try app.key(0xff0d, 0, 0)); // Apply B
    try finishTestFilters(&app);
    try t.expectEqual(Pane.albums, app.pane);
    try t.expectEqualSlices(usize, &.{ 1, 2 }, app.v.filtered.indices.items);
    try t.expect(try app.key(0xff54, 0, 0));
    try t.expect(try app.key(0xff54, 0, 0));
    try t.expect(try app.key(0xff8d, 0, 0)); // Keypad Enter applies Two
    try finishTestFilters(&app);
    try t.expectEqual(Pane.tracks, app.pane);
    try t.expectEqualSlices(usize, &.{2}, app.v.filtered.indices.items);

    try t.expect(try app.key(0xfe20, 1, 0)); // ISO_Left_Tab
    try t.expectEqual(Pane.albums, app.pane);
    try t.expect(try app.key(0xff09, 1, 0)); // Shift+Tab on a single-level keymap
    try t.expectEqual(Pane.artists, app.pane);
    try t.expect(try app.key(0xff55, 0, 0)); // Page Up to All artists
    try t.expect(try app.key(0xff0d, 0, 0));
    try finishTestFilters(&app);
    try t.expectEqual(0, app.v.panes.get(.albums).cursor);
    try t.expectEqual(tracks.len, app.v.filtered.indices.items.len);

    const l = Layout.make(&display);
    try app.click(1, 20, l.start(.artists) + row_h, 0);
    try finishTestFilters(&app);
    try t.expectEqual(Pane.artists, app.pane);
    try t.expectEqual(1, app.v.panes.get(.artists).cursor);
    try t.expectEqualSlices(usize, &.{0}, app.v.filtered.indices.items);
    // Wheel past A while the artist pane has focus. Enter must apply a visible row.
    try app.click(5, 20, l.start(.artists), 0);
    try t.expectEqual(2, app.v.panes.get(.artists).scroll);
    try t.expectEqualSlices(usize, &.{0}, app.v.filtered.indices.items);
    try t.expect(try app.key(0xff0d, 0, 0));
    try finishTestFilters(&app);
    try t.expectEqualSlices(usize, &.{ 1, 2 }, app.v.filtered.indices.items);
    try t.expect(try app.key('/', 0, 0));
    try t.expect(try app.key(0xff09, 0, 0));
    try t.expect(!app.searching);
    try t.expectEqual(Pane.tracks, app.pane);
    try t.expectEqual(@as(?usize, 0), player.track);
}

fn expectRedrawTitle(peer: sock.Fd, expected: ?[]const u8, title_atom: u32, utf8_atom: u32) !void {
    var found = false;
    while (true) {
        var request: [4096]u8 = undefined;
        try sock.read(peer, request[0..4]);
        const len = @as(usize, X.u16at(&request, 2)) * 4;
        try std.testing.expect(len >= 4 and len <= request.len);
        try sock.read(peer, request[4..len]);
        if (request[0] == 62) break; // CopyArea presents the completed redraw.
        if (request[0] == 18 and X.u32at(&request, 8) == title_atom) {
            try std.testing.expect(!found and expected != null);
            try std.testing.expectEqual(utf8_atom, X.u32at(&request, 12));
            try std.testing.expectEqual(8, request[16]);
            try std.testing.expectEqualStrings(expected.?, request[24..len][0..X.u32at(&request, 20)]);
            found = true;
        }
    }
    try std.testing.expectEqual(expected != null, found);
}

test "window title follows playback independently of browser selection" {
    const fds = try @import("test_socket.zig").pair();
    defer sock.close(fds[0]);
    defer sock.close(fds[1]);
    var display: Display = .{ .fd = fds[0], .base = 1, .window = 2, .gc = 3, .pixmap = 4, .depth = 24, .font_normal = 5, .font_bold = 6, .name_atom = 80, .utf8_atom = 81 };
    const tracks = [_]Track{
        .{ .title = "東京 🎶", .artist = "A", .album = "One", .path = "1.mp3" },
        .{ .title = "Evening", .artist = "A", .album = "One", .path = "2.mp3" },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var player: Player = .{ .alloc = arena.allocator(), .io = std.testing.io, .dir = .cwd(), .settings = .{ .path = "" }, .track = 0 };
    var app: App = .{ .display = &display, .p = &player, .folder = "Music", .v = .{ .alloc = arena.allocator(), .tracks = &tracks } };
    try app.v.filter();

    try app.draw();
    try expectRedrawTitle(fds[1], tracks[0].title, display.name_atom, display.utf8_atom);
    try std.testing.expect(try app.key(0xff54, 0, 0)); // Browse the next row.
    try std.testing.expectEqual(1, app.v.panes.get(.tracks).cursor);
    player.paused = true;
    try app.draw();
    try expectRedrawTitle(fds[1], null, display.name_atom, display.utf8_atom);
    player.track = 1;
    player.paused = false;
    try app.draw();
    try expectRedrawTitle(fds[1], tracks[1].title, display.name_atom, display.utf8_atom);
    player.stop();
    try app.draw();
    try expectRedrawTitle(fds[1], "ampz", display.name_atom, display.utf8_atom);
}

test "search editing narrows the current filters without triggering playback shortcuts" {
    const tracks = [_]Track{
        .{ .title = "Quiet night", .artist = "A", .album = "One", .path = "1.mp3" },
        .{ .title = "Quiet morning", .artist = "B", .album = "Two", .path = "2.mp3" },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var display: Display = .{ .fd = -1, .base = 1, .window = 2, .gc = 3, .pixmap = 4, .depth = 24, .font_normal = 5, .font_bold = 6 };
    var player: Player = .{ .alloc = arena.allocator(), .io = std.testing.io, .dir = .cwd(), .settings = .{ .path = "" }, .track = 1 };
    var app: App = .{ .display = &display, .p = &player, .folder = "Music", .v = .{ .alloc = arena.allocator(), .tracks = &tracks, .artist = "A" } };
    try app.v.filter();
    defer app.stopFilter();
    try std.testing.expect(try app.key('f', 4, 0));
    for ("q n") |c| try std.testing.expect(try app.key(c, 0, 0));
    try std.testing.expectEqualStrings("q n", app.v.query.text());
    try finishTestFilters(&app);
    try std.testing.expectEqualSlices(usize, &.{0}, app.v.filtered.indices.items);
    try std.testing.expect(try app.key('z', 0, 0));
    try finishTestFilters(&app);
    try std.testing.expectEqual(0, app.v.filtered.indices.items.len);
    const clear = Layout.make(&display).clearSearchButton(display.normal_pitch);
    try app.click(1, clear.x + 5, clear.y + 5, 0);
    try std.testing.expect(!app.searching);
    try std.testing.expectEqualStrings("", app.v.query.text());
    try finishTestFilters(&app);
    try std.testing.expectEqualSlices(usize, &.{0}, app.v.filtered.indices.items);
    try std.testing.expect(try app.key('/', 0, 0));
    try std.testing.expect(try app.key('z', 0, 0));
    try std.testing.expect(try app.key(0xff09, 0, 0));
    try std.testing.expect(!app.searching);
    try std.testing.expect(try app.key(0xff1b, 0, 0));
    try std.testing.expect(try app.key(0xff1b, 0, 0));
    try std.testing.expect(!try app.key('Q', 0, 0));
    try std.testing.expect(try app.key('/', 0, 0));
    try std.testing.expect(try app.key('z', 0, 0));
    try std.testing.expect(try app.key(0xff1b, 0, 0));
    try std.testing.expect(!app.searching);
    try finishTestFilters(&app);
    try std.testing.expectEqualSlices(usize, &.{0}, app.v.filtered.indices.items);
    try std.testing.expectEqual(@as(?usize, 1), player.track);
}

test "a completed search superseded by edits and a scope change cannot start the wrong track" {
    const t = std.testing;
    const tracks = [_]Track{
        .{ .title = "Live night", .artist = "A", .album = "One", .path = "a.wav" },
        .{ .title = "Live morning", .artist = "B", .album = "Two", .path = "b.wav" },
    };
    var display: Display = .{ .fd = -1, .base = 1, .window = 2, .gc = 3, .pixmap = 4, .depth = 24, .font_normal = 5, .font_bold = 6 };
    var player: Player = .{ .alloc = t.allocator, .io = t.io, .dir = .cwd(), .settings = .{ .path = "" }, .track = 0 };
    defer player.stop();
    const sound = try @import("test_socket.zig").pair();
    defer sock.close(sound[1]);
    player.stream = .{ .fd = sound[0], .channel = 1, .credit = 0, .finished = true };

    var app: App = .{ .display = &display, .v = .{ .alloc = t.allocator, .tracks = &tracks }, .p = &player, .folder = "" };
    defer app.v.deinit();
    defer app.stopFilter();
    try app.v.names("artist", &app.v.artists);
    try t.expect(try app.key('/', 0, 0));
    try t.expect(try app.key('l', 0, 0));
    try waitForTestFilter(&app); // Leave the first completion queued in the poll loop.
    const first_fd = app.filter_job.?.fd;
    try t.expect(try app.key(0xff0d, 0, 0));
    try app.pick(.artists, 2);
    for ("ive m") |c| try t.expect(try app.key(c, 0, 0));
    try t.expectEqual(0, app.pending_actions.items.len);
    try t.expectEqual(first_fd, app.filter_job.?.fd);
    try t.expect(try app.key(0xff0d, 0, 0));
    app.advanceIfFinished();
    try t.expectEqual(@as(?usize, 0), player.track);
    app.filterReady();
    try t.expect(app.filter_job != null);
    try t.expectEqual(0, app.v.filtered.indices.items.len);
    try t.expectEqual(@as(?usize, 0), player.track);
    try finishTestFilters(&app);
    try t.expectEqualSlices(usize, &.{1}, app.v.filtered.indices.items);
    try t.expectEqual(@as(?usize, 1), player.track);
    try t.expect(!app.searching);

    // Closing the window owns and releases even an unpublished result buffer.
    app.clearSearch();
    try t.expect(app.filter_job != null);
    app.stopFilter();
    try t.expect(app.filter_job == null);
}

test "track navigation and Enter use the pending results in input order" {
    const t = std.testing;
    const tracks = [_]Track{
        .{ .title = "First", .artist = "A", .album = "One", .path = "a.wav" },
        .{ .title = "Live one", .artist = "B", .album = "Two", .path = "b.wav" },
        .{ .title = "Live two", .artist = "B", .album = "Two", .path = "c.wav" },
    };
    var display: Display = .{ .fd = -1, .base = 1, .window = 2, .gc = 3, .pixmap = 4, .depth = 24, .font_normal = 5, .font_bold = 6 };
    var player: Player = .{ .alloc = t.allocator, .io = t.io, .dir = .cwd(), .settings = .{ .path = "" } };
    defer player.stop();
    var app: App = .{ .display = &display, .v = .{ .alloc = t.allocator, .tracks = &tracks }, .p = &player, .folder = "" };
    defer app.v.deinit();
    defer app.stopFilter();
    for ([_]u32{ '/', 'l', 0xff54, 0xff54, 0xff0d, 0xff52 }) |sym| try t.expect(try app.key(sym, 0, 0));
    try finishTestFilters(&app);
    try t.expectEqual(@as(?usize, 2), player.track);
    try t.expectEqual(0, app.v.panes.get(.tracks).cursor);
}

test "two Next clicks and a volume adjustment survive a pending filter" {
    const t = std.testing;
    const tracks: [3]Track = @splat(.{ .title = "Live", .artist = "A", .album = "One", .path = "a.wav" });
    var display: Display = .{ .fd = -1, .base = 1, .window = 2, .gc = 3, .pixmap = 4, .depth = 24, .font_normal = 5, .font_bold = 6 };
    var player: Player = .{ .alloc = t.allocator, .io = t.io, .dir = .cwd(), .settings = .{ .path = "" }, .track = 0 };
    defer player.stop();
    var app: App = .{ .display = &display, .v = .{ .alloc = t.allocator, .tracks = &tracks }, .p = &player, .folder = "" };
    defer app.v.deinit();
    defer app.stopFilter();
    try t.expect(try app.key('/', 0, 0));
    try t.expect(try app.key('l', 0, 0));
    const l = Layout.make(&display);
    for (0..2) |_| try app.click(1, next_button.x, l.bottom + next_button.y, 0);
    const volume = l.volumeSlider();
    try app.click(1, volume.rail.x, volume.rail.y, 0);
    app.dragPointer(@intCast(volume.rail.x), true);
    try finishTestFilters(&app);
    try t.expectEqual(0, player.volume);
    try t.expectEqual(@as(?usize, 2), player.track);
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
    try t.expectEqualStrings("A", view.filtered.album_artist.?);
    try t.expect(!view.filtered.mixed_artists);
    view.album = "Shared";
    try t.expect(view.query.insert("second"));
    try view.filter();
    try t.expectEqualSlices(usize, &.{1}, view.filtered.indices.items);
    try t.expect(view.filtered.mixed_artists);
    view.artist = "B";
    try view.filter();
    try t.expectEqual(0, view.filtered.indices.items.len);
    try t.expectEqualStrings("A, B", view.filtered.album_artist.?);
    try t.expect(!view.filtered.mixed_artists);
}

test "guest artist filter and search find a duet by either performer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tracks = [_]Track{
        .{ .artist = "Lead, Guest", .artists = &.{ "Lead", "Guest" }, .album = "Duets", .title = "Nightfall", .path = "1.mp3" },
        .{ .artist = "Lead", .album = "Solo", .title = "Morning", .path = "2.mp3" },
    };
    var view: View = .{ .alloc = arena.allocator(), .tracks = &tracks };
    try view.names("artist", &view.artists);
    try std.testing.expectEqual(2, view.artists.items.len);
    try std.testing.expectEqualStrings("Guest", view.artists.items[0]);
    try std.testing.expect(view.query.insert("gue night"));
    try view.select(.artists, 1);
    try view.filter();
    try std.testing.expectEqualStrings("Duets", view.albums.items[0]);
    try std.testing.expectEqualSlices(usize, &.{0}, view.filtered.indices.items);
}

test "window processes quit while a sound reply is incomplete" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const packet = "\x00\x00\x00\x0a\xff\xff\xff\xff" ++ @as([12]u8, @splat(0)) ++
        "L\x00\x00\x00\x02L\x00\x00\x00\x04";
    for ([_]usize{ 7, 24 }) |split| {
        const sound = try @import("test_socket.zig").pair();
        defer sock.close(sound[1]);
        var player: Player = .{ .alloc = t.allocator, .io = t.io, .dir = tmp.dir, .settings = .{ .path = "" }, .stream = .{ .fd = sound[0], .channel = 1, .credit = 0, .drain_tag = 4 } };
        defer player.stop();
        try sock.write(sound[1], packet[0..split]);

        const x11 = try @import("test_socket.zig").pair();
        defer sock.close(x11[0]);
        defer sock.close(x11[1]);
        var display: Display = .{ .fd = x11[0], .base = 1, .window = 2, .gc = 3, .pixmap = 4, .depth = 24, .font_normal = 5, .font_bold = 6 };
        display.keys[24][0] = 'q';
        var quit: [32]u8 = @splat(0);
        quit[0] = 2; // KeyPress
        quit[1] = 24;
        try sock.write(x11[1], &quit);
        try run(t.allocator, &display, "Music", &player);
        try t.expect(player.stream != null and !player.stream.?.finished);
        var audio_fd = [_]sock.linux.pollfd{.{ .fd = sound[0], .events = sock.linux.POLL.IN }};
        try t.expectEqual(0, sock.linux.poll(&audio_fd, 1, 0)); // The loop consumed the prefix before quitting.
        try sock.write(sound[1], packet[split..]);
        try player.stream.?.event();
        try t.expect(player.stream.?.finished);
    }
}

test "a clock tick presents only the transport progress region" {
    const t = std.testing;
    const fds = try @import("test_socket.zig").pair();
    defer sock.close(fds[0]);
    defer sock.close(fds[1]);
    var display: Display = .{ .fd = fds[0], .base = 1, .window = 2, .gc = 3, .pixmap = 4, .depth = 24, .font_normal = 5, .font_bold = 6, .width = 560, .height = 420 };
    var p: Player = .{ .alloc = t.allocator, .io = t.io, .dir = .cwd(), .settings = .{ .path = "" }, .seeking = .{ .rate = 44100, .length = 44100 * 10 }, .position = 44100, .source_info = .{ .format = .FLAC, .kbps = 303 } };
    var app: App = .{ .display = &display, .p = &p, .v = .{ .alloc = t.allocator, .tracks = &.{} }, .folder = "" };
    try app.updateProgress();
    const rail = Layout.make(&display).progressBar().rail;
    var requests: usize = 0;
    var saw_source = false;
    var saw_clock = false;
    while (true) {
        var request: [128]u8 = undefined;
        try sock.read(fds[1], request[0..4]);
        const size = @as(usize, X.u16at(&request, 2)) * 4;
        try t.expect(size <= request.len);
        try sock.read(fds[1], request[4..size]);
        requests += 1;
        switch (request[0]) {
            56 => {}, // ChangeGC
            70 => try t.expect(X.u16at(&request, 14) >= rail.y),
            75 => {
                const x = X.u16at(&request, 12);
                try t.expectEqual(Layout.make(&display).bottom + 70, X.u16at(&request, 14));
                const expected = if (x == rail.x) "FLAC 303 kbps" else "0:01 / 0:10";
                try t.expectEqual(expected.len, request[16]);
                for (expected, 0..) |ch, i| try t.expectEqual(ch, std.mem.readInt(u16, request[18 + 2 * i ..][0..2], .big));
                if (x == rail.x) {
                    saw_source = true;
                } else {
                    try t.expectEqual(rail.x + rail.w, x + expected.len * display.normal_pitch);
                    try t.expect(x >= rail.x + "FLAC 303 kbps".len * display.normal_pitch + 12);
                    saw_clock = true;
                }
            },
            62 => {
                try t.expectEqual(rail.x, X.u16at(&request, 16));
                try t.expectEqual(rail.y, X.u16at(&request, 18));
                try t.expectEqual(rail.w, X.u16at(&request, 24));
                break;
            },
            else => return error.UnexpectedRedraw,
        }
    }
    try t.expect(requests <= 12);
    try t.expect(saw_source and saw_clock);
}
