const std = @import("std");

// An attached binary item containing a valid stream of a different sample rate.
const value = "sample.mp3\x00" ++ @embedFile("mono.mp3").*;
const item = std.mem.toBytes(std.mem.nativeToLittle(u32, value.len)) ++ "\x02\x00\x00\x00" ++ "Sample\x00" ++ value;
const common = "APETAGEX" ++ "\xd0\x07\x00\x00" ++ std.mem.toBytes(std.mem.nativeToLittle(u32, item.len + 32)) ++ "\x01\x00\x00\x00";
const reserved: [8]u8 = @splat(0);
const header = common ++ "\x00\x00\x00\xa0" ++ reserved;
const footer = common ++ "\x00\x00\x00\x80" ++ reserved;
const standalone_footer = common ++ "\x00\x00\x00\x00" ++ reserved;
pub const id3v1 = "TAG" ++ @as([125]u8, @splat(0));

pub const ape = header ++ item ++ footer;
pub const ape_footer_only = item ++ standalone_footer;

const title = "TIT2\x00\x00\x00\x10\x00\x00\x03Evening session";
const comment = "COMM\x00\x00\x00\x7b\x00\x00\x03eng\x00TAG" ++ @as([115]u8, @splat(' '));
const body = title ++ comment;
const flags_size = [_]u8{ 4, 0, 0x10, 0, 0, body.len / 128, body.len % 128 };
pub const appended = "ID3" ++ flags_size ++ body ++ "3DI" ++ flags_size;

// Tag-wide escaping in v2.2 and v2.3 can insert bytes anywhere, including
// inside artwork that we skip. Their frame lengths are unescaped lengths.
const v22 = "PIC\x00\x00\x03" ++ "\x01\xff\x00\xe1" ++
    "TT2\x00\x00\x03" ++ "\x00\xff\x00\xe0" ++ "TP1\x00\x00\x02\x00A";
const v23 = "\x00\x00\x00\x06" ++ "\x00\x00\x00\x00\x00\x00" ++
    "APIC\x00\x00\x00\x03\x00\x00" ++ "\x01\xff\x00\xe1" ++
    "TIT2\x00\x00\x00\x03\x00\x00" ++ "\x00\xff\x00\xe0" ++ "TPE1\x00\x00\x00\x02\x00\x00\x00A";
// v2.4 records the on-disk length. This frame also has a data length indicator.
const v24 = "TIT2\x00\x00\x00\x08\x00\x03" ++ "\x00\x00\x00\x03" ++ "\x00\xff\x00\xe0" ++
    "TPE1\x00\x00\x00\x02\x00\x00\x00A";

fn escapedTag(comptime version: u8, comptime flags: u8, comptime frames: []const u8) []const u8 {
    // All four fixture bodies fit in one synchsafe size byte.
    return "ID3" ++ [_]u8{ version, 0, flags, 0, 0, 0, frames.len } ++ frames;
}

pub const unsynchronised = [_][]const u8{
    escapedTag(2, 0x80, v22), escapedTag(3, 0xc0, v23),
    escapedTag(4, 0, v24),    escapedTag(4, 0x80, v24),
};
