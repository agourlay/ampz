const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.lang.Optimize, "optimize", "Optimization mode") orelse .safe;
    const module = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    module.addAnonymousImport("LICENSE", .{ .root_source_file = b.path("LICENSE") });
    const exe = b.addExecutable(.{ .name = "ampz", .root_module = module });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Open the music library").dependOn(&run.step);
    const test_step = b.step("test", "Run the tests");
    const filters = b.option([]const []const u8, "test-filter", "Run tests matching these substrings") orelse &.{};
    const replay = b.option([]const u8, "fuzz-replay", "Replay a saved Zig parser fuzz input");
    if (replay != null) {
        const filter = if (filters.len == 1) filters[0] else "";
        const name = std.mem.cutPrefix(u8, filter, "parser_fuzz.test.") orelse filter;
        for ([_][]const u8{ "fuzz WAV reader", "fuzz MP3 decoder", "fuzz MP3 file", "fuzz FLAC reader" }) |target_name| {
            if (std.mem.eql(u8, name, target_name)) break;
        } else {
            test_step.dependOn(&b.addFail("Replay requires one exact -Dtest-filter: fuzz WAV reader, fuzz MP3 decoder, fuzz MP3 file, or fuzz FLAC reader").step);
            return;
        }
    }
    const tests = b.addTest(.{ .root_module = module, .filters = filters });
    const run_tests = b.addRunArtifact(tests);
    if (replay) |path| {
        run_tests.addFileInput(b.graph.cwdRelativePath(path));
        run_tests.setEnvironmentVariable("AMPZ_FUZZ_REPLAY", path);
    } else run_tests.removeEnvironmentVariable("AMPZ_FUZZ_REPLAY");
    test_step.dependOn(&run_tests.step);
}
