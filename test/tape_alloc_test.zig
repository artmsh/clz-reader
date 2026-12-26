//! Allocation shape of the sequential stage 1 (clz#567): `Tape.buildScratch`
//! counts first and allocates each column once at its final size, so a fresh
//! arena holds the tape and little else; transient block indexes stay on the
//! stack or in the scratch (ADR 0002 in docs/adr).
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const reader = @import("clz_reader");
const tape = reader.tape;
const Tape = tape.Tape;
const ti = reader.tape_index;
const corpus_lib = @import("corpus_lib.zig");
const alloc_lib = @import("alloc_lib.zig");

const SSSE3 = ti.Classifier.ssse3;
const CLASSIFIERS = .{ ti.Classifier.portable, ti.Classifier.native } ++ if (SSSE3 != void) .{SSSE3} else .{};

fn runs(comptime C: type) bool {
    return if (comptime C == SSSE3) ti.hasSsse3() else true;
}

/// Bytes the four columns of `t` hold.
fn columnBytes(t: Tape) usize {
    return t.tags.len * (@sizeOf(reader.lexer.TokenTag) + 2 * @sizeOf(u32)) + t.newlines.len * @sizeOf(u32);
}

/// Bytes `Out.initSized` asks for when building `src` into `t`: every column
/// at its count plus `SLACK`; for a source of one block, built uncounted, at
/// the worst case (a token and a newline per byte) plus `SLACK`.
fn reservedBytes(t: Tape, src: []const u8) usize {
    const token = @sizeOf(reader.lexer.TokenTag) + 2 * @sizeOf(u32);
    const slack = ti.SLACK * (token + @sizeOf(u32));
    if (blocksOf(src) > 1) return columnBytes(t) + slack;
    return (src.len + 1) * token + src.len * @sizeOf(u32) + slack;
}

fn blocksOf(src: []const u8) usize {
    return (src.len + 63) / 64;
}

fn expectEqualTapes(want: Tape, got: Tape) !void {
    try testing.expectEqualSlices(reader.lexer.TokenTag, want.tags, got.tags);
    try testing.expectEqualSlices(u32, want.starts, got.starts);
    try testing.expectEqualSlices(u32, want.ends, got.ends);
    try testing.expectEqualSlices(u32, want.newlines, got.newlines);
}

/// `src` built by classifier `C` through counting allocators: equal to the
/// scalar build; the long-lived side never holds more than the exactly sized
/// columns (so nothing regrew, and pass 2 emitted what pass 1 counted; one
/// block: the worst-case columns, see `reservedBytes`); the
/// scratch is used only past `STACK_LARGE` blocks, for the block indexes, and
/// freed.
fn checkExact(comptime C: type, src: []const u8) !void {
    if (!runs(C)) return;
    var want = try Tape.buildScalar(testing.allocator, src);
    defer want.deinit(testing.allocator);

    // Over an arena, as the reader's callers are: its shrinks are in place, so
    // `allocs` and `peak` see the build's own requests only.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var long: alloc_lib.Counting = .{ .child = arena.allocator() };
    var sc: alloc_lib.Counting = .{ .child = testing.allocator };
    const got = try ti.buildScratch(C, long.allocator(), sc.allocator(), src);
    try expectEqualTapes(want, got);

    // `tape.presize`, then tags, starts, ends, newlines.
    try testing.expectEqual(@as(usize, 5), long.allocs);
    try testing.expectEqual(reservedBytes(got, src), long.peak);
    try testing.expectEqual(columnBytes(got), long.live);
    try testing.expectEqual(@as(usize, 0), sc.live);
    if (blocksOf(src) <= ti.STACK_LARGE) {
        try testing.expectEqual(@as(usize, 0), sc.allocs);
    } else {
        try testing.expectEqual(@as(usize, 1), sc.allocs);
        try testing.expectEqual(blocksOf(src) * 48, sc.peak);
    }
}

fn checkExactAll(src: []const u8) !void {
    inline for (CLASSIFIERS) |C| try checkExact(C, src);
}

fn repeated(a: Allocator, unit: []const u8, len: usize) ![]u8 {
    const buf = try a.alloc(u8, len);
    for (buf, 0..) |*c, i| c.* = unit[i % unit.len];
    return buf;
}

test "tape alloc: dense sources are sized exactly at every length around a group of 8 and a block" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // One token per byte (`(`), per two bytes (hard zones: `#_`, `#(`), a
    // newline per byte, and atoms the scalar lexer splits inside a hard zone.
    const units = [_][]const u8{ "(", "()", "#_", "#(", "\n", "(\n", "1.2.3 ", "1a ", "a ", "\"s\" ", ";c\n", "\\( " };
    for (units) |unit| {
        var len: usize = 0;
        while (len <= 200) : (len += 1) {
            _ = arena.reset(.retain_capacity);
            try checkExactAll(try repeated(arena.allocator(), unit, len));
        }
    }
}

test "tape alloc: sources around the stack and scratch thresholds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const edges = [_]usize{ 64 * ti.STACK_SMALL, 64 * ti.STACK_LARGE };
    const units = [_][]const u8{ "(", "#_", "(foo :bar \"baz\" 1.5 nil)\n", " " };
    for (edges) |edge| {
        for (units) |unit| {
            for ([_]usize{ edge - 65, edge - 64, edge - 63, edge - 1, edge, edge + 1, edge + 63, edge + 64, edge + 65 }) |len| {
                _ = arena.reset(.retain_capacity);
                try checkExactAll(try repeated(arena.allocator(), unit, len));
            }
        }
    }
}

test "tape alloc: tokens open at EOF and the empty source" {
    for ([_][]const u8{ "", " ", "a", "(", "\"open", "#\"open", "\\", "; c", "abc\n\"x\ny", corpus_lib.strTimes("a ", 40) ++ "\"open\n" }) |src| {
        try checkExactAll(src);
    }
}

test "tape alloc: seeded random sources" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alphabet = "\"\\;#:'@^~`()[]{} \n\n\t\r,abcnilrue0123456789.-+/_?!*&%$=<>|\x0b\x1c\xe3\x80\x80\xc3";
    var prng = std.Random.DefaultPrng.init(0x567);
    const rng = prng.random();
    for (0..400) |_| {
        _ = arena.reset(.retain_capacity);
        const buf = try arena.allocator().alloc(u8, rng.intRangeAtMost(usize, 0, 9000));
        for (buf) |*c| c.* = alphabet[rng.uintLessThan(usize, alphabet.len)];
        try checkExactAll(buf);
    }
}

fn buildAndFree(a: Allocator, src: []const u8) !void {
    var t = try Tape.buildScratch(a, a, src);
    t.deinit(a);
}

test "tape alloc: build survives every allocation failure point, stack and scratch paths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try alloc_lib.checkAllAllocationFailures(buildAndFree, .{@as([]const u8, "(a \"s\" #(b) ;c\n 1.5)")});
    try alloc_lib.checkAllAllocationFailures(buildAndFree, .{@as([]const u8, try repeated(a, "(a #_b)\n", 64 * ti.STACK_SMALL + 100))});
    try alloc_lib.checkAllAllocationFailures(buildAndFree, .{@as([]const u8, try repeated(a, "(a #_b)\n", 64 * ti.STACK_LARGE + 100))});
}

const CorpusBuf = struct {
    a: Allocator,
    buf: std.ArrayListUnmanaged(u8) = .empty,
};

fn appendCb(ctx: *CorpusBuf, _: Allocator, _: []const u8, src: []const u8) anyerror!void {
    try ctx.buf.appendSlice(ctx.a, src);
    try ctx.buf.append(ctx.a, '\n');
}

/// The bench corpus: every file of both roots, each followed by `'\n'`.
fn loadCorpus(a: Allocator) ![]const u8 {
    var ctx: CorpusBuf = .{ .a = a };
    _ = try corpus_lib.walkCorpusWith(a, corpus_lib.SRC, &ctx, appendCb);
    _ = try corpus_lib.walkCorpusWith(a, corpus_lib.TESTS, &ctx, appendCb);
    return ctx.buf.items;
}

/// The acceptance bound of clz#567: the capacity of a fresh arena after the
/// build, over the bytes the tape's columns hold, is at most 1.3.
fn expectTight(arena: *const std.heap.ArenaAllocator, held: *const alloc_lib.Counting, t: Tape) !void {
    const need = columnBytes(t);
    const cap = arena.queryCapacity();
    if (cap * 10 > need * 13 or held.live * 10 > need * 13) {
        std.debug.print("arena capacity {d}, held {d}, tape columns {d}\n", .{ cap, held.live, need });
        return error.TestUnexpectedResult;
    }
    // One node: the columns were allocated once, into room made for all four.
    try testing.expectEqual(@as(usize, 1), held.allocs);
}

test "tape alloc: presize alone decides the node: without it the same columns take 2.4x" {
    // The control for the bound below: the same exact requests, one by one,
    // from a fresh arena (what `par_tape` does), land in three nodes.
    var held: alloc_lib.Counting = .{ .child = testing.allocator };
    var arena = std.heap.ArenaAllocator.init(held.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const nt: usize = 100_000;
    const nn: usize = 12_000;
    var toks: tape.TokenBuf = try .init(a, nt);
    _ = &toks;
    _ = try a.alloc(u32, nn);
    const need = nt * 9 + nn * 4;
    try testing.expect(arena.queryCapacity() * 10 > need * 20);

    var held2: alloc_lib.Counting = .{ .child = testing.allocator };
    var arena2 = std.heap.ArenaAllocator.init(held2.allocator());
    defer arena2.deinit();
    const a2 = arena2.allocator();
    try tape.presize(a2, nt, nn);
    var toks2: tape.TokenBuf = try .init(a2, nt);
    _ = &toks2;
    _ = try a2.alloc(u32, nn);
    try testing.expectEqual(@as(usize, 1), held2.allocs);
    try testing.expect(arena2.queryCapacity() * 100 <= need * 101);
}

test "tape alloc: a fresh arena holds at most 1.3x the tape after a sequential build (core.clj, corpus)" {
    var src_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer src_arena.deinit();
    const core = try corpus_lib.readFile(src_arena.allocator(), corpus_lib.CORE);
    const corpus = try loadCorpus(src_arena.allocator());
    // core.clj is the boot build and must stay on the stack path; the corpus
    // takes its block indexes from the scratch.
    try testing.expect(blocksOf(core) <= ti.STACK_LARGE);
    try testing.expect(blocksOf(corpus) > ti.STACK_LARGE);
    for ([_][]const u8{ core, corpus }) |src| {
        // What the arena takes from its child is what the process holds.
        var held: alloc_lib.Counting = .{ .child = testing.allocator };
        var sc: alloc_lib.Counting = .{ .child = testing.allocator };
        var arena = std.heap.ArenaAllocator.init(held.allocator());
        defer arena.deinit();
        const t = try Tape.buildScratch(arena.allocator(), sc.allocator(), src);
        try expectTight(&arena, &held, t);
        try testing.expectEqual(@as(usize, 0), sc.live);
        try testing.expect(t.len() > 10_000);
    }
}

test "tape alloc: with one allocator a large source leaves only its block indexes behind" {
    var src_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer src_arena.deinit();
    const corpus = try loadCorpus(src_arena.allocator());
    var held: alloc_lib.Counting = .{ .child = testing.allocator };
    var arena = std.heap.ArenaAllocator.init(held.allocator());
    defer arena.deinit();
    const t = try Tape.build(arena.allocator(), corpus);
    // Documented cost of `Tape.build` past `STACK_LARGE` blocks: the block
    // indexes (48 B per block) come first and stay; their node and the
    // tape's, each 1.5x what it was made for.
    const recs = blocksOf(corpus) * 48;
    try testing.expect(arena.queryCapacity() <= (recs * 3 / 2 + 256) * 5 / 2 + reservedBytes(t, corpus) + 256);
}

test "tape alloc: a source of one token per byte holds at most 1.3x its tape too" {
    // Code brackets, and the smallest source on the scratch path.
    for ([_]usize{ 4 << 10, 64 << 10, (ti.STACK_LARGE + 1) * 64 }) |len| {
        const src = try testing.allocator.alloc(u8, len);
        defer testing.allocator.free(src);
        for (src, 0..) |*c, i| c.* = "()[]"[i % 4];
        var held: alloc_lib.Counting = .{ .child = testing.allocator };
        var sc: alloc_lib.Counting = .{ .child = testing.allocator };
        var arena = std.heap.ArenaAllocator.init(held.allocator());
        defer arena.deinit();
        const t = try Tape.buildScratch(arena.allocator(), sc.allocator(), src);
        try testing.expectEqual(len + 1, t.len());
        try expectTight(&arena, &held, t);
        try testing.expectEqual(@as(usize, 0), sc.live);
    }
}
