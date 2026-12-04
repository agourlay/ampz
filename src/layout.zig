const std = @import("std");
const Pane = @import("browser.zig").Pane;

pub const row_h = 31;
pub const header_h = 53;
pub const Rect = struct {
    x: usize,
    y: usize,
    w: usize,
    h: usize,

    pub fn hit(r: Rect, x: usize, y: usize, padding: usize) bool {
        return x >= r.x -| padding and x < r.x + r.w + padding and
            y >= r.y -| padding and y < r.y + r.h + padding;
    }
};
pub const previous_button: Rect = .{ .x = 22, .y = 34, .w = 16, .h = 14 };
pub const play_button: Rect = .{ .x = 51, .y = 19, .w = 44, .h = 44 };
pub const next_button: Rect = .{ .x = 108, .y = 34, .w = 16, .h = 14 };

fn scalePosition(position: usize, from: usize, to: usize) usize {
    // Round to the nearest pixel when drawing and the nearest value when clicking.
    return @intCast((std.math.mulWide(usize, position, to) + from / 2) / from);
}

pub const Slider = struct {
    rail: Rect,
    hit_area: Rect,

    pub fn xAt(s: Slider, value: usize, maximum: usize) usize {
        return s.rail.x + scalePosition(value, maximum, s.rail.w - 1);
    }

    pub fn valueAt(s: Slider, x: usize, y: usize, maximum: usize) ?usize {
        if (!s.hit_area.hit(x, y, 0)) return null;
        return s.dragValue(x, maximum);
    }

    pub fn dragValue(s: Slider, x: usize, maximum: usize) usize {
        const span = s.rail.w - 1;
        return scalePosition(@min(x -| s.rail.x, span), span, maximum);
    }

    pub fn seekTarget(s: Slider, x: usize, length: usize) usize {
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

pub const TransportControl = union(enum) { previous, toggle, next, volume: usize, progress };

pub const Layout = struct {
    w: usize,
    h: usize,
    side: usize,
    split: usize,
    bottom: usize,
    pub fn make(width: usize, height: usize) Layout {
        const w: usize = @max(560, width);
        const h: usize = @max(420, height);
        return .{ .w = w, .h = h, .side = @min(244, w / 4), .split = header_h + (h - header_h - 84) / 2, .bottom = h - 84 };
    }
    pub fn start(l: Layout, p: Pane) usize {
        return switch (p) {
            .artists => header_h + 39,
            .albums => l.split + 39,
            .tracks => header_h + 68,
        };
    }
    pub fn searchBox(l: Layout) Rect {
        return .{ .x = 125, .y = 10, .w = @min(440, l.w - 235), .h = 33 };
    }
    pub fn progressBar(l: Layout) Slider {
        const left = 151;
        const rail: Rect = .{ .x = left, .y = l.bottom + 50, .w = l.w - 132 - left + 1, .h = 3 };
        return .{ .rail = rail, .hit_area = .{ .x = rail.x, .y = rail.y - 12, .w = rail.w, .h = 27 } };
    }
    pub fn volumeSlider(l: Layout) Slider {
        const rail: Rect = .{ .x = l.w - 99, .y = l.bottom + 49, .w = 78, .h = 3 };
        return .{ .rail = rail, .hit_area = .{ .x = rail.x - 9, .y = rail.y - 12, .w = rail.w + 17, .h = 27 } };
    }
    pub fn transportControl(l: Layout, x: usize, y: usize) ?TransportControl {
        if (y < l.bottom) return null;
        const dy = y - l.bottom;
        if (previous_button.hit(x, dy, 6)) return .previous;
        if (play_button.hit(x, dy, 4)) return .toggle;
        if (next_button.hit(x, dy, 6)) return .next;
        if (l.volumeSlider().valueAt(x, y, 100)) |value| return .{ .volume = value };
        if (l.progressBar().hit_area.hit(x, y, 0)) return .progress;
        return null;
    }

    pub fn clearSearchButton(l: Layout, pitch: usize) Rect {
        return .{ .x = l.side + 18, .y = l.start(.tracks) + 71, .w = "Clear search".len * pitch + 24, .h = 32 };
    }
    pub fn paneBounds(l: Layout, pane: Pane) Rect {
        return switch (pane) {
            .artists => .{ .x = 0, .y = header_h, .w = l.side, .h = l.split - header_h },
            .albums => .{ .x = 0, .y = l.split, .w = l.side, .h = l.bottom - l.split },
            .tracks => .{ .x = l.side, .y = header_h, .w = l.w - l.side, .h = l.bottom - header_h },
        };
    }
    pub fn rows(l: Layout, p: Pane) usize {
        return ((if (p == .artists) l.split else l.bottom) - l.start(p)) / row_h;
    }
};
test "slider endpoints and click targets follow the window size" {
    const t = std.testing;
    for ([_][2]u16{ .{ 560, 420 }, .{ 900, 600 }, .{ 1280, 800 } }) |size| {
        const layout = Layout.make(size[0], size[1]);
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
