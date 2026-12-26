//! Parallel stage 1 (clz#478): `par_tape.buildTuned` must equal the scalar
//! reference build (tags, starts, ends, newlines) for every input and every
//! split layout, including splits inside strings, regexes and hard zones.
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const reader = @import("clz_reader");
const os = @import("os_lib.zig");
const Tape = reader.tape.Tape;
const pt = reader.par_tape;
const WorkPool = reader.work_pool.WorkPool;
const corpus_lib = @import("corpus_lib.zig");
const qb = @import("quote_blocks_lib.zig");

/// A range per ~64 bytes, split at any valid newline (not only `\n(`).
const SMALL: pt.Tuning = .{ .min_bytes = 0, .min_range = 64, .ranges = 0xFFFF, .prefer_paren = false };
/// A split at every valid newline.
const EVERY: pt.Tuning = .{ .min_bytes = 0, .min_range = 1, .ranges = 0xFFFF, .prefer_paren = false };

fn eqlTape(want: Tape, got: Tape) bool {
    return std.mem.eql(reader.lexer.TokenTag, want.tags, got.tags) and
        std.mem.eql(u32, want.starts, got.starts) and
        std.mem.eql(u32, want.ends, got.ends) and
        std.mem.eql(u32, want.newlines, got.newlines);
}

/// Sums of `Stats` over many builds.
const Tally = struct {
    builds: u32 = 0,
    ranges: u32 = 0,
    resumed: u32 = 0,
    redone: u32 = 0,

    fn add(self: *Tally, s: pt.Stats) void {
        self.builds += 1;
        self.ranges += s.ranges;
        self.resumed += s.resumed;
        self.redone += s.redone;
    }
};

/// Builds `src` both ways and compares; returns the parallel build's stats.
fn check(a: Allocator, pool: *WorkPool, src: []const u8, tuning: pt.Tuning) !pt.Stats {
    var want = try Tape.buildScalar(a, src);
    defer want.deinit(a);
    var stats: pt.Stats = undefined;
    var got = try pt.buildTuned(a, a, src, pool, tuning, &stats);
    defer got.deinit(a);
    if (!eqlTape(want, got)) {
        std.debug.print("par tape mismatch ({d} ranges) for src {any}\n", .{ stats.ranges, src[0..@min(src.len, 400)] });
        return error.TestExpectedEqual;
    }
    return stats;
}

const CorpusBuf = struct {
    a: Allocator,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    files: std.ArrayListUnmanaged([]const u8) = .empty,
};

fn appendCb(ctx: *CorpusBuf, _: Allocator, _: []const u8, src: []const u8) anyerror!void {
    try ctx.buf.appendSlice(ctx.a, src);
    try ctx.buf.append(ctx.a, '\n');
    try ctx.files.append(ctx.a, src);
}

/// The bench corpus (every file of both roots, each followed by `'\n'`) and
/// its files. Owned by `a`.
fn loadCorpus(a: Allocator) !CorpusBuf {
    var ctx: CorpusBuf = .{ .a = a };
    _ = try corpus_lib.walkCorpusWith(a, corpus_lib.SRC, &ctx, appendCb);
    _ = try corpus_lib.walkCorpusWith(a, corpus_lib.TESTS, &ctx, appendCb);
    return ctx;
}

test "par_tape: corpus and core.clj with default tuning equal the scalar build" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    const corpus = try loadCorpus(arena.allocator());
    const core = try corpus_lib.readFile(arena.allocator(), corpus_lib.CORE);
    for ([_][]const u8{ corpus.buf.items, core }) |src| {
        const s = try check(testing.allocator, pool, src, .{});
        try testing.expectEqual(pt.Fallback.none, s.fallback);
        try testing.expect(s.ranges >= 2);
    }
}

test "par_tape: every corpus file, small ranges and a split at every newline" {
    var corpus_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer corpus_arena.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    const corpus = try loadCorpus(corpus_arena.allocator());
    var t: Tally = .{};
    for (corpus.files.items) |src| {
        _ = arena.reset(.retain_capacity);
        t.add(try check(a, pool, src, SMALL));
        t.add(try check(a, pool, src, EVERY));
    }
    // Coverage: splits happened, and docstrings spanning a split were resumed.
    try testing.expect(corpus.files.items.len > 50);
    try testing.expect(t.ranges > 10_000);
    try testing.expect(t.resumed > 100);
}

/// Sources whose splits (at every newline) land in every kind of zone.
const adversarial = [_][]const u8{
    // a docstring with `\n(` lines spanning splits
    "(defn f\n  \"doc\n(not code)\n(still doc\"\n  [x] x)\n(g)\n",
    // a regex spanning splits: a string region, resumed like a string
    "(re-find #\"a\n(b\n(c\" s)\n(d)\n",
    "#\"x\n\n\n\"\n(y)\n",
    // the same with its `#` at bit 63: a hard zone runs past the splits
    corpus_lib.strTimes(" ", 63) ++ "#\"a\n(b\n(c\" s)\n(d)\n",
    // a range starting at bit 63 with a regex hard zone
    corpus_lib.strTimes(" ", 62) ++ "\n#\"s\n\n\"\n(b)\n",
    // `\` + newline: a character literal (not a split)
    "(a \\\n)\n(b)\n",
    "\\\n(x)\n",
    // `\` + newline inside a string: an escape (not a split)
    "\"a\\\n(b\"\n(c)\n",
    // a string escape then a newline split
    "\"a\\\\\"\n(b)\n",
    // `\"` character literal, then splits
    "(\\\" x)\n(y)\n\"z\n\"\n",
    // an unterminated string running to EOF over many splits
    "(a)\n\"unterminated\n(b)\n(c)\n(d)\n",
    "(a)\n#\"unterminated regex\n(b)\n(c)\n",
    // a lone `\` as the last byte, after splits
    "(a)\n(b)\n\\",
    // whitespace-only and empty ranges
    "   \n\n\n  \t \n,\n",
    "\n\n\n\n",
    // comments holding quotes and backslashes
    "; \" not a string\n(x)\n; \\\n(y \"s\n\")\n",
    // discard and reader forms across lines
    "#_\n(a)\n#_\n\"s\n\"\n#?(:clj\n1\n:cljs 2)\n",
    // tokens touching the newline on both sides
    "abc\ndef\n:k\n::k\n~@x\n12\n-1\nnil\ntrue\nfalse\n",
    // a hard zone ending right at a newline
    "#{}\n#(x)\n#'v\n##Inf\n",
    // forms the index reads inline (clz#469), next to splits
    "#_\n-1\n+2\n1.5\n-3.\n#'a/b\n#?@(:clj\n[1])\n##-Inf\n#_ #_ a b\nc\n",
    // CR LF line ends
    "(a)\r\n\"b\r\n\"\r\n(c)\r\n",
};

fn repeat(a: Allocator, parts: []const []const u8, n: usize) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(a);
    for (0..n) |_| for (parts) |p| try buf.appendSlice(a, p);
    return buf.toOwnedSlice(a);
}

test "par_tape: adversarial splits inside strings, regexes, chars and hard zones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    var t: Tally = .{};
    for (adversarial) |src| t.add(try check(a, pool, src, EVERY));
    // Long zones spanning many ranges: resume cascades (a string, a regex)
    // and a hard zone passing through whole ranges (a regex whose `#` is at
    // bit 63), at both split densities.
    t.add(try check(a, pool, try repeat(a, &.{ "\"", try repeat(a, &.{"(a)\n"}, 3000), "\"\n(b)\n" }, 1), SMALL));
    t.add(try check(a, pool, try repeat(a, &.{ "#\"", try repeat(a, &.{"x\n"}, 3000), "\"\n(z)\n" }, 1), SMALL));
    const edge_regex = try repeat(a, &.{ corpus_lib.strTimes(" ", 63) ++ "#\"", try repeat(a, &.{"x\n"}, 3000), "\"\n(z)\n" }, 1);
    t.add(try check(a, pool, edge_regex, SMALL));
    t.add(try check(a, pool, edge_regex, EVERY));
    // Dense tokens (1 per byte) overflow the speculative slab: redone.
    t.add(try check(a, pool, try repeat(a, &.{"()()()()()()()()()()()()()()()()()()()()()()()()()()()()()()()\n"}, 400), SMALL));
    // Many adversarial sources back to back, at both split densities.
    const joined = try repeat(a, &adversarial, 20);
    t.add(try check(a, pool, joined, SMALL));
    t.add(try check(a, pool, joined, EVERY));
    try testing.expect(t.resumed > 0);
    try testing.expect(t.redone > 0);
    // Some splits were clean (kept speculative output).
    try testing.expect(t.ranges > t.builds + t.resumed + t.redone);
}

test "par_tape: after a resumed range, clean splits keep their speculative ranges" {
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    // Only the split inside the string is dirty: one range is resumed.
    const s = try check(testing.allocator, pool, "(a)\n\"s\n\"\n(b)\n(c)\n(d)\n(e)\n", EVERY);
    try testing.expectEqual(@as(u32, 7), s.ranges); // no split after the last newline
    try testing.expectEqual(@as(u32, 1), s.resumed);
    try testing.expectEqual(@as(u32, 0), s.redone);
    // Same after a regex (a string region) spanning two splits: two ranges
    // resumed.
    const r = try check(testing.allocator, pool, "(a)\n#\"s\n\n\"\n(b)\n(c)\n(d)\n", EVERY);
    try testing.expectEqual(@as(u32, 2), r.resumed);
    // And after a regex hard zone (`#` at bit 63) running past two splits:
    // the first resumed range is passed through, the second relexed.
    const z = try check(testing.allocator, pool, corpus_lib.strTimes(" ", 63) ++ "#\"s\n\n\"\n(b)\n(c)\n(d)\n", EVERY);
    try testing.expectEqual(@as(u32, 1), z.resumed);
    try testing.expectEqual(@as(u32, 1), z.passed);
    try testing.expectEqual(@as(u32, 0), z.redone);
}

test "par_tape: transient state goes to the scratch, freed whole; a passed range allocates nothing" {
    const alloc_lib = @import("alloc_lib.zig");
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    const Run = struct { allocs: usize, stats: pt.Stats };
    const run = struct {
        fn f(p: *WorkPool, src: []const u8) !Run {
            var sc: alloc_lib.Counting = .{ .child = testing.allocator };
            var long: alloc_lib.Counting = .{ .child = testing.allocator };
            var stats: pt.Stats = undefined;
            var t = try pt.buildTuned(long.allocator(), sc.allocator(), src, p, EVERY, &stats);
            // The tape alone stays in `long`: tags, starts, ends, newlines.
            try testing.expectEqual(@as(usize, 4), long.allocs);
            t.deinit(long.allocator());
            try testing.expectEqual(@as(usize, 0), sc.live);
            try testing.expectEqual(@as(usize, 0), long.live);
            return .{ .allocs = sc.allocs, .stats = stats };
        }
    }.f;
    // Same ranges; the second's zone covers one more range whole.
    const one = try run(pool, corpus_lib.strTimes(" ", 63) ++ "#\"s\n\"\n(b)\n(c)\n(d)\n");
    const two = try run(pool, corpus_lib.strTimes(" ", 63) ++ "#\"s\n\n\"\n(b)\n(c)\n(d)\n");
    try testing.expectEqual(one.stats.passed + 1, two.stats.passed);
    try testing.expectEqual(one.stats.resumed, two.stats.resumed);
    // One more range, but no more allocations: passing it lexes nothing.
    try testing.expectEqual(one.stats.ranges + 1, two.stats.ranges);
    try testing.expectEqual(one.allocs, two.allocs);
}

test "par_tape: seeded random sources, a split at every newline" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    // Newline-heavy, with `(` after newlines so `\n(` splits happen too.
    const alphabet = "\"\\;#:'@^~`()[]{} \n\n\n\n(\n(\t\r,abcnilrue0123456789.-+/_?!*&%$=<>|\x0b\x1c\xe3\x80\x80\xc3";
    var prng = std.Random.DefaultPrng.init(0x478);
    const rng = prng.random();
    var t: Tally = .{};
    for (0..600) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const buf = try a.alloc(u8, rng.intRangeAtMost(usize, 1, 700));
        for (buf) |*c| c.* = alphabet[rng.uintLessThan(usize, alphabet.len)];
        t.add(try check(a, pool, buf, EVERY));
        t.add(try check(a, pool, buf, .{ .min_bytes = 0, .min_range = 1, .ranges = 0xFFFF, .prefer_paren = true }));
    }
    try testing.expect(t.resumed > 100);
}

test "par_tape: quote-only block regimes, a split at every newline (clz#470)" {
    // Ranges ending and resuming mid-block, inside and outside strings, over
    // blocks resolved by the prefix xor. `CLZ_FUZZ_470=N` runs N sources.
    const long: ?usize = blk: {
        const v = os.getenvOwned(testing.allocator, "CLZ_FUZZ_470") catch |e| switch (e) {
            error.EnvironmentVariableNotFound => break :blk null,
            else => return e,
        };
        defer testing.allocator.free(v);
        break :blk try std.fmt.parseInt(usize, v, 10);
    };
    const n = long orelse 400;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    var prng = std.Random.DefaultPrng.init(0x470);
    const rng = prng.random();
    var buf: [7 * 64]u8 = undefined;
    var t: Tally = .{};
    for (0..n) |_| {
        _ = arena.reset(.retain_capacity);
        const src = qb.generate(rng, &buf, rng.intRangeAtMost(usize, 1, 6));
        t.add(try check(arena.allocator(), pool, src, EVERY));
        t.add(try check(arena.allocator(), pool, src, SMALL));
    }
    if (long != null) std.debug.print("par_tape (clz#470): {d} sources, {d} builds, {d} ranges, {d} resumed, {d} redone\n", .{ n, t.builds, t.ranges, t.resumed, t.redone });
    try testing.expect(t.resumed > n / 4);
}

test "par_tape: fallback reasons" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    const big = try repeat(a, &.{"(defn f [x] (inc x))\n"}, 5000); // 105 KB
    defer a.free(big);
    const one_line = try repeat(a, &.{"(x) "}, 20_000); // no newline: no split
    defer a.free(one_line);

    var stats: pt.Stats = undefined;
    var no_pool = try pt.buildTuned(a, a, big, null, .{}, &stats);
    no_pool.deinit(a);
    try testing.expectEqual(pt.Fallback.no_pool, stats.fallback);
    try testing.expectEqual(pt.Fallback.below_threshold, (try check(a, pool, "(a)\n(b)\n", .{})).fallback);
    try testing.expectEqual(pt.Fallback.one_range, (try check(a, pool, one_line, .{})).fallback);
    {
        try testing.expect(pool.tryAcquire());
        defer pool.release();
        try testing.expectEqual(pt.Fallback.busy, (try check(a, pool, big, .{})).fallback);
    }
    const s = try check(a, pool, big, .{});
    try testing.expectEqual(pt.Fallback.none, s.fallback);
    try testing.expectEqual(@as(u32, 0), s.resumed + s.redone);
}

test "par_tape: never more ranges than asked for" {
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    // Uncapped, want 3 gives 4 ranges: step = floor(5 / 3) = 1, and each
    // search restarts at the split's `\n`.
    for ([_]u32{ 2, 3, 4 }) |want| {
        const s = try check(testing.allocator, pool, "\n\n\n\n\n", .{ .min_bytes = 0, .min_range = 1, .ranges = want, .prefer_paren = false });
        try testing.expectEqual(pt.Fallback.none, s.fallback);
        try testing.expect(s.ranges >= 2 and s.ranges <= want);
    }
}

/// Fails exactly one allocation (index `fail_index`); every other one goes
/// to `testing.allocator`, so a fallback can recover.
const OneShotFail = struct {
    fail_index: usize,
    index: usize = 0,
    induced: bool = false,

    fn allocator(self: *OneShotFail) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *OneShotFail = @ptrCast(@alignCast(ctx));
        defer self.index += 1;
        if (self.index == self.fail_index) {
            self.induced = true;
            return null;
        }
        return testing.allocator.rawAlloc(len, al, ra);
    }
    fn resize(_: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) bool {
        return testing.allocator.rawResize(m, al, n, ra);
    }
    fn remap(_: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        return testing.allocator.rawRemap(m, al, n, ra);
    }
    fn free(_: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        testing.allocator.rawFree(m, al, ra);
    }
};

/// Fails each allocation index in turn: a failure on the parallel path falls
/// back to `Tape.build` (`.oom`), one in the fallback surfaces as
/// `error.OutOfMemory`; a completed build equals the scalar one; leaks are
/// caught by `testing.allocator`. Returns how many failures were absorbed.
fn sweep(pool: *WorkPool, src: []const u8, tuning: pt.Tuning) !usize {
    var want = try Tape.buildScalar(testing.allocator, src);
    defer want.deinit(testing.allocator);
    var absorbed: usize = 0;
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa: OneShotFail = .{ .fail_index = i };
        var stats: pt.Stats = undefined;
        if (pt.buildTuned(fa.allocator(), fa.allocator(), src, pool, tuning, &stats)) |got_c| {
            var got = got_c;
            defer got.deinit(testing.allocator);
            try testing.expect(eqlTape(want, got));
            if (!fa.induced) break;
            try testing.expectEqual(pt.Fallback.oom, stats.fallback);
            absorbed += 1;
        } else |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            try testing.expect(fa.induced);
        }
    }
    try testing.expect(i > 0);
    return absorbed;
}

test "par_tape: allocation-failure sweep, clean and resumed ranges" {
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    const core = try corpus_lib.readFile(testing.allocator, corpus_lib.CORE);
    defer testing.allocator.free(core);
    var tuning = SMALL;
    tuning.min_range = 4096;
    try testing.expect(try sweep(pool, core, tuning) > 0);
    // Resumed (caller-relexed) ranges own caller allocations too.
    try testing.expect(try sweep(pool, "(a)\n\"s\n(b)\n(c)\n\"\n(d)\n#\"r\n(e)\n\"\n(f)\n", EVERY) > 0);
}

test "par_tape: 65,535 bytes are lexed on the caller, 65,536 on the pool" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    const src = try repeat(a, &.{"(ab)\n(c)"}, 8 << 10);
    defer a.free(src);
    try testing.expectEqual(@as(usize, 65_536), src.len);
    try testing.expectEqual(pt.Fallback.below_threshold, (try check(a, pool, src[0..65_535], .{})).fallback);
    try testing.expectEqual(pt.Fallback.none, (try check(a, pool, src, .{})).fallback);
}

test "par_tape: a source of 2^32 - 1 bytes is refused before a byte is read" {
    const pool = try WorkPool.create(testing.allocator, 1);
    defer pool.destroy(testing.allocator);
    const one = [_]u8{'x'};
    // As in tape_test: only the length is looked at.
    const p: [*]const u8 = &one;
    try testing.expectError(error.SourceTooLarge, pt.build(testing.allocator, testing.allocator, p[0..std.math.maxInt(u32)], pool));
}

test "par_tape: an allocator for each role: each gets its own blocks back, whichever allocation fails" {
    const alloc_lib = @import("alloc_lib.zig");
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    // Clean and resumed ranges, one passed through, and dense ones redone.
    const src = corpus_lib.strTimes(" ", 63) ++ "#\"s\n\n\"\n(b)\n\"c\nd\"\n(e)\n" ++ corpus_lib.strTimes("()", 64) ++ "\n(f)\n";
    var want = try Tape.buildScalar(testing.allocator, src);
    defer want.deinit(testing.allocator);
    for ([_]bool{ true, false }) |fail_long| for ([_]bool{ false, true }) |all_after| {
        var i: usize = 0;
        while (true) : (i += 1) {
            var fail: alloc_lib.FailAt = .{ .at = i, .all_after = all_after };
            // Their free of a block that is not theirs panics.
            var long: alloc_lib.LifoCheck = .{ .child = if (fail_long) fail.allocator() else testing.allocator };
            defer long.deinit();
            var scratch: alloc_lib.LifoCheck = .{ .child = if (fail_long) testing.allocator else fail.allocator() };
            defer scratch.deinit();
            var stats: pt.Stats = undefined;
            if (pt.buildTuned(long.allocator(), scratch.allocator(), src, pool, EVERY, &stats)) |got_c| {
                var got = got_c;
                try testing.expect(eqlTape(want, got));
                try testing.expectEqual(if (fail.induced) pt.Fallback.oom else .none, stats.fallback);
                got.deinit(long.allocator());
            } else |e| {
                try testing.expectEqual(error.OutOfMemory, e);
                // The scratch is for the parallel path; the sequential one has the stack for a source this short.
                try testing.expect(fail_long and all_after);
            }
            try testing.expectEqual(@as(usize, 0), long.blocks.items.len);
            try testing.expectEqual(@as(usize, 0), scratch.blocks.items.len);
            if (!fail.induced) break;
        }
        try testing.expect(i >= 4);
    };
}

fn cpuNs() u64 {
    var ts: std.c.timespec = undefined;
    std.debug.assert(std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) == 0);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

test "par_tape: one string or regex over every split costs the caller time linear in its length" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    const tuning: pt.Tuning = .{ .min_bytes = 0, .min_range = 512, .ranges = 0xFFFF };
    for ([_][3][]const u8{ .{ "\"", "(a) ; b\n", "\"" }, .{ "#\"", "(a \\\" b\n", "\"" } }) |parts| {
        var tries: u32 = 0;
        // Another process can only add time: the least of three.
        while (true) : (tries += 1) {
            var times: [2]u64 = undefined;
            for (&times, [_]usize{ 64 << 10, 512 << 10 }) |*time, len| {
                const body = try repeat(testing.allocator, parts[1..2], len / parts[1].len);
                defer testing.allocator.free(body);
                const src = try std.mem.concat(testing.allocator, u8, &.{ parts[0], body, parts[2] });
                defer testing.allocator.free(src);
                var stats: pt.Stats = undefined;
                const t0 = cpuNs();
                var got = try pt.buildTuned(testing.allocator, testing.allocator, src, pool, tuning, &stats);
                time.* = cpuNs() - t0;
                defer got.deinit(testing.allocator);
                try testing.expect(stats.resumed + stats.passed > len / 1024);
                try testing.expectEqual(@as(usize, 2), got.tags.len);
            }
            // Eight times the length: 8 when linear, 64 when each split starts over.
            if (times[1] < 24 * times[0]) break;
            if (tries == 2) {
                std.debug.print("{s}{s}...: {d} us, then {d} us\n", .{ parts[0], parts[1], times[0] / 1000, times[1] / 1000 });
                return error.TestUnexpectedResult;
            }
        }
    }
}
