//! The frozen test corpus: `test/corpus/`, a snapshot of clz's embedded
//! stdlib (`src/clj`) and its `.clj` test suite (`test/clojure`) as of the
//! day the reader left the clz repository. Frozen on purpose: tests assert
//! file counts and whole-corpus properties, and a reader change must be
//! judged against input that did not move with it. Paths are relative to
//! the package root, which the build sets as the tests' working directory.
const std = @import("std");

pub const ROOT = "test/corpus/";
/// The largest single file: the clz core library.
pub const CORE = ROOT ++ "src/clj/clz/core.clj";
/// The two corpus trees, as the tests name them.
pub const SRC = ROOT ++ "src/clj";
pub const TESTS = ROOT ++ "test/clojure";
/// `.clj`/`.cljc` files under `SRC` and `TESTS` together.
pub const FILES: usize = 94;

/// `s` repeated `n` times, at comptime (Zig 0.17 removed `s ** n`).
pub fn strTimes(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const S = struct {
        const v: [s.len * n]u8 = if (s.len == 1) @splat(s[0]) else blk: {
            @setEvalBranchQuota(10 * n + 1000);
            var out: [s.len * n]u8 = undefined;
            for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
            break :blk out;
        };
    };
    return &S.v;
}

pub fn readFile(a: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(16 << 20));
}

/// Calls `f(ctx, per_file_arena, path, source)` for every `.clj`/`.cljc`
/// file under `root`; returns how many. Sources are read into `a`.
pub fn walkCorpusWith(a: std.mem.Allocator, root: []const u8, ctx: anytype, comptime f: fn (@TypeOf(ctx), std.mem.Allocator, []const u8, []const u8) anyerror!void) !usize {
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var count: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        const ext_ok = std.mem.endsWith(u8, entry.basename, ".clj") or std.mem.endsWith(u8, entry.basename, ".cljc");
        if (!ext_ok) continue;
        const path = try std.fs.path.join(a, &.{ root, entry.path });
        const src = try readFile(a, path);
        var per_file = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer per_file.deinit();
        try f(ctx, per_file.allocator(), path, src);
        count += 1;
    }
    return count;
}
