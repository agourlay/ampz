const std = @import("std");
const Allocator = std.mem.Allocator;
const flac = @import("flac_metadata.zig");
const id3 = @import("id3.zig");
const AudioFormat = @import("audio_format.zig").AudioFormat;
pub const Track = @import("track.zig").Track;

pub fn scan(arena: Allocator, scratch: Allocator, io: std.Io, dir: std.Io.Dir) ![]Track {
    return scanWhile(arena, scratch, io, dir, null);
}

/// The arena owns the returned tracks and metadata. Scratch allocations last only for the scan.
pub fn scanWhile(arena: Allocator, scratch: Allocator, io: std.Io, dir: std.Io.Dir, stopping: ?*const std.atomic.Value(bool)) ![]Track {
    var tracks: std.ArrayList(Track) = .empty;
    defer tracks.deinit(scratch);
    var walker = try dir.walk(scratch);
    defer walker.deinit();
    // Zig 0.17.1 frees the walker's buffers in deinit. Leave open subdirectories first.
    errdefer while (walker.inner.stack.items.len > 1) walker.leave(io);
    while (true) {
        if (stopping) |flag| if (flag.load(.acquire)) return error.Canceled;
        const entry = (walker.next(io) catch |err| switch (err) {
            error.AccessDenied, error.FileNotFound => continue,
            else => return err,
        }) orelse break;
        if (entry.kind != .file) continue;
        const format = AudioFormat.fromPath(entry.basename) orelse continue;
        const file = entry.dir.openFile(io, entry.basename, .{}) catch continue;
        defer file.close(io);
        var track = Track.fromPath(try arena.dupe(u8, entry.path));
        switch (format) {
            .MP3 => try id3.readTags(arena, io, file, &track),
            .FLAC => try readFlacTags(arena, io, file, &track),
            .WAV => {},
        }
        try tracks.append(scratch, track);
    }
    std.mem.sort(Track, tracks.items, {}, Track.less);
    return arena.dupe(Track, tracks.items);
}
fn readFlacTags(alloc: Allocator, io: std.Io, file: std.Io.File, track: *Track) !void {
    const stat = file.stat(io) catch return;
    const meta = flac.Metadata.read(io, file, stat.size) catch return;
    var buffer: [8192]u8 = undefined;
    var comments = flac.Comments.init(meta, io, file, &buffer) catch return;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    while (comments.next() catch null) |key| {
        if (key == .speaker_mask) continue;
        const raw = comments.readValue(alloc) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => break,
        };
        const value = std.mem.trim(u8, raw, " \t\r\n");
        if (value.len == 0 or !std.unicode.utf8ValidateSlice(value)) {
            alloc.free(raw);
            continue;
        }
        switch (key) {
            .title => track.title = value,
            .album => track.album = value,
            .artist => try names.append(alloc, value),
            .track, .disc => {
                if (key == .track) track.number = Track.parseNumber(value) else track.disc = Track.parseNumber(value);
                alloc.free(raw);
            },
            .speaker_mask => unreachable,
        }
    }
    try track.setArtists(alloc, &names);
}

test "scanning retains only paths and the final track array for untagged files" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const count = 64;
    var name_buf: ["00.wav".len]u8 = undefined;
    for (0..count) |i| {
        const path = try std.fmt.bufPrint(&name_buf, "{d:0>2}.wav", .{i});
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "" });
    }

    const path_bytes = count * name_buf.len;
    var storage: [path_bytes + count * @sizeOf(Track)]u8 align(@alignOf(Track)) = undefined;
    var metadata = std.heap.FixedBufferAllocator.init(&storage);
    const tracks = try scan(metadata.allocator(), t.allocator, t.io, tmp.dir);
    try t.expectEqual(count, tracks.len);
    for (tracks, 0..) |track, i| {
        const path = try std.fmt.bufPrint(&name_buf, "{d:0>2}.wav", .{i});
        try t.expectEqualStrings(path, track.path);
    }

    // Let all paths fit, then fail the final copy after the temporary list has grown.
    var paths_only = std.heap.FixedBufferAllocator.init(storage[0..path_bytes]);
    try t.expectError(error.OutOfMemory, scan(paths_only.allocator(), t.allocator, t.io, tmp.dir));
}

test "canceling a scan closes every nested directory" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "artist/album");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "artist/album/track.wav", .data = "" });

    const Probe = struct {
        var stopping = std.atomic.Value(bool).init(false);
        var closed: usize = 0;

        fn openFile(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
            const file = try t.io.vtable.dirOpenFile(userdata, dir, path, options);
            stopping.store(true, .release);
            return file;
        }

        fn closeDirs(userdata: ?*anyopaque, dirs: []const std.Io.Dir) void {
            closed += dirs.len;
            t.io.vtable.dirClose(userdata, dirs);
        }
    };
    var ops = t.io.vtable.*;
    ops.dirOpenFile = Probe.openFile;
    ops.dirClose = Probe.closeDirs;
    const io: std.Io = .{ .vtable = &ops, .userdata = t.io.userdata };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectError(error.Canceled, scanWhile(arena.allocator(), t.allocator, io, tmp.dir, &Probe.stopping));
    try t.expectEqual(2, Probe.closed);
}
