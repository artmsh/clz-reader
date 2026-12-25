//! Bracket-pair table + top-level chunker (clz#456 part 5): `buildRanges`
//! equals `build`, pairs are correct, and every chunk cut is a legal top-level
//! boundary (checked against `Parser.topLevelBoundaries`).
const std = @import("std");
const testing = std.testing;
const reader = @import("clz_reader");
const Tape = reader.tape.Tape;
const Parser = reader.parser.Parser;
const pairs_mod = reader.pairs;
const chunker = reader.chunker;
const WorkPool = reader.work_pool.WorkPool;
const corpus_lib = @import("corpus_lib.zig");

const RANGE_COUNTS = [_]u32{ 1, 2, 3, 7, 64 };

fn isOpener(tag: reader.tape.TokenTag) bool {
    return switch (tag) {
        .lparen, .hash_fn, .lbracket, .lbrace, .hash_set => true,
        else => false,
    };
}

fn checkParity(a: std.mem.Allocator, src: []const u8, pool: ?*WorkPool) !void {
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var want = try pairs_mod.build(a, t);
    defer want.deinit(a);
    for (RANGE_COUNTS) |nr| {
        var got = try pairs_mod.buildRanges(a, t, nr, pool);
        defer got.deinit(a);
        try testing.expectEqual(want.balanced, got.balanced);
        try testing.expectEqual(want.has_err, got.has_err);
        if (want.balanced) {
            for (t.tags, want.pairs, got.pairs) |tag, w, g| {
                if (isOpener(tag)) try testing.expectEqual(w, g);
            }
        }
    }
}

fn parityCb(pool: ?*WorkPool, a: std.mem.Allocator, _: []const u8, src: []const u8) anyerror!void {
    try checkParity(a, src, pool);
}

test "pairs: buildRanges equals build (core.clj)" {
    const a = testing.allocator;
    const src = try corpus_lib.readFile(a, corpus_lib.CORE);
    defer a.free(src);
    try checkParity(a, src, null);
}

test "pairs: buildRanges equals build for every corpus file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = try corpus_lib.walkCorpusWith(a, corpus_lib.SRC, @as(?*WorkPool, null), parityCb);
    const m = try corpus_lib.walkCorpusWith(a, corpus_lib.TESTS, @as(?*WorkPool, null), parityCb);
    try testing.expect(n > 0 and m > 0);
}

test "pairs: buildRanges on a 3-worker pool equals build" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    const src = try corpus_lib.readFile(a, corpus_lib.CORE);
    defer a.free(src);
    try testing.expect(pool.tryAcquire());
    defer pool.release();
    try checkParity(a, src, pool);
}

test "pairs: 500 seeded random sources" {
    const a = testing.allocator;
    const alphabet = "()[]{}#{#( a\"x;\n";
    const seed: u64 = 0x456_05;
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var buf: [300]u8 = undefined;
    for (0..500) |k| {
        const len = rnd.uintLessThan(usize, 301);
        for (buf[0..len]) |*c| c.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
        checkParity(a, buf[0..len], null) catch |e| {
            std.debug.print("random source #{d} seed={d} len={d}: {s}\n", .{ k, seed, len, buf[0..len] });
            return e;
        };
    }
}

fn expectPairs(src: []const u8, comptime want: []const [2]u32) !void {
    const a = testing.allocator;
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var p = try pairs_mod.build(a, t);
    defer p.deinit(a);
    try testing.expect(p.balanced);
    for (want) |w| try testing.expectEqual(w[1], p.pairs[w[0]]);
    var q = try pairs_mod.buildRanges(a, t, 3, null);
    defer q.deinit(a);
    for (want) |w| try testing.expectEqual(w[1], q.pairs[w[0]]);
}

test "pairs: each opener points at its closer" {
    // ( a [ b { c } ] #{ d } #( e ) )   tokens 0..14, eof 15
    try expectPairs("(a [b {c}] #{d} #(e))", &.{
        .{ 0, 14 }, .{ 2, 7 }, .{ 4, 6 }, .{ 8, 10 }, .{ 11, 13 },
    });
}

test "pairs: unbalanced and error flags" {
    const a = testing.allocator;
    for ([_][]const u8{ "(]", "(()", ")" }) |src| {
        var t = try Tape.build(a, src);
        defer t.deinit(a);
        var p = try pairs_mod.build(a, t);
        defer p.deinit(a);
        try testing.expect(!p.balanced);
        var q = try pairs_mod.buildRanges(a, t, 2, null);
        defer q.deinit(a);
        try testing.expect(!q.balanced);
    }
    var t = try Tape.build(a, "\"unterminated");
    defer t.deinit(a);
    var p = try pairs_mod.build(a, t);
    defer p.deinit(a);
    try testing.expect(p.has_err);
}

/// Split `src` for each chunk count; assert tiling and that every `lo` is a
/// legal top-level boundary. Returns false (nothing checked) for unbalanced or
/// `.err` sources or ones `topLevelBoundaries` rejects; true when it ran fully.
/// With n == tokens and min_chunk 1 every legal boundary is a cut, so a
/// never-cutting chunker fails the `rs.len` lower bound below.
fn checkSplit(a: std.mem.Allocator, src: []const u8) !bool {
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var p = try pairs_mod.build(a, t);
    defer p.deinit(a);
    if (!p.balanced or p.has_err) return false;
    var bp = try Parser.initFromTape(a, a, t, .{ .read_eval = .pass });
    defer bp.deinit();
    var bounds: std.ArrayListUnmanaged(u32) = .empty;
    defer bounds.deinit(a);
    bp.topLevelBoundaries(&bounds) catch return false;
    const eof = t.len() - 1;
    for ([_]u32{ 2, 3, 7, 16, 64, t.len() }) |n| {
        const rs = try chunker.split(a, t, p.pairs, n, 1);
        defer a.free(rs);
        try testing.expect(rs.len >= 1 and rs.len <= @max(1, n));
        try testing.expectEqual(@as(u32, 0), rs[0].lo);
        try testing.expectEqual(eof, rs[rs.len - 1].hi);
        for (rs, 0..) |r, i| {
            if (i > 0) try testing.expectEqual(rs[i - 1].hi, r.lo);
            try testing.expect(std.sort.binarySearch(u32, bounds.items, r.lo, orderU32) != null);
        }
        if (n == t.len()) {
            // Cuts must exist: every depth-0 form that is not cut by a pending
            // prefix is a boundary, so at least half the boundaries are cuts.
            if (bounds.items.len >= 3) {
                try testing.expect(rs.len >= 2);
                try testing.expect(rs.len * 2 >= bounds.items.len - 1);
            }
        }
    }
    return true;
}

fn orderU32(key: u32, item: u32) std.math.Order {
    return std.math.order(key, item);
}

const SplitCount = struct { total: usize = 0, checked: usize = 0 };

fn splitCb(c: *SplitCount, a: std.mem.Allocator, _: []const u8, src: []const u8) anyerror!void {
    c.total += 1;
    if (try checkSplit(a, src)) c.checked += 1;
}

test "chunker: cuts are legal boundaries (core.clj)" {
    const a = testing.allocator;
    const src = try corpus_lib.readFile(a, corpus_lib.CORE);
    defer a.free(src);
    try testing.expect(try checkSplit(a, src));
}

test "chunker: cuts are legal boundaries for every corpus file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c: SplitCount = .{};
    _ = try corpus_lib.walkCorpusWith(a, corpus_lib.SRC, &c, splitCb);
    _ = try corpus_lib.walkCorpusWith(a, corpus_lib.TESTS, &c, splitCb);
    try testing.expect(c.checked > 0);
    try testing.expectEqual(c.total, c.checked); // corpus is all balanced/err-free
}

test "chunker: prefix and reader-conditional probes" {
    const a = testing.allocator;
    const probes = [_][]const u8{
        "^:m x",                "^{:a 1} (f)",      "#_ #_ a b",
        "'x",                   "`x",               "~x",
        "~@x",                  "@x",               "#'x",
        "#inst \"2020-01-01\"", "#:ns{:a 1}",       "#::{:a 1}",
        "#?@(:clj [a b])",      "#_ #?(:cljs x) y", "^:m #?(:cljs x) y",
        "' #?(:cljs x) y",      "#(+ %1 %5)",       "(Object.)",
        "a ; c\r\n b",          "## Inf",           "'## #_ a Inf",
        "#=x",                  "#=(f)",            "#= #_a #=1",
    };
    for (probes) |probe| {
        const src = try std.fmt.allocPrint(a, "(x) (x)\n{s}\n(x) (x)", .{probe});
        defer a.free(src);
        const ran = checkSplit(a, src) catch |e| {
            std.debug.print("probe failed: {s}\n", .{probe});
            return e;
        };
        if (!ran) std.debug.print("probe not checked: {s}\n", .{probe});
        try testing.expect(ran);

        // The four `(x)` pad forms are cut points: starts of the 2nd..4th pad.
        var t = try Tape.build(a, src);
        defer t.deinit(a);
        var pt = try pairs_mod.build(a, t);
        defer pt.deinit(a);
        const rs = try chunker.split(a, t, pt.pairs, t.len(), 1);
        defer a.free(rs);
        try testing.expect(rs.len >= 4);
        const eof = t.len() - 1;
        for ([_]u32{ 3, eof - 6, eof - 3 }) |want| {
            var found = false;
            for (rs) |r| found = found or r.lo == want;
            if (!found) std.debug.print("no cut at {d}: {s}\n", .{ want, probe });
            try testing.expect(found);
        }
    }
}

test "chunker: min_chunk respected except last" {
    const a = testing.allocator;
    const src = try corpus_lib.readFile(a, corpus_lib.CORE);
    defer a.free(src);
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var p = try pairs_mod.build(a, t);
    defer p.deinit(a);
    const rs = try chunker.split(a, t, p.pairs, 64, 256);
    defer a.free(rs);
    try testing.expect(rs.len > 1);
    for (rs[0 .. rs.len - 1]) |r| try testing.expect(r.hi - r.lo >= 256);
}

test "chunker: huge chunk request is clamped" {
    const a = testing.allocator;
    var t = try Tape.build(a, "(a) (b) c");
    defer t.deinit(a);
    var p = try pairs_mod.build(a, t);
    defer p.deinit(a);
    const rs = try chunker.split(a, t, p.pairs, std.math.maxInt(u32), 1);
    defer a.free(rs);
    try testing.expect(rs.len <= t.len());
}
