const std = @import("std");
const X = @import("x11.zig");
const Display = X.Display;
const Track = @import("track.zig").Track;
const Player = @import("player.zig").Player;
const sock = @import("socket.zig");
const render = @import("render.zig");
const Renderer = render.Renderer;
const search = @import("search.zig");
const browser = @import("browser.zig");
const View = browser.View;
const TrackRows = browser.TrackRows;
const Pane = browser.Pane;
const geometry = @import("layout.zig");
const Layout = geometry.Layout;
const row_h = geometry.row_h;
const header_h = geometry.header_h;
const next_button = geometry.next_button;

const App = struct {
    const FilterJob = @import("job.zig").Job(TrackRows.collect);
    const TrackAction = union(enum) { activate, play, previous, next, toggle, move: isize };

    display: *Display,
    v: View,
    p: *Player,
    folder: []const u8,
    pane: Pane = .tracks,
    searching: bool = false,
    // A canceled paste still has a reply to consume. The payload says whether to insert it.
    paste: union(enum) { idle, selection: bool, property: bool } = .idle,
    last_click: ?struct { row: usize, time: u32 } = null,
    title_track: ?usize = null,
    message: []const u8 = "",
    dirty: bool = true,
    progress_dirty: bool = false,
    scanning: bool = false,
    filter_job: ?FilterJob = null,
    filter_obsolete: std.atomic.Value(bool) = .init(false),
    pending_actions: std.ArrayList(TrackAction) = .empty,
    filter_failed: bool = false,
    drag: render.Drag = .none,
    drag_dirty: bool = false,
    drag_check: ?u16 = null, // Sequence of QueryPointer, immediately after GetWindowAttributes.
    next_drag_check_ms: i64 = 0,

    fn layout(a: *const App) Layout {
        return Layout.make(a.display.width, a.display.height);
    }

    fn focusPane(a: *App, pane: Pane) void {
        a.searching = false;
        a.cancelPaste();
        a.last_click = null;
        a.pane = pane;
        a.v.reveal(pane, a.layout().rows(pane));
        a.dirty = true;
    }

    fn play(a: *App, row: usize) void {
        if (row >= a.v.filtered.indices.items.len) return;
        if (a.drag == .seek) a.drag = .none;
        const id = a.v.filtered.indices.items[row];
        a.v.panes.getPtr(.tracks).cursor = row;
        a.v.reveal(.tracks, a.layout().rows(.tracks));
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
            v.filtered.credit = .none;
            return a.filterFailed(err);
        };
        v.filtered = .{}; // The worker now owns the reusable row buffer.
    }

    fn moveCursor(a: *App, pane: Pane, delta: isize) void {
        const cursor = &a.v.panes.getPtr(pane).cursor;
        cursor.* = if (delta < 0) cursor.* -| @abs(delta) else @min(a.v.total(pane) -| 1, cursor.* +| @abs(delta));
        a.v.reveal(pane, a.layout().rows(pane));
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

    fn cancelPaste(a: *App) void {
        switch (a.paste) {
            .idle => {},
            inline .selection, .property => |*accept| accept.* = false,
        }
    }

    fn clearSearch(a: *App) void {
        a.v.query = .{};
        a.cancelPaste();
        a.requestFilter();
    }

    fn browserStatus(a: *const App) browser.Status {
        if (a.scanning) return .scanning;
        if (a.filter_job != null) return .filtering;
        if (a.filter_failed) return .failed;
        return .ready;
    }

    fn renderer(a: *const App) Renderer {
        return .{
            .display = a.display,
            .v = &a.v,
            .playback = .{
                .track = a.p.track,
                .paused = a.p.paused,
                .volume = a.p.volume,
                .position = a.p.position,
                .source_info = a.p.source_info,
                .timeline = a.p.timeline(),
            },
            .folder = a.folder,
            .pane = a.pane,
            .searching = a.searching,
            .message = a.message,
            .drag = a.drag,
            .status = a.browserStatus(),
        };
    }

    fn draw(a: *App) !void {
        if (a.title_track != a.p.track) {
            try a.display.setTitle(if (a.p.track) |id| a.v.tracks[id].title else null);
            a.title_track = a.p.track;
        }
        try a.renderer().draw(a.layout());
        a.dirty = false;
        a.drag_dirty = false;
    }

    fn click(a: *App, button: u8, x: usize, y: usize, time: u32) !void {
        const l = a.layout();
        a.dirty = true;
        if (button == 1) {
            const box = l.searchBox();
            a.cancelPaste();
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
            if (a.v.hasEmptySearch(a.browserStatus()) and l.clearSearchButton(a.display.normal_pitch).hit(x, y, 0)) {
                a.clearSearch();
                a.focusPane(.tracks);
                return;
            }
            if (a.searching and (y < header_h or y >= l.bottom)) a.focusPane(a.pane);
        }
        if (y >= l.bottom) {
            if (button != 1) return;
            switch (l.transportControl(x, y) orelse return) {
                .previous => try a.trackAction(.previous),
                .toggle => try a.trackAction(.toggle),
                .next => try a.trackAction(.next),
                .volume => |value| {
                    a.drag = .volume;
                    a.p.volume = value;
                },
                .progress => if (a.p.timeline()) |t| {
                    a.drag = .{ .seek = l.progressBar().seekTarget(x, t.length) };
                },
            }
            return;
        }
        if (y >= header_h) try a.clickPane(l, button, x, y, time);
    }

    fn clickPane(a: *App, l: Layout, button: u8, x: usize, y: usize, time: u32) !void {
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
        if (pane == .tracks) {
            if (a.last_click) |last| {
                if (last.row == i and time -% last.time < 450) {
                    a.play(i);
                    a.last_click = null;
                    return;
                }
            }
            a.last_click = .{ .row = i, .time = time };
        } else a.last_click = null;
    }

    fn dragPointer(a: *App, raw_x: u16, release: bool) void {
        // An implicit X11 button grab keeps delivering signed window coordinates outside the window.
        const x: usize = @intCast(@max(0, @as(i16, @bitCast(raw_x))));
        const l = a.layout();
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
            try a.searchKey(sym, ctrl, time);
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
                const l = a.layout();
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
    fn searchKey(a: *App, sym: u32, ctrl: bool, time: u32) !void {
        const input = &a.v.query;
        a.dirty = true;
        if (ctrl) {
            switch (sym) {
                'u', 'U' => a.clearSearch(),
                'v', 'V' => if (a.paste == .idle) {
                    try a.display.requestPaste(time);
                    a.paste = .{ .selection = true };
                },
                else => {},
            }
            return;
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
                const cp = @import("keysym.zig").codepoint(sym) orelse return;
                var bytes: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &bytes) catch return;
                if (input.insert(bytes[0..len])) a.requestFilter();
            },
        }
    }

    fn updatePlayback(a: *App) !void {
        const before = a.p.position;
        a.p.pump() catch |err| a.failed(err);
        if (a.p.timeline()) |t| {
            if (a.p.position / t.rate != before / t.rate) a.progress_dirty = true;
        }
        a.advanceIfFinished();
        if (a.display.wantsWrite()) return;
        if (a.dirty) {
            try a.draw();
            a.progress_dirty = false;
        } else if (a.drag_dirty or a.progress_dirty) {
            if (a.progress_dirty or a.drag == .seek) try a.renderer().updateProgress(a.layout());
            if (a.drag_dirty and a.drag == .volume) {
                const l = a.layout();
                try a.renderer().drawVolume(l);
                const area = l.volumeSlider().hit_area;
                try a.display.presentArea(area.x, l.bottom + 18, l.w - area.x, 48);
            }
            a.drag_dirty = false;
            a.progress_dirty = false;
        }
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
                const accept = a.paste.property;
                a.paste = .idle;
                const words = X.u32at(&e, 4);
                const len = X.u32at(&e, 16);
                if (accept and e[1] == 8 and X.u32at(&e, 8) == a.display.utf8_atom and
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
                    const accept = a.paste.selection;
                    a.paste = .idle;
                    if (accept and X.u32at(&e, 20) == 9) {
                        try a.display.requestPasteData(search.Input.capacity);
                        a.paste = .{ .property = true };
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
                const l = a.layout();
                inline for (.{ Pane.artists, Pane.albums, Pane.tracks }) |p| {
                    const scroll = &a.v.panes.getPtr(p).scroll;
                    scroll.* = @min(scroll.*, a.v.total(p) -| l.rows(p));
                }
                if (!a.searching) a.v.reveal(a.pane, l.rows(a.pane));
                a.dirty = true;
            },
            34 => if (e[4] == 1) try a.display.refreshKeys(e[5], e[6]), // MappingKeyboard
            33 => if (X.u32at(&e, 8) == a.display.protocols and X.u32at(&e, 12) == a.display.delete_atom) return false,
            else => {},
        }
        return true;
    }
};
fn scanLibrary(alloc: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, stopping: *const std.atomic.Value(bool)) !View {
    const tracks = try @import("library.zig").scanWhile(arena, alloc, io, dir, stopping);
    return View.init(alloc, tracks);
}

const Scan = @import("job.zig").Job(scanLibrary);

const PollSet = std.EnumArray(enum { display, sound, scan, preparation, filter }, sock.linux.pollfd);
const poll_readable = sock.linux.POLL.IN | sock.linux.POLL.ERR | sock.linux.POLL.HUP | sock.linux.POLL.NVAL;

fn pollDesktop(app: *App, scan_fd: sock.Fd) !?PollSet {
    const timeout = try app.dragPollTimeout();
    var fds: PollSet = .init(.{
        .display = .{ .fd = app.display.fd, .events = sock.linux.POLL.IN },
        .sound = .{ .fd = -1, .events = sock.linux.POLL.IN },
        .scan = .{ .fd = scan_fd, .events = sock.linux.POLL.IN },
        .preparation = .{ .fd = app.p.jobFd(), .events = sock.linux.POLL.IN },
        .filter = .{ .fd = if (app.filter_job) |job| job.fd else -1, .events = sock.linux.POLL.IN },
    });
    if (app.p.stream) |*stream| {
        const sound = fds.getPtr(.sound);
        sound.fd = stream.fd;
        if (stream.wantsWrite()) sound.events |= sock.linux.POLL.OUT;
    }
    if (app.display.wantsWrite()) fds.getPtr(.display).events |= sock.linux.POLL.OUT;
    const rc = sock.linux.poll(&fds.values, fds.values.len, if (app.display.hasPending()) 0 else timeout);
    return switch (sock.linux.errno(rc)) {
        .SUCCESS => fds,
        .INTR => null,
        else => error.DesktopPollFailed,
    };
}

pub fn run(alloc: std.mem.Allocator, display: *Display, folder: []const u8, player: *Player) !void {
    var app: App = .{ .display = display, .folder = folder, .p = player, .v = .{ .alloc = alloc, .tracks = &.{} } };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    defer app.v.deinit();
    defer app.stopFilter();
    var stopping = std.atomic.Value(bool).init(false);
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
    while (true) {
        try app.updatePlayback();
        const ready = try pollDesktop(&app, if (scan) |*job| job.fd else -1) orelse continue;
        if (ready.get(.sound).revents & sock.linux.POLL.OUT != 0) {
            if (player.stream) |*s| s.flush() catch |err| app.failed(err);
        }
        if (ready.get(.sound).revents & poll_readable != 0) {
            if (player.stream) |*s| {
                s.event() catch |err| app.failed(err);
            }
        }
        if (ready.get(.scan).revents != 0) {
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
        if (ready.get(.preparation).revents != 0) {
            player.prepared() catch |err| app.failed(err);
            app.dirty = true;
        }
        if (ready.get(.filter).revents != 0) app.filterReady();
        if (ready.get(.display).revents & sock.linux.POLL.OUT != 0) try display.flushOutput();
        if (display.hasPending() or ready.get(.display).revents & poll_readable != 0) {
            if (!try app.event()) return;
        }
    }
}

test "slider drags preview a seek until release and apply volume immediately" {
    const t = std.testing;
    var display: Display = .{ .fd = -1, .base = 1, .window = 2, .gc = 3, .pixmap = 4, .depth = 24, .font_normal = 5, .font_bold = 6 };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mono.flac", .data = @embedFile("fixtures/mono.flac") });
    var player: Player = .{ .alloc = t.allocator, .io = t.io, .dir = tmp.dir, .settings = .{ .path = "" } };
    defer player.stop();
    player.song = try @import("song.zig").Song.load(t.allocator, t.io, tmp.dir, "mono.flac");
    try player.seek(200);
    var app: App = .{ .display = &display, .v = .{ .alloc = t.allocator, .tracks = &.{} }, .folder = "", .p = &player };
    const l = Layout.make(display.width, display.height);
    const seek = l.progressBar();
    try app.click(1, seek.xAt(1, 1), seek.rail.y - 10, 0);
    try t.expectEqual(player.timeline().?.length - 1, app.drag.seek);
    app.dragPointer(@bitCast(@as(i16, -12)), false);
    try t.expectEqual(0, app.drag.seek);
    try t.expectEqual(200, player.position);
    app.dragPointer(@intCast(l.w + 20), false);
    const preview = app.drag.seek;
    try t.expectEqual(player.timeline().?.length - 1, preview);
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
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mono.flac", .data = @embedFile("fixtures/mono.flac") });
    var player: Player = .{ .alloc = t.allocator, .io = t.io, .dir = tmp.dir, .settings = .{ .path = "" } };
    defer player.stop();
    player.song = try @import("song.zig").Song.load(t.allocator, t.io, tmp.dir, "mono.flac");
    try player.seek(200);
    var app: App = .{ .display = &display, .v = .{ .alloc = t.allocator, .tracks = &.{} }, .folder = "", .p = &player };
    const layout = Layout.make(display.width, display.height);
    var unmap: [32]u8 = @splat(0);
    unmap[0] = 18;
    std.mem.writeInt(u32, unmap[4..8], display.window, .little);
    std.mem.writeInt(u32, unmap[8..12], display.window, .little);
    for ([_]geometry.Slider{ layout.progressBar(), layout.volumeSlider() }) |slider| {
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
    const layout = Layout.make(display.width, display.height);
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
    try app.v.rebuildNames(.artist);
    try app.v.rebuildNames(.album);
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

    const l = Layout.make(display.width, display.height);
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
    const clear = Layout.make(display.width, display.height).clearSearchButton(display.normal_pitch);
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

test "a late clipboard reply is discarded after leaving and reopening search" {
    const t = std.testing;
    const fds = try @import("test_socket.zig").pair();
    defer sock.close(fds[0]);
    defer sock.close(fds[1]);
    var display: Display = .{ .fd = fds[0], .base = 1, .window = 2, .gc = 3, .pixmap = 4, .depth = 24, .font_normal = 5, .font_bold = 6, .clipboard = 7, .utf8_atom = 8 };
    var player: Player = .{ .alloc = t.allocator, .io = t.io, .dir = .cwd(), .settings = .{ .path = "" } };
    var app: App = .{ .display = &display, .p = &player, .folder = "", .v = .{ .alloc = t.allocator, .tracks = &.{} } };
    try t.expect(try app.key('/', 0, 0));
    for ([_]bool{ true, false }) |leave_search| {
        try t.expect(try app.key('v', 4, 1));
        var selection: [32]u8 = @splat(0);
        selection[0] = 31;
        std.mem.writeInt(u32, selection[8..12], display.window, .little);
        std.mem.writeInt(u32, selection[12..16], display.clipboard, .little);
        std.mem.writeInt(u32, selection[16..20], display.utf8_atom, .little);
        std.mem.writeInt(u32, selection[20..24], 9, .little);
        try sock.write(fds[1], &selection);
        try t.expect(try app.event());
        if (leave_search) {
            try t.expect(try app.key(0xff09, 0, 2));
            try t.expect(try app.key('/', 0, 3));
        }
        var property: [36]u8 = @splat(0);
        property[0..2].* = .{ 1, 8 };
        std.mem.writeInt(u32, property[4..8], 1, .little);
        std.mem.writeInt(u32, property[8..12], display.utf8_atom, .little);
        std.mem.writeInt(u32, property[16..20], 4, .little);
        property[32..36].* = "text".*;
        try sock.write(fds[1], &property);
        try t.expect(try app.event());
        try t.expectEqualStrings(if (leave_search) "" else "text", app.v.query.text());
    }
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
    try app.v.rebuildNames(.artist);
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
    const l = Layout.make(display.width, display.height);
    for (0..2) |_| try app.click(1, next_button.x, l.bottom + next_button.y, 0);
    const volume = l.volumeSlider();
    try app.click(1, volume.rail.x, volume.rail.y, 0);
    app.dragPointer(@intCast(volume.rail.x), true);
    try finishTestFilters(&app);
    try t.expectEqual(0, player.volume);
    try t.expectEqual(@as(?usize, 2), player.track);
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
    var p: Player = .{ .alloc = t.allocator, .io = t.io, .dir = .cwd(), .settings = .{ .path = "" }, .position = 44100, .source_info = .{ .format = .FLAC, .kbps = 303 } };
    var app: App = .{ .display = &display, .p = &p, .v = .{ .alloc = t.allocator, .tracks = &.{} }, .folder = "" };
    var renderer = app.renderer();
    renderer.playback.timeline = .{ .rate = 44100, .length = 44100 * 10 };
    try renderer.updateProgress(app.layout());
    const rail = Layout.make(display.width, display.height).progressBar().rail;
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
                try t.expectEqual(Layout.make(display.width, display.height).bottom + 70, X.u16at(&request, 14));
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
