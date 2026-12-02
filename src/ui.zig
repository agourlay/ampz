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
        const span = s.rail.w - 1;
        return scalePosition(@min(x -| s.rail.x, span), span, maximum);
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
        return .{ .rail = rail, .hit_area = .{ .x = rail.x, .y = rail.y - 6, .w = rail.w, .h = 18 } };
    }
    fn volumeSlider(l: Layout) Slider {
        const rail: Rect = .{ .x = l.w - 99, .y = l.bottom + 49, .w = 78, .h = 3 };
        return .{ .rail = rail, .hit_area = .{ .x = rail.x - 9, .y = rail.y - 8, .w = rail.w + 17, .h = 18 } };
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

fn byName(_: void, a: []const u8, b: []const u8) bool {
    return std.ascii.lessThanIgnoreCase(a, b);
}
const View = struct {
    alloc: std.mem.Allocator,
    tracks: []const Track,
    artists: std.ArrayList([]const u8) = .empty,
    albums: std.ArrayList([]const u8) = .empty,
    visible: std.ArrayList(usize) = .empty,
    query: search.Input = .{},
    artist: ?[]const u8 = null,
    album: ?[]const u8 = null,
    panes: std.EnumArray(Pane, struct { cursor: usize = 0, scroll: usize = 0 }) = .initFill(.{}),
    fn deinit(v: *View) void {
        v.artists.deinit(v.alloc);
        v.albums.deinit(v.alloc);
        v.visible.deinit(v.alloc);
    }

    fn load(alloc: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, stopping: *const std.atomic.Value(bool)) !View {
        const tracks = try @import("library.zig").scanWhile(arena, io, dir, stopping);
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
        v.visible.clearRetainingCapacity();
        for (v.tracks, 0..) |t, i| {
            if (v.artist) |a| {
                if (!t.hasArtist(a)) continue;
            }
            if (v.album) |a| {
                if (!std.mem.eql(u8, a, t.album)) continue;
            }
            if (!search.matches(&t, v.query.text())) continue;
            try v.visible.append(v.alloc, i);
        }
        v.panes.set(.tracks, .{});
    }
    fn total(v: *const View, p: Pane) usize {
        return switch (p) {
            .artists => v.artists.items.len + 1,
            .albums => v.albums.items.len + 1,
            .tracks => v.visible.items.len,
        };
    }
    fn reveal(v: *View, l: Layout, p: Pane) void {
        const pane = v.panes.getPtr(p);
        const count = @max(1, l.rows(p));
        pane.scroll = std.math.clamp(pane.scroll, (pane.cursor + 1) -| count, pane.cursor);
    }
    fn pick(v: *View, p: Pane, i: usize) !void {
        v.panes.getPtr(p).cursor = i;
        switch (p) {
            .artists => {
                v.artist = if (i == 0) null else v.artists.items[i - 1];
                v.album = null;
                v.panes.set(.albums, .{});
                try v.names("album", &v.albums);
                try v.filter();
            },
            .albums => {
                v.album = if (i == 0) null else v.albums.items[i - 1];
                try v.filter();
            },
            .tracks => {},
        }
    }
};

const App = struct {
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

    fn focusPane(a: *App, pane: Pane) void {
        a.searching = false;
        a.accept_paste = false;
        a.last_click = null;
        a.pane = pane;
        a.v.reveal(Layout.make(a.display), pane);
        a.dirty = true;
    }

    fn play(a: *App, row: usize) void {
        if (row >= a.v.visible.items.len) return;
        const id = a.v.visible.items[row];
        a.v.panes.getPtr(.tracks).cursor = row;
        a.v.reveal(Layout.make(a.display), .tracks);
        a.message = "";
        a.p.play(id, a.v.tracks[id].path) catch |err| a.failed(err);
        a.dirty = true;
    }
    fn failed(a: *App, err: anyerror) void {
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
        if (a.v.visible.items.len == 0) return;
        const id = a.p.track orelse {
            a.play(a.v.panes.get(.tracks).cursor);
            return;
        };
        const row = std.mem.findScalar(usize, a.v.visible.items, id) orelse {
            a.play(a.v.panes.get(.tracks).cursor);
            return;
        };
        if (forward) {
            if (row + 1 < a.v.visible.items.len) a.play(row + 1) else a.p.stopPlayback() catch |err| a.failed(err);
        } else a.play(row -| 1);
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
    fn queryChanged(a: *App) !void {
        a.last_click = null;
        try a.v.filter();
        a.dirty = true;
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
        const total = v.visible.items.len;
        const count = try std.fmt.bufPrint(&buf, "{d} {s}", .{ total, if (total == 1) "track" else "tracks" });
        const count_w = count.len * d.normal_pitch;
        try d.label(l.w - 20 - count_w, 32, count_w, theme.muted, .normal, count);
        const folder_x = l.searchBox().x + l.searchBox().w + 16;
        const folder_w = (l.w - 32 - count_w) -| folder_x;
        if (folder_w >= 60) try d.label(folder_x, 32, folder_w, theme.muted, .normal, a.folder);
        try d.rect(0, header_h, l.side, l.bottom - header_h, theme.sidebar);
        try d.rect(l.side - 1, header_h, 1, l.bottom - header_h, theme.divider);
        try d.rect(0, l.split, l.side, 1, theme.divider);
        try a.sidebar(l, .artists);
        try a.sidebar(l, .albums);
        const tx = l.side + 18;
        const content = l.w - l.side - 36;
        try d.label(tx, header_h + 27, content, theme.text, .bold, if (v.album) |s| s else if (v.artist) |s| s else "All tracks");
        const artist_x = tx + content * 47 / 100;
        const album_x = tx + content * 73 / 100;
        try d.label(tx, header_h + 57, artist_x - tx, theme.muted, .normal, "Title");
        try d.label(artist_x, header_h + 57, album_x - artist_x, theme.muted, .normal, "Artist");
        try d.label(album_x, header_h + 57, l.w - album_x - 12, theme.muted, .normal, "Album");
        try d.rect(l.side, header_h + 67, l.w - l.side, 1, theme.divider);
        for (0..l.rows(.tracks)) |r| {
            const row = v.panes.get(.tracks).scroll + r;
            if (row >= v.visible.items.len) break;
            const idx = v.visible.items[row];
            const t = v.tracks[idx];
            const y = l.start(.tracks) + r * row_h;
            if (row == v.panes.get(.tracks).cursor) try d.rect(l.side, y, l.w - l.side, row_h, theme.track_selection);
            if (a.p.track == idx) try d.rect(l.side + 5, y + 8, 3, 15, theme.accent);
            try d.label(tx, y + 20, artist_x - tx - 12, theme.text, .normal, t.title);
            try d.label(artist_x, y + 20, album_x - artist_x - 12, theme.muted, .normal, t.artist);
            try d.label(album_x, y + 20, l.w - album_x - 12, theme.muted, .normal, t.album);
            try d.rect(l.side, y + row_h - 1, l.w - l.side, 1, theme.divider);
        }
        if (v.visible.items.len == 0) try d.label(tx, l.start(.tracks) + 35, content, theme.muted, .normal, if (a.scanning) "Scanning music folder…" else if (v.tracks.len == 0) "No MP3, WAV, or FLAC files in this folder." else "No tracks match the current filters.");
        if (!a.searching) try l.paneBounds(a.pane).outline(d);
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
        const track = if (a.p.track) |id| &v.tracks[id] else if (v.visible.items.len != 0) &v.tracks[v.visible.items[v.panes.get(.tracks).cursor]] else null;
        const progress = l.progressBar();
        const rail = progress.rail;
        const name = if (a.message.len > 0) a.message else if (track) |t| t.title else "No track selected";
        try d.label(rail.x, y + 24, rail.w, if (a.message.len > 0) theme.accent else theme.text, .bold, name);
        if (track) |t| try d.label(rail.x, y + 41, rail.w, theme.muted, .normal, t.artist);
        try a.drawProgress(l);
        const volume = l.volumeSlider();
        const volume_rail = volume.rail;
        try d.label(volume_rail.x, y + 34, 90, theme.muted, .normal, "Volume");
        const thumb = volume.xAt(a.p.volume, 100);
        try d.rect(volume_rail.x, volume_rail.y, (thumb - volume_rail.x) -| 4, volume_rail.h, theme.accent);
        try d.rect(thumb + 4, volume_rail.y, (volume_rail.x + volume_rail.w) -| (thumb + 4), volume_rail.h, theme.slider_rail);
        try d.glyph(.capsule, thumb - 5, volume_rail.y - 4, 10, 10, theme.accent, theme.chrome);
        try d.present();
        a.dirty = false;
    }
    fn drawProgress(a: *App, l: Layout) !void {
        const d = a.display;
        const progress = l.progressBar();
        const rail = progress.rail;
        const y = l.bottom;
        const timeline = a.p.timeline();
        const elapsed = if (timeline) |t| a.p.position / t.rate else 0;
        const length = if (timeline) |t| t.length / t.rate else 0;
        var buf: [64]u8 = undefined;
        const clock = try std.fmt.bufPrint(&buf, "{d}:{d:0>2} / {d}:{d:0>2}", .{ elapsed / 60, elapsed % 60, length / 60, length % 60 });
        const clock_offset = rail.w -| clock.len * d.normal_pitch;
        try d.rect(rail.x, y + 55, rail.w, 24, theme.chrome);
        try d.label(rail.x + clock_offset, y + 70, rail.w - clock_offset, theme.muted, .normal, clock);
        if (a.p.source_info) |info| {
            const label = try info.label(&buf);
            try d.label(rail.x, y + 70, clock_offset -| 12, theme.muted, .normal, label);
        }
        try d.rect(rail.x, rail.y, rail.w, rail.h, theme.slider_rail);
        if (timeline) |t| {
            if (a.p.position > 0) try d.rect(rail.x, rail.y, progress.xAt(a.p.position, t.length) - rail.x + 1, rail.h, theme.accent);
        }
    }

    fn updateProgress(a: *App) !void {
        const l = Layout.make(a.display);
        try a.drawProgress(l);
        const rail = l.progressBar().rail;
        try a.display.presentArea(rail.x, rail.y, rail.w, l.bottom + 79 - rail.y);
    }

    fn click(a: *App, button: u8, x: usize, y: usize, time: u32) !void {
        const l = Layout.make(a.display);
        a.dirty = true;
        if (button == 1) {
            const box = l.searchBox();
            a.searching = box.hit(x, y, 0);
            a.accept_paste = false;
            if (a.searching) {
                const input = &a.v.query;
                if (x >= box.x + box.w - 25 and input.len != 0) {
                    input.* = .{};
                    try a.queryChanged();
                } else {
                    const view = X.inputViewport(input.text(), input.cursor, box.w - 36, a.display.normal_pitch);
                    input.cursor = view.start + X.inputHit(input.text()[view.start..view.end], x -| (box.x + 10), a.display.normal_pitch);
                }
                a.last_click = null;
                return;
            }
        }
        if (y >= l.bottom) {
            if (button != 1) return;
            const dy = y - l.bottom;
            if (previous_button.hit(x, dy, 6)) {
                a.step(false);
            } else if (play_button.hit(x, dy, 4)) {
                a.toggle();
            } else if (next_button.hit(x, dy, 6)) {
                a.step(true);
            } else if (l.volumeSlider().valueAt(x, y, 100)) |value| {
                a.p.volume = value;
            } else if (a.p.timeline()) |timeline| {
                if (l.progressBar().valueAt(x, y, timeline.length)) |target| a.seek(target);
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
            if (pane != .tracks and pane == a.pane and !a.searching) {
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
        if (a.pane != pane) a.last_click = null;
        a.pane = pane;
        try a.v.pick(pane, i);
        if (pane == .tracks and a.last_click == i and time -% a.last_time < 450) {
            a.play(i);
            a.last_click = null;
        } else a.last_click = if (pane == .tracks) i else null;
        a.last_time = time;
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
                    'u', 'U' => {
                        input.* = .{};
                        try a.queryChanged();
                    },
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
                    input.* = .{};
                    try a.queryChanged();
                    a.focusPane(a.pane);
                },
                0xff0d, 0xff8d => {
                    if (a.v.visible.items.len != 0) {
                        a.focusPane(.tracks);
                        a.play(a.v.panes.get(.tracks).cursor);
                    }
                },
                0xff09, 0xfe20, 0xff54 => a.focusPane(.tracks),
                0xff51, 0xff53 => input.move(sym == 0xff53),
                0xff50 => input.cursor = 0,
                0xff57 => input.cursor = input.len,
                0xff08, 0xffff => if (input.erase(sym == 0xffff)) try a.queryChanged(),
                else => {
                    const cp = @import("keysym.zig").codepoint(sym) orelse return true;
                    var bytes: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cp, &bytes) catch return true;
                    if (input.insert(bytes[0..len])) try a.queryChanged();
                },
            }
            if (!a.searching) a.accept_paste = false;
            return true;
        }
        switch (sym) {
            'q', 'Q', 0xff1b => return false,
            ' ' => a.toggle(),
            0xff09, 0xfe20 => a.focusPane(a.pane.next(sym == 0xfe20 or state & 1 != 0)),
            0xff0d, 0xff8d => {
                const row = a.v.panes.get(a.pane).cursor;
                if (a.pane == .tracks) {
                    a.play(row);
                } else {
                    try a.v.pick(a.pane, row);
                    a.focusPane(a.pane.next(false));
                }
            },
            0xff52, 0xff54, 0xff55, 0xff56 => {
                const l = Layout.make(a.display);
                const n = if (sym == 0xff55 or sym == 0xff56) l.rows(a.pane) else 1;
                const cursor = &a.v.panes.getPtr(a.pane).cursor;
                cursor.* = if (sym == 0xff52 or sym == 0xff55) cursor.* -| n else @min(a.v.total(a.pane) -| 1, cursor.* + n);
                a.v.reveal(l, a.pane);
                a.last_click = null;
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
                if (a.paste != .property) return error.UnexpectedDisplayReply;
                a.paste = .idle;
                const words = X.u32at(&e, 4);
                const len = X.u32at(&e, 16);
                if (a.accept_paste and e[1] == 8 and X.u32at(&e, 8) == a.display.utf8_atom and
                    X.u32at(&e, 12) == 0 and len <= words * 4 and a.v.query.insert(packet.data[0..len])) try a.queryChanged();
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
            12 => a.dirty = true,
            17 => return false,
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
        if (player.stream) |*stream| {
            if (stream.finished and !player.paused) {
                if (app.v.visible.items.len == 0) player.stop() else app.step(true);
                app.dirty = true;
            }
        }
        if (!display.wantsWrite() and app.dirty) {
            try app.draw();
            progress_dirty = false;
        } else if (!display.wantsWrite() and progress_dirty) {
            try app.updateProgress();
            progress_dirty = false;
        }
        var fds = [_]sock.linux.pollfd{
            .{ .fd = display.fd, .events = sock.linux.POLL.IN },
            .{ .fd = -1, .events = sock.linux.POLL.IN },
            .{ .fd = if (scan) |*job| job.fd else -1, .events = sock.linux.POLL.IN },
            .{ .fd = player.jobFd(), .events = sock.linux.POLL.IN },
        };
        if (player.stream) |*s| {
            fds[1].fd = s.fd;
            if (s.wantsWrite()) fds[1].events |= sock.linux.POLL.OUT;
        }
        if (display.wantsWrite()) fds[0].events |= sock.linux.POLL.OUT;
        const queued = display.hasPending();
        const rc = sock.linux.poll(&fds, fds.len, if (queued) 0 else -1);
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
            if (app.v.query.len != 0) try app.v.filter();
            app.scanning = false;
            app.dirty = true;
        }
        if (fds[3].revents != 0) {
            player.prepared() catch |err| app.failed(err);
            app.dirty = true;
        }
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
    try view.pick(.artists, 2);
    try std.testing.expectEqual(@as(usize, 1), view.albums.items.len);
    try std.testing.expectEqualStrings("Two", view.albums.items[0]);
    try std.testing.expectEqualSlices(usize, &.{2}, view.visible.items);
    try view.pick(.artists, 0);
    try view.pick(.tracks, 2);
    try view.pick(.albums, 2);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2 }, view.visible.items);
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

    try t.expectEqual(Pane.tracks, app.pane);
    try t.expect(try app.key(0xff09, 0, 0)); // Tab
    try t.expectEqual(Pane.artists, app.pane);
    try t.expect(try app.key(0xff56, 0, 0)); // Page Down
    try t.expectEqual(3, app.v.panes.get(.artists).cursor);
    try t.expectEqual(1, app.v.panes.get(.artists).scroll);
    try t.expect(try app.key(0xff52, 0, 0)); // Up to B
    try t.expectEqual(tracks.len, app.v.visible.items.len);
    try t.expect(try app.key(0xff0d, 0, 0)); // Apply B
    try t.expectEqual(Pane.albums, app.pane);
    try t.expectEqualSlices(usize, &.{ 1, 2 }, app.v.visible.items);
    try t.expect(try app.key(0xff54, 0, 0));
    try t.expect(try app.key(0xff54, 0, 0));
    try t.expect(try app.key(0xff8d, 0, 0)); // Keypad Enter applies Two
    try t.expectEqual(Pane.tracks, app.pane);
    try t.expectEqualSlices(usize, &.{2}, app.v.visible.items);

    try t.expect(try app.key(0xfe20, 1, 0)); // ISO_Left_Tab
    try t.expectEqual(Pane.albums, app.pane);
    try t.expect(try app.key(0xff09, 1, 0)); // Shift+Tab on a single-level keymap
    try t.expectEqual(Pane.artists, app.pane);
    try t.expect(try app.key(0xff55, 0, 0)); // Page Up to All artists
    try t.expect(try app.key(0xff0d, 0, 0));
    try t.expectEqual(0, app.v.panes.get(.albums).cursor);
    try t.expectEqual(tracks.len, app.v.visible.items.len);

    const l = Layout.make(&display);
    try app.click(1, 20, l.start(.artists) + row_h, 0);
    try t.expectEqual(Pane.artists, app.pane);
    try t.expectEqual(1, app.v.panes.get(.artists).cursor);
    try t.expectEqualSlices(usize, &.{0}, app.v.visible.items);
    // Wheel past A while the artist pane has focus. Enter must apply a visible row.
    try app.click(5, 20, l.start(.artists), 0);
    try t.expectEqual(2, app.v.panes.get(.artists).scroll);
    try t.expectEqualSlices(usize, &.{0}, app.v.visible.items);
    try t.expect(try app.key(0xff0d, 0, 0));
    try t.expectEqualSlices(usize, &.{ 1, 2 }, app.v.visible.items);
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
    try std.testing.expect(try app.key('f', 4, 0));
    for ("q n") |c| try std.testing.expect(try app.key(c, 0, 0));
    try std.testing.expectEqualStrings("q n", app.v.query.text());
    try std.testing.expectEqualSlices(usize, &.{0}, app.v.visible.items);
    try std.testing.expect(try app.key('z', 0, 0));
    try std.testing.expectEqual(0, app.v.visible.items.len);
    try std.testing.expect(try app.key(0xff1b, 0, 0));
    try std.testing.expect(!app.searching);
    try std.testing.expectEqualSlices(usize, &.{0}, app.v.visible.items);
    try std.testing.expectEqual(@as(?usize, 1), player.track);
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
    try view.pick(.artists, 1);
    try std.testing.expectEqualStrings("Duets", view.albums.items[0]);
    try std.testing.expectEqualSlices(usize, &.{0}, view.visible.items);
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
