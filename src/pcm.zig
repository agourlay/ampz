const std = @import("std");

pub const SampleFormat = enum(u8) {
    s16le = 3,
    float32le = 5,

    pub fn bytesPerSample(f: SampleFormat) usize {
        return switch (f) {
            .s16le => 2,
            .float32le => 4,
        };
    }
};

pub fn encode(format: SampleFormat, volume: usize, samples: []const i32, out: []u8) []const u8 {
    const bytes = out[0 .. samples.len * format.bytesPerSample()];
    switch (format) {
        .s16le => for (samples, 0..) |sample, i| {
            const scaled = @divTrunc(sample * @as(i32, @intCast(volume)), 100);
            std.mem.writeInt(i16, bytes[i * 2 ..][0..2], @intCast(scaled), .little);
        },
        .float32le => {
            // Every signed 24-bit sample divided by 2^23 is exactly representable at unity gain.
            const gain = @as(f64, @floatFromInt(volume)) / (100.0 * 8388608.0);
            for (samples, 0..) |sample, i| {
                const scaled: f32 = @floatCast(@as(f64, @floatFromInt(sample)) * gain);
                std.mem.writeInt(u32, bytes[i * 4 ..][0..4], @bitCast(scaled), .little);
            }
        },
    }
    return bytes;
}
