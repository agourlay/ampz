const std = @import("std");
const X = @import("x11.zig");
const Display = X.Display;
const audio = @import("audio_format.zig");
const logo = @import("logo.zig");
const search = @import("search.zig");
const theme = @import("theme.zig");
const browser = @import("browser.zig");
const View = browser.View;
const Pane = browser.Pane;
const geometry = @import("layout.zig");
const Layout = geometry.Layout;
const Rect = geometry.Rect;
const row_h = geometry.row_h;
const header_h = geometry.header_h;
const previous_button = geometry.previous_button;
const play_button = geometry.play_button;
const next_button = geometry.next_button;

fn outline(d: *Display, r: Rect) !void {
    try d.rect(r.x, r.y, r.w, 1, theme.focus_outline);
    try d.rect(r.x, r.y + r.h - 1, r.w, 1, theme.focus_outline);
    try d.rect(r.x, r.y, 1, r.h, theme.focus_outline);
    try d.rect(r.x + r.w - 1, r.y, 1, r.h, theme.focus_outline);
}

pub const Drag = union(enum) { none, volume, seek: usize };

pub const Renderer = struct {
    display: *Display,
    v: *const View,
    playback: struct {
        track: ?usize,
        paused: bool,
        volume: usize,
        position: usize,
        source_info: ?audio.SourceInfo,
        timeline: ?audio.Timeline,
    },
    folder: []const u8,
    pane: Pane,
    searching: bool,
    message: []const u8,
    drag: Drag,
    status: browser.Status,

    fn sidebar(a: *const Renderer, l: Layout, pane: Pane) !void {
        const d = a.display;
        const v = a.v;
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
                try outline(d, cursor);
            }
            try d.label(20, y + 19, l.side - 36, if (selected) theme.text else theme.muted, .normal, s);
        }
    }
    fn drawSearch(a: *const Renderer, box: Rect) !void {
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
    fn drawTracks(a: *const Renderer, l: Layout, count: []const u8) !void {
        const d = a.display;
        const v = a.v;
        const left = l.side + 18;
        const right = l.w - 18;
        const title_x = left + 14;
        const width = right - title_x;
        const album_view = v.album != null;
        const artist_x = if (!album_view) title_x + width * 47 / 100 else if (v.filtered.credit == .various) title_x + width * 69 / 100 else right;
        const album_x = if (album_view) right else title_x + width * 73 / 100;
        const count_width = count.len * d.normal_pitch;
        const header_right = if (album_view) right - count_width - 12 else right;
        try d.label(left, header_h + 27, header_right - left, theme.text, .bold, v.album orelse v.artist orelse "All tracks");
        if (album_view) {
            try d.label(right - count_width, header_h + 27, count_width, theme.muted, .normal, count);
            const credit = switch (v.filtered.credit) {
                .none => "",
                .single => |name| name,
                .various => v.artist orelse "Various artists",
            };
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
            const current = a.playback.track == idx;
            if (current or selected) {
                const bounds: Rect = .{ .x = l.side + 5, .y = y + 1, .w = l.w - l.side - 10, .h = row_h - 2 };
                try d.rect(bounds.x, bounds.y, bounds.w, bounds.h, if (current) theme.current_track else theme.track_selection);
                if (selected and !a.searching and a.pane == .tracks) try outline(d, bounds);
            } else try d.rect(left, y + row_h - 1, right - left, 1, theme.row_rule);
            if (current) {
                try d.rect(left - 1, y + 8, 3, 15, theme.accent);
                if (a.playback.paused) try d.rect(left - 1, y + 14, 3, 3, theme.current_track);
            }
            const title_right = if (artist_x == right) right else artist_x - 12;
            try d.label(title_x, y + 20, title_right - title_x, theme.text, .normal, t.title);
            if (artist_x < album_x) try d.label(artist_x, y + 20, album_x - artist_x - 12, theme.muted, .normal, t.artist);
            if (!album_view) try d.label(album_x, y + 20, right - album_x, theme.muted, .normal, t.album);
        }
        if (v.filtered.indices.items.len == 0) try a.drawEmptyTracks(l, left, right);
    }

    fn drawEmptyTracks(a: *const Renderer, l: Layout, left: usize, right: usize) !void {
        const d = a.display;
        const v = a.v;
        const y = l.start(.tracks) + 32;
        if (!a.v.hasEmptySearch(a.status)) {
            const message = switch (a.status) {
                .scanning => "Scanning music folder…",
                .filtering => "Filtering tracks…",
                .failed => "Could not filter tracks.",
                .ready => if (v.tracks.len == 0) "No MP3, WAV, or FLAC files in this folder." else "No tracks match the current filters.",
            };
            try d.label(left, y, right - left, theme.muted, .normal, message);
            return;
        }
        var buf: [search.Input.capacity + 32]u8 = undefined;
        const message = try std.fmt.bufPrint(&buf, "No matches for “{s}”", .{v.query.text()});
        try d.label(left, y, right - left, theme.text, .bold, message);
        const scope = if (v.album != null) "Album: " else if (v.artist != null) "Artist: " else "";
        const scope_width = scope.len * d.normal_pitch;
        try d.label(left, y + 22, scope_width, theme.muted, .normal, scope);
        try d.label(left + scope_width, y + 22, right - left - scope_width, theme.muted, .normal, v.album orelse v.artist orelse "All tracks");
        const button = l.clearSearchButton(d.normal_pitch);
        try d.rect(button.x, button.y, button.w, button.h, theme.filter_selection);
        try d.label(button.x + 12, button.y + 20, button.w - 24, theme.text, .normal, "Clear search");
    }

    pub fn draw(a: *const Renderer, l: Layout) !void {
        const d = a.display;
        const v = a.v;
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
        const count = if (a.status == .filtering) "" else try std.fmt.bufPrint(&buf, "{d} {s}", .{ total, if (total == 1) "track" else "tracks" });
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
        if (!a.searching and (a.pane != .tracks or total == 0)) try outline(d, l.paneBounds(a.pane));
        try a.drawTransport(l);
        try d.present();
    }

    fn drawTransport(a: *const Renderer, l: Layout) !void {
        const d = a.display;
        const v = a.v;
        const y = l.bottom;
        try d.rect(0, y, l.w, 84, theme.chrome);
        try d.glyph(.left, previous_button.x + 4, y + previous_button.y, 12, previous_button.h, theme.text, theme.chrome);
        try d.glyph(.capsule, previous_button.x, y + previous_button.y, 3, previous_button.h, theme.text, theme.chrome);
        try d.glyph(.capsule, play_button.x, y + play_button.y, play_button.w, play_button.h, theme.accent, theme.chrome);
        if (a.playback.track != null and !a.playback.paused) {
            try d.glyph(.capsule, play_button.x + 16, y + play_button.y + 14, 4, 16, theme.chrome, theme.accent);
            try d.glyph(.capsule, play_button.x + 24, y + play_button.y + 14, 4, 16, theme.chrome, theme.accent);
        } else try d.glyph(.right, play_button.x + 18, y + play_button.y + 13, 13, 18, theme.chrome, theme.accent);
        try d.glyph(.right, next_button.x, y + next_button.y, 12, next_button.h, theme.text, theme.chrome);
        try d.glyph(.capsule, next_button.x + 13, y + next_button.y, 3, next_button.h, theme.text, theme.chrome);
        const track = if (a.playback.track) |id| &v.tracks[id] else v.selectedTrack();
        const progress = l.progressBar();
        const rail = progress.rail;
        const name = if (a.message.len > 0) a.message else if (track) |t| t.title else "No track selected";
        try d.label(rail.x, y + 24, rail.w, if (a.message.len > 0) theme.accent else theme.text, .bold, name);
        if (track) |t| try d.label(rail.x, y + 41, rail.w, theme.muted, .normal, t.artist);
        try a.drawProgress(l);
        try a.drawVolume(l);
    }

    pub fn drawVolume(a: *const Renderer, l: Layout) !void {
        const d = a.display;
        const volume = l.volumeSlider();
        const volume_rail = volume.rail;
        const area = volume.hit_area;
        try d.rect(area.x, l.bottom + 18, area.w, 48, theme.chrome);
        var buf: [16]u8 = undefined;
        const label = if (a.drag == .volume) try std.fmt.bufPrint(&buf, "Volume {d}%", .{a.playback.volume}) else "Volume";
        try d.label(volume_rail.x, l.bottom + 34, 94, theme.muted, .normal, label);
        const thumb = volume.xAt(a.playback.volume, 100);
        try d.rect(volume_rail.x, volume_rail.y, (thumb - volume_rail.x) -| 4, volume_rail.h, theme.accent);
        try d.rect(thumb + 4, volume_rail.y, (volume_rail.x + volume_rail.w) -| (thumb + 4), volume_rail.h, theme.slider_rail);
        try d.glyph(.capsule, thumb - 5, volume_rail.y - 4, 10, 10, theme.accent, theme.chrome);
    }
    fn drawProgress(a: *const Renderer, l: Layout) !void {
        const d = a.display;
        const progress = l.progressBar();
        const rail = progress.rail;
        const y = l.bottom;
        const timeline = a.playback.timeline;
        const preview = a.drag == .seek and timeline != null;
        const position = if (preview) a.drag.seek else a.playback.position;
        const elapsed = if (timeline) |t| position / t.rate else 0;
        const length = if (timeline) |t| t.length / t.rate else 0;
        var buf: [64]u8 = undefined;
        const clock = try std.fmt.bufPrint(&buf, "{d}:{d:0>2} / {d}:{d:0>2}", .{ elapsed / 60, elapsed % 60, length / 60, length % 60 });
        const clock_offset = rail.w -| clock.len * d.normal_pitch;
        try d.rect(rail.x, y + 55, rail.w, 24, theme.chrome);
        try d.label(rail.x + clock_offset, y + 70, rail.w - clock_offset, if (preview) theme.accent else theme.muted, .normal, clock);
        if (a.playback.source_info) |info| {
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

    pub fn updateProgress(a: *const Renderer, l: Layout) !void {
        try a.drawProgress(l);
        const rail = l.progressBar().rail;
        const top = if (a.drag == .seek) rail.y - 3 else rail.y;
        try a.display.presentArea(rail.x, top, rail.w, l.bottom + 79 - top);
    }
};
