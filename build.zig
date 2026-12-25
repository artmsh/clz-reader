const std = @import("std");

/// A new `test/*_test.zig` runs only once listed here.
const test_files = [_][]const u8{
    "test/cond_test.zig",
    "test/reader_behavior_test.zig",
    "test/jvm_reader_test.zig",
    "test/tape_test.zig",
    "test/tape_index_test.zig",
    "test/tape_alloc_test.zig",
    "test/work_pool_test.zig",
    "test/pairs_chunker_test.zig",
    "test/parse_range_test.zig",
    "test/par_tape_test.zig",
    "test/par_parse_test.zig",
    "test/form_tracker_test.zig",
    "test/reader_sim_test.zig",
    "test/parinfer_test.zig",
    "test/running_sim_test.zig",
    "test/stream_test.zig",
    "test/ownership_test.zig",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("clz_reader", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run the reader tests");
    const corpus = corpusFiles(b) catch |err| std.debug.panic("test/corpus: {t}", .{err});
    for (test_files) |test_file| {
        const test_mod = b.createModule(.{
            .root_source_file = b.path(test_file),
            .target = target,
            .optimize = optimize,
            // The tests read the environment through libc (`test/os_lib.zig`).
            .link_libc = true,
        });
        test_mod.addImport("clz_reader", mod);
        const t = b.addTest(.{ .root_module = test_mod });
        const run_t = b.addRunArtifact(t);
        // The corpus is addressed relative to the package root.
        run_t.setCwd(b.path("."));
        for (corpus) |file| run_t.addFileInput(b.path(file));
        test_step.dependOn(&run_t.step);
        if (std.mem.eql(u8, test_file, "test/reader_behavior_test.zig")) {
            b.step("test-reader-behavior", "Run syntax-level reader behavior tests").dependOn(&run_t.step);
        }
        if (std.mem.eql(u8, test_file, "test/work_pool_test.zig")) {
            // Own run step, never cached: the park/wake stress is meant to be
            // re-run in a loop (clz#474).
            const run_wp = b.addRunArtifact(t);
            run_wp.has_side_effects = true;
            b.step("test-work-pool", "Run the WorkPool tests, uncached (stress loops)").dependOn(&run_wp.step);
        }
    }

    // Stage-1 differential fuzzer (clz#471). Safe whatever `optimize`
    // says, and optimize is per module, so it gets its own reader module:
    // `zig build fuzz-tape -- [--cases N] [--seed S] [--fault PLANE|all]`.
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("test/tape_fuzz.zig"),
        .target = target,
        .optimize = .safe,
    });
    fuzz_mod.addImport("clz_reader", b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .safe,
    }));
    const fuzz_exe = b.addExecutable(.{ .name = "fuzz-tape", .root_module = fuzz_mod });
    const fuzz_run = b.addRunArtifact(fuzz_exe);
    fuzz_run.addPassthruArgs();
    b.step("fuzz-tape", "Differential stage-1 fuzzer vs Tape.buildScalar (safe)").dependOn(&fuzz_run.step);
}

/// The files under `test/corpus`. The tests read them at run time, so without
/// them as inputs a changed corpus would be answered from the cache, and
/// without the directories as inputs of this script a file added to it.
fn corpusFiles(b: *std.Build) ![]const []const u8 {
    const io = b.graph.io;
    const arena = b.graph.arena;
    var dir = b.root.openDir(io, "test/corpus", .{ .iterate = true }) catch |err| switch (err) {
        // As a dependency the package comes without its tests.
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);
    b.dependOnDirectoryContents(b.path("test/corpus"));
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var files: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        const path = b.pathJoin(&.{ "test/corpus", entry.path });
        switch (entry.kind) {
            .file => try files.append(arena, path),
            .directory => b.dependOnDirectoryContents(b.path(path)),
            else => {},
        }
    }
    return files.items;
}
