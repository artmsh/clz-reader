//! Parallel stage-2 parse (clz#456 part 5): `par_parse.parseAllAstPar` must be
//! element-wise equal to sequential `Parser.parseAllAst` over every AST table,
//! and on a parse error must report the sequential `Diagnostic`. Ported from
//! the spike's `bench/par_check.zig` (archived spike, not in repo).
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const clz = @import("clz");
const ast = clz.ast;
const Tape = clz.tape.Tape;
const Parser = clz.parser.Parser;
const Diagnostic = clz.parser.Diagnostic;
const Options = clz.parser.Options;
const ParseError = clz.parser.ParseError;
const pp = clz.par_parse;
const WorkPool = clz.work_pool.WorkPool;
const o = @import("reader_grammar_oracle_lib.zig");

/// Differential configuration: every split point legal, every tape parallel.
const DIFF_TUNING: pp.Tuning = .{ .min_tokens = 0, .min_chunk = 1 };
const N_FALLBACK = std.enums.values(pp.Fallback).len;

// ---------------------------------------------------------------------------
// Comparison

fn eqlStrTable(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

/// Number of differing elements/tables (0 = identical). Nodes: tag, all six
/// span fields, payload. Floats by bit pattern; string-like tables by content.
fn diff(x: *const ast.Ast, y: *const ast.Ast) u64 {
    var d: u64 = 0;
    if (x.nodes.items.len != y.nodes.items.len) d += 1 else for (x.nodes.items, y.nodes.items) |a, b| {
        if (a.tag != b.tag or a.payload != b.payload or !std.meta.eql(a.span, b.span)) d += 1;
    }
    if (!std.mem.eql(u32, x.root_ids.items, y.root_ids.items)) d += 1;
    if (!std.mem.eql(u32, x.child_ids.items, y.child_ids.items)) d += 1;
    if (x.ranges.items.len != y.ranges.items.len) d += 1 else for (x.ranges.items, y.ranges.items) |a, b| {
        if (a.start != b.start or a.len != b.len) d += 1;
    }
    if (!std.mem.eql(i64, x.integers.items, y.integers.items)) d += 1;
    if (x.floats.items.len != y.floats.items.len) d += 1 else for (x.floats.items, y.floats.items) |a, b| {
        if (@as(u64, @bitCast(a)) != @as(u64, @bitCast(b))) d += 1;
    }
    if (!std.mem.eql(u21, x.characters.items, y.characters.items)) d += 1;
    if (!std.mem.eql(bool, x.booleans.items, y.booleans.items)) d += 1;
    if (x.ratios.items.len != y.ratios.items.len) d += 1 else for (x.ratios.items, y.ratios.items) |a, b| {
        if (a.numerator != b.numerator or a.denominator != b.denominator) d += 1;
    }
    if (!eqlStrTable(x.strings.items, y.strings.items)) d += 1;
    if (!eqlStrTable(x.regexes.items, y.regexes.items)) d += 1;
    if (!eqlStrTable(x.big_ints.items, y.big_ints.items)) d += 1;
    if (!eqlStrTable(x.big_decimals.items, y.big_decimals.items)) d += 1;
    if (!eqlStrTable(x.symbols.items, y.symbols.items)) d += 1;
    if (!eqlStrTable(x.keywords.items, y.keywords.items)) d += 1;
    return d;
}

fn eqlOptStr(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

/// err, lexeme (content), line, col, pos, msg (content).
fn diagEql(a: ?Diagnostic, b: ?Diagnostic) bool {
    if (a == null or b == null) return a == null and b == null;
    const x = a.?;
    const y = b.?;
    return x.err == y.err and std.mem.eql(u8, x.lexeme, y.lexeme) and x.line == y.line and
        x.col == y.col and x.pos == y.pos and eqlOptStr(x.msg, y.msg);
}

// ---------------------------------------------------------------------------
// Sequential reference

const SeqResult = struct {
    tree: ?ast.Ast,
    err: ?ParseError = null,
    diag: ?Diagnostic = null,
};

/// Sequential parse. `diag.lexeme` aliases the source and `diag.msg` is a
/// static string, so both outlive the parser.
fn sequential(a: Allocator, t: Tape, opts: Options) Allocator.Error!SeqResult {
    var p = try Parser.initFromTape(a, t, opts);
    defer p.deinit();
    const tree = p.parseAllAst() catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return .{ .tree = null, .err = e, .diag = p.diag };
    };
    return .{ .tree = tree };
}

// ---------------------------------------------------------------------------
// Differential driver

const Ctx = struct {
    pool: *WorkPool,
    runs: u64 = 0,
    parallel: u64 = 0,
    mismatches: u64 = 0,
    fallbacks: [N_FALLBACK]u64 = @splat(0),
};

const SourceReport = struct {
    seq_ok: bool,
    /// Runs of this source that took the parallel path (`.none`).
    parallel: u64,
    /// Every every-boundary-config run of this source took `.none`.
    every_parallel: bool,
};

/// One source under chunk counts {2, 3, 7, 16, 64, tokens} x parallel merge
/// x parallel pairs. Both parsers must succeed with equal trees or fail with
/// equal errors and equal diagnostics.
fn checkSource(ctx: *Ctx, a: Allocator, name: []const u8, src: []const u8, opts: Options) !SourceReport {
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var seq = try sequential(a, t, opts);
    defer if (seq.tree) |*tr| tr.deinit();

    var rep: SourceReport = .{ .seq_ok = seq.tree != null, .parallel = 0, .every_parallel = true };
    const chunk_counts = [_]u32{ 2, 3, 7, 16, 64, t.len() };
    for (chunk_counts) |nc| for ([_]bool{ true, false }) |pm| for ([_]bool{ true, false }) |ppairs| {
        var tuning = DIFF_TUNING;
        tuning.chunks = nc;
        tuning.parallel_merge = pm;
        tuning.parallel_pairs = ppairs;
        var diag: ?Diagnostic = null;
        var fb: pp.Fallback = .none;
        const par = pp.parseAllAstParTuned(a, t, opts, ctx.pool, tuning, &diag, &fb);
        ctx.runs += 1;
        ctx.fallbacks[@intFromEnum(fb)] += 1;
        if (fb == .none) {
            ctx.parallel += 1;
            rep.parallel += 1;
        }
        if (nc == t.len() and fb != .none) rep.every_parallel = false;
        if (par) |tree_c| {
            var tree = tree_c;
            defer tree.deinit();
            if (seq.tree) |*s| {
                const d = diff(s, &tree);
                if (d != 0) {
                    ctx.mismatches += d;
                    std.debug.print("  MISMATCH {s}: chunks={d} merge={} pairs={}: {d} diffs\n", .{ name, nc, pm, ppairs, d });
                }
            } else {
                ctx.mismatches += 1;
                std.debug.print("  MISMATCH {s}: parallel ok, sequential {s}\n", .{ name, @errorName(seq.err.?) });
            }
        } else |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            if (seq.tree != null) {
                ctx.mismatches += 1;
                std.debug.print("  MISMATCH {s}: parallel {s}, sequential ok\n", .{ name, @errorName(e) });
            } else if (e != seq.err.? or !diagEql(diag, seq.diag)) {
                ctx.mismatches += 1;
                std.debug.print("  MISMATCH {s}: error/diagnostic differs (par {s}, seq {s})\n", .{ name, @errorName(e), @errorName(seq.err.?) });
            }
        }
    };
    return rep;
}

// ---------------------------------------------------------------------------
// Inputs

/// Task 3's chunker probes plus the spike's split probes; each is padded with
/// `(x) (x)` forms on both sides so it sits between legal cut points.
const probes = [_][]const u8{
    "^:m x",                                                                 "^{:a 1} (f)",
    "#_ #_ a b",                                                             "'x",
    "`x",                                                                    "~x",
    "~@x",                                                                   "@x",
    "#'x",                                                                   "#inst \"2020-01-01\"",
    "#:ns{:a 1}",                                                            "#::{:a 1}",
    "#?@(:clj [a b])",                                                       "#_ #?(:cljs x) y",
    "^:m #?(:cljs x) y",                                                     "' #?(:cljs x) y",
    "#(+ %1 %5)",                                                            "(Object.)",
    "a ; c\r\n b",                                                           "^:m x (a) ^:m y",
    "^{:a 1} (f) (g) ^{:b 2} [h]",                                           "#_ #_ a b c #_ #_ d e f",
    "'x 'y (q) 'z",                                                          "`x `(a ~b ~@c) `y",
    "@x @y (z)",                                                             "#'x #'y (z)",
    "#:ns{:a 1} #:ns{} #::{:b 2} x",                                         "#?@(:clj [a b]) c #?@(:cljs [d]) e #?@(:clj (f g))",
    "#?(:clj a) #?(:cljs b) c #?(:clj d :default e)",                        "#_ #?(:clj x) y z",
    "#_ #?(:cljs x) y z",                                                    "^:m #?(:cljs x) y z",
    "' #?(:cljs x) y z",                                                     "^:m #?(:clj x) y z",
    "' #?(:clj x) y z",                                                      "#foo #_ a b c",
    "^:a ^:b ^:c x y",                                                       "#(+ % %2) #(%&) #(identity %5) (Object.)",
    "#inst \"2020-01-01\" #uuid \"00000000-0000-0000-0000-000000000000\" x", "\"a\\nb\" \"plain\" #\"re+\" \\a \\newline 1/2 3N 4.5M ##NaN ##Inf 0x1F 36rZZ 99999999999999999999",
    "{:a 1 #_ :b #_ 2} #{1 2} [1 #_ 2 3]",                                   "' ^:m #_ a b c d",
    "(a)\n(b)\r\n(c)\n\n\n(d) ; comment\n(e)",
};

fn padded(a: Allocator, probe: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "(x) (x)\n{s}\n(x) (x)", .{probe});
}

/// Validity-preserving-ish mutation over top-level items: optional shuffle,
/// prefix injection, `#?`/`#?@` wrapping.
fn mutate(a: Allocator, rng: std.Random, src: []const u8) ![]const u8 {
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var bounds: std.ArrayListUnmanaged(u32) = .empty;
    defer bounds.deinit(a);
    var bp = try Parser.initFromTape(a, t, .{});
    defer bp.deinit();
    bp.topLevelBoundaries(&bounds) catch return src;
    if (bounds.items.len < 2) return src;
    var items: std.ArrayListUnmanaged([]const u8) = .empty;
    defer items.deinit(a);
    for (bounds.items[0 .. bounds.items.len - 1], bounds.items[1..]) |lo, hi| {
        const e = if (t.tags[hi] == .eof) src.len else t.starts[hi];
        try items.append(a, src[t.starts[lo]..e]);
    }
    if (rng.uintLessThan(u32, 4) == 0) rng.shuffle([]const u8, items.items);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, src[0..t.starts[bounds.items[0]]]);
    const prefixes = [_][]const u8{ "'", "#_ x ", "^:m ", "#_ #_ a b ", "`", "@", "#'", "#tag ", "#_ #?(:cljs q) ", "^:m #?(:cljs q) ", "\n;; c\n", "   ", "\n\n" };
    for (items.items) |it| {
        switch (rng.uintLessThan(u32, 8)) {
            0, 1 => try out.appendSlice(a, prefixes[rng.uintLessThan(usize, prefixes.len)]),
            2 => {
                try out.appendSlice(a, "#?(:clj ");
                try out.appendSlice(a, it);
                try out.appendSlice(a, ")\n");
                continue;
            },
            3 => {
                try out.appendSlice(a, "#?@(:clj [");
                try out.appendSlice(a, it);
                try out.appendSlice(a, "])\n");
                continue;
            },
            else => {},
        }
        try out.appendSlice(a, it);
    }
    return out.toOwnedSlice(a);
}

/// Corpus files (src/clj + test/clojure), read into `a`.
fn collectFiles(a: Allocator) ![]const []const u8 {
    const Collect = struct {
        a: Allocator,
        list: std.ArrayListUnmanaged([]const u8) = .empty,
        // `src` is read with the walker's outer allocator (`self.a`), so it
        // outlives the per-file arena passed as the second argument.
        fn cb(self: *@This(), _: Allocator, _: []const u8, src: []const u8) anyerror!void {
            try self.list.append(self.a, src);
        }
    };
    var c: Collect = .{ .a = a };
    _ = try o.walkCorpusWith(a, "src/clj", &c, Collect.cb);
    _ = try o.walkCorpusWith(a, "test/clojure", &c, Collect.cb);
    return c.list.items;
}

fn corpusOf(a: Allocator, files: []const []const u8) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    for (files) |s| {
        try buf.appendSlice(a, s);
        try buf.append(a, '\n');
    }
    return buf.items;
}

/// Prints the tally only when something mismatched (quiet on green runs).
fn reportFallbacks(label: []const u8, ctx: *const Ctx) void {
    if (ctx.mismatches == 0) return;
    std.debug.print("{s}: runs {d}, parallel {d}, mismatches {d}; fallbacks:", .{ label, ctx.runs, ctx.parallel, ctx.mismatches });
    for (std.enums.values(pp.Fallback), ctx.fallbacks) |fb, c| std.debug.print(" {s}={d}", .{ @tagName(fb), c });
    std.debug.print("\n", .{});
}

// ---------------------------------------------------------------------------
// (a)–(d) differential

test "par_parse: split probes equal sequential" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    var ctx: Ctx = .{ .pool = pool };
    var ran: usize = 0;
    for (probes) |probe| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const src = try padded(a, probe);
        const rep = try checkSource(&ctx, a, probe, src, .{});
        ran += 1;
        // Every probe parses sequentially; the four pads guarantee cuts.
        if (!rep.seq_ok or !rep.every_parallel) std.debug.print("probe not parallel: {s}\n", .{probe});
        try testing.expect(rep.seq_ok);
        try testing.expect(rep.every_parallel);
    }
    reportFallbacks("probes", &ctx);
    try testing.expectEqual(probes.len, ran);
    try testing.expectEqual(@as(u64, 0), ctx.mismatches);
}

test "par_parse: core.clj and concatenated corpus equal sequential" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    var ctx: Ctx = .{ .pool = pool };

    const core = try o.readFile(a, "src/clj/clz/core.clj");
    const r_core = try checkSource(&ctx, a, "core.clj", core, .{});
    try testing.expect(r_core.seq_ok and r_core.every_parallel);

    const files = try collectFiles(a);
    try testing.expect(files.len > 0);
    const corpus = try corpusOf(a, files);
    var t = try Tape.build(a, corpus);
    // The every-boundary config asks for > 0xFFFF chunks here: exercises the clamp.
    try testing.expect(t.len() > 0xFFFF);
    t.deinit(a);
    const r_corpus = try checkSource(&ctx, a, "corpus", corpus, .{});
    try testing.expect(r_corpus.seq_ok and r_corpus.every_parallel);
    reportFallbacks("core.clj + corpus", &ctx);
    try testing.expectEqual(@as(u64, 0), ctx.mismatches);
}

const FileCtx = struct { ctx: *Ctx, files: usize = 0, seq_ok: usize = 0 };

fn fileCb(fc: *FileCtx, a: Allocator, path: []const u8, src: []const u8) anyerror!void {
    const rep = try checkSource(fc.ctx, a, path, src, .{});
    fc.files += 1;
    if (rep.seq_ok) fc.seq_ok += 1;
}

test "par_parse: each corpus file equals sequential" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    var ctx: Ctx = .{ .pool = pool };
    var fc: FileCtx = .{ .ctx = &ctx };
    _ = try o.walkCorpusWith(arena.allocator(), "src/clj", &fc, fileCb);
    _ = try o.walkCorpusWith(arena.allocator(), "test/clojure", &fc, fileCb);
    if (ctx.mismatches != 0) std.debug.print("per-file: {d} files ({d} parse sequentially)\n", .{ fc.files, fc.seq_ok });
    reportFallbacks("per-file", &ctx);
    try testing.expect(fc.files > 0);
    try testing.expect(ctx.parallel > 0);
    try testing.expectEqual(@as(u64, 0), ctx.mismatches);
}

test "par_parse: 200 seeded mutations (50 damaged)" {
    var long = std.heap.ArenaAllocator.init(testing.allocator);
    defer long.deinit();
    const la = long.allocator();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    var ctx: Ctx = .{ .pool = pool };

    const core = try o.readFile(la, "src/clj/clz/core.clj");
    const files = try collectFiles(la);
    try testing.expect(files.len > 0);

    const seed: u64 = 456;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var damaged: u32 = 0;
    var damaged_err: u32 = 0;
    var n_mut: u32 = 0;
    while (n_mut < 200) : (n_mut += 1) {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const base = if (n_mut % 3 == 0) core else files[rng.uintLessThan(usize, files.len)];
        var m = try mutate(a, rng, base);
        const is_damaged = n_mut % 4 == 1 and m.len > 0;
        if (is_damaged) {
            // Delete a byte or insert a stray delimiter/quote/escape.
            const at = rng.uintLessThan(usize, m.len);
            const junk = [_][]const u8{ "", ")", "(", "]", "{", "\"", "\\u12", "#", "^", "1/0", ":" };
            const j = junk[rng.uintLessThan(usize, junk.len)];
            const del: usize = if (j.len == 0) 1 else 0;
            m = try std.mem.concat(a, u8, &.{ m[0..at], j, m[at + del ..] });
            damaged += 1;
        }
        const before = ctx.mismatches;
        const rep = try checkSource(&ctx, a, "mutation", m, .{});
        if (is_damaged and !rep.seq_ok) damaged_err += 1;
        if (ctx.mismatches != before) std.debug.print("  mutation #{d} (seed {d}) mismatched\n", .{ n_mut, seed });
    }
    if (ctx.mismatches != 0) std.debug.print("mutations (seed {d}): {d}, {d} damaged, {d} of them sequential errors\n", .{ seed, n_mut, damaged, damaged_err });
    reportFallbacks("mutations", &ctx);
    try testing.expectEqual(@as(u32, 50), damaged);
    try testing.expect(damaged_err > 0);
    try testing.expect(ctx.parallel > 0);
    try testing.expectEqual(@as(u64, 0), ctx.mismatches);
}

// ---------------------------------------------------------------------------
// (e) borrow_source, leak-checked

test "par_parse: borrow_source over core.clj equals sequential, no leak" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    var ctx: Ctx = .{ .pool = pool };
    const core = try o.readFile(a, "src/clj/clz/core.clj");
    defer a.free(core);
    const rep = try checkSource(&ctx, a, "core.clj borrow", core, .{ .borrow_source = true });
    try testing.expect(rep.seq_ok and rep.every_parallel);
    try testing.expectEqual(@as(u64, 0), ctx.mismatches);
}

// ---------------------------------------------------------------------------
// Leaks across every fallback kind (std.testing.allocator)

test "par_parse: no leak on the parallel path or any fallback" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    var ctx: Ctx = .{ .pool = pool };
    const inputs = [_][]const u8{
        "(a) (b) (c) (d)", // none
        "(a) (b \"unterminated", // err_token
        "(a) (b]) (c)", // unbalanced
        "(a)", // one_chunk
        "(a) {:k} (c) (d)", // chunk_failed (odd map)
        "(a) \"bad \\uD800 escape\" (c)", // chunk_failed (BadEscape)
    };
    for (inputs) |src| _ = try checkSource(&ctx, a, src, src, .{});
    reportFallbacks("leak inputs", &ctx);
    for ([_]pp.Fallback{ .none, .err_token, .unbalanced, .one_chunk, .chunk_failed }) |fb| {
        if (ctx.fallbacks[@intFromEnum(fb)] == 0) std.debug.print("fallback never taken: {s}\n", .{@tagName(fb)});
        try testing.expect(ctx.fallbacks[@intFromEnum(fb)] > 0);
    }
    try testing.expectEqual(@as(u64, 0), ctx.mismatches);
}

// ---------------------------------------------------------------------------
// (f) allocation-failure sweep

const SweepArgs = struct {
    t: Tape,
    pool: *WorkPool,
    seq: *const SeqResult,
    tuning: pp.Tuning,
};

/// Each induced failure must surface as `error.OutOfMemory`; any other
/// outcome must equal the sequential one (tree, or error + diagnostic).
fn sweepOnce(a: Allocator, args: SweepArgs) !void {
    var diag: ?Diagnostic = null;
    var fb: pp.Fallback = .none;
    if (pp.parseAllAstParTuned(a, args.t, .{}, args.pool, args.tuning, &diag, &fb)) |tree_c| {
        var tree = tree_c;
        defer tree.deinit();
        try testing.expect(args.seq.tree != null);
        try testing.expectEqual(@as(u64, 0), diff(&args.seq.tree.?, &tree));
    } else |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        try testing.expect(args.seq.tree == null);
        try testing.expectEqual(args.seq.err.?, e);
        try testing.expect(diagEql(diag, args.seq.diag));
    }
}

fn sweep(src: []const u8, expect_fb: pp.Fallback) !void {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var seq = try sequential(a, t, .{});
    defer if (seq.tree) |*tr| tr.deinit();
    var tuning = DIFF_TUNING;
    tuning.chunks = 7;
    // The sweep must exercise the intended path, not a fallback before it.
    var diag: ?Diagnostic = null;
    var fb: pp.Fallback = .none;
    if (pp.parseAllAstParTuned(a, t, .{}, pool, tuning, &diag, &fb)) |tree_c| {
        var tree = tree_c;
        tree.deinit();
    } else |_| {}
    try testing.expectEqual(expect_fb, fb);
    try testing.checkAllAllocationFailures(a, sweepOnce, .{SweepArgs{ .t = t, .pool = pool, .seq = &seq, .tuning = tuning }});
}

test "par_parse: allocation-failure sweep over core.clj (chunks = 7)" {
    // Full core.clj: each sweep step is one parallel parse, and the parallel
    // path makes only a few dozen caller-thread allocations.
    const src = try o.readFile(testing.allocator, "src/clj/clz/core.clj");
    defer testing.allocator.free(src);
    try sweep(src, .none);
}

test "par_parse: allocation-failure sweep over a chunk_failed fallback" {
    // Frees the slab block, then the sequential fallback allocates (and fails).
    try sweep("(a) (b) {:k} (c) (d) (e) (f) (g)", .chunk_failed);
}

// ---------------------------------------------------------------------------
// (g) fallback reasons

fn expectFallback(src: []const u8, pool: ?*WorkPool, tuning: pp.Tuning, want: pp.Fallback) !void {
    const a = testing.allocator;
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var seq = try sequential(a, t, .{});
    defer if (seq.tree) |*tr| tr.deinit();
    var diag: ?Diagnostic = null;
    var fb: pp.Fallback = .none;
    if (pp.parseAllAstParTuned(a, t, .{}, pool, tuning, &diag, &fb)) |tree_c| {
        var tree = tree_c;
        defer tree.deinit();
        try testing.expect(seq.tree != null);
        try testing.expectEqual(@as(u64, 0), diff(&seq.tree.?, &tree));
    } else |e| {
        try testing.expect(seq.tree == null);
        try testing.expectEqual(seq.err.?, e);
        try testing.expect(diagEql(diag, seq.diag));
    }
    try testing.expectEqual(want, fb);
}

/// `n` top-level `(x)` forms after `head` (3 tokens each).
fn manyForms(a: Allocator, head: []const u8, n: usize) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(a);
    try buf.appendSlice(a, head);
    for (0..n) |_| try buf.appendSlice(a, " (x)");
    return buf.toOwnedSlice(a);
}

test "par_parse: fallback reasons" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    const big = try manyForms(a, "", 2000); // 6001 tokens: over the default threshold
    defer a.free(big);

    try expectFallback(big, null, .{}, .no_pool);
    try expectFallback("(a) (b) (c) (d) (e) (f) (g) (h) (i) (j) (k) (l) (m) (n) (o) (p) (q) (r) (s) (t) (u) (v) (w) (x) (y) (z) (a) (b) (c) (d) (e) (f) (g)", pool, .{}, .below_threshold);
    {
        try testing.expect(pool.tryAcquire());
        defer pool.release();
        try expectFallback(big, pool, .{}, .busy);
    }
    const err_src = try manyForms(a, "\"unterminated", 2000);
    defer a.free(err_src);
    // `.err` swallows the rest of the source: force the gate open instead.
    try expectFallback(err_src, pool, DIFF_TUNING, .err_token);
    const unbal = try manyForms(a, "(]", 2000);
    defer a.free(unbal);
    try expectFallback(unbal, pool, .{}, .unbalanced);
    try expectFallback(big, pool, .{}, .none);
}

test "par_parse: parseAllAstPar clears diag and reports the sequential diagnostic" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    const src = try manyForms(a, "(a) {:k}", 2000);
    defer a.free(src);
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    const seq = try sequential(a, t, .{});
    try testing.expect(seq.tree == null);
    var diag: ?Diagnostic = .{ .err = error.OutOfMemory, .lexeme = "stale", .line = 9, .col = 9 };
    try testing.expectError(seq.err.?, pp.parseAllAstPar(a, t, .{}, pool, &diag));
    try testing.expect(diagEql(diag, seq.diag));

    var ok_t = try Tape.build(a, "(a) (b)");
    defer ok_t.deinit(a);
    var tree = try pp.parseAllAstPar(a, ok_t, .{}, pool, &diag);
    defer tree.deinit();
    try testing.expect(diag == null);
}
