const std = @import("std");

pub const AudioFormat = enum {
    MP3,
    WAV,
    FLAC,

    pub fn fromPath(path: []const u8) ?AudioFormat {
        const ext = std.fs.path.extension(path);
        if (ext.len < 2) return null;
        inline for (std.meta.tags(AudioFormat)) |format| {
            if (std.ascii.eqlIgnoreCase(ext[1..], @tagName(format))) return format;
        }
        return null;
    }
};

pub const Timeline = struct { rate: u32, length: usize };

pub const SourceInfo = struct {
    format: AudioFormat,
    kbps: u128,

    pub fn fromAudio(format: AudioFormat, bytes: usize, rate: u32, frames: usize) SourceInfo {
        const denominator = @as(u128, frames) * 1000;
        return .{ .format = format, .kbps = (@as(u128, bytes) * 8 * rate + denominator / 2) / denominator };
    }

    pub fn label(info: SourceInfo, buf: []u8) ![]const u8 {
        if (info.kbps == 0) return std.fmt.bufPrint(buf, "{s} <1 kbps", .{@tagName(info.format)});
        return std.fmt.bufPrint(buf, "{s} {d} kbps", .{ @tagName(info.format), info.kbps });
    }
};
