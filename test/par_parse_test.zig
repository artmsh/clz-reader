//! Parallel stage-2 parse (clz#456 part 5): `par_parse.parseAllAstPar` must be
//! element-wise equal to sequential `Parser.parseAllAst` over every AST table,
//! and on a parse error must report the sequential `Diagnostic`. Ported from
//! the spike's `bench/par_check.zig` (archived spike, not in repo).
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const reader = @import("clz_reader");
const ast = reader.ast;
const Tape = reader.tape.Tape;
const Parser = reader.parser.Parser;
const Diagnostic = reader.parser.Diagnostic;
const Options = reader.parser.Options;
const ParseError = reader.parser.ParseError;
const pp = reader.par_parse;
const WorkPool = reader.work_pool.WorkPool;
const corpus_lib = @import("corpus_lib.zig");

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

/// err, lexeme (content), line, col, pos, msg (content), detail.
fn diagEql(a: ?Diagnostic, b: ?Diagnostic) bool {
    if (a == null or b == null) return a == null and b == null;
    const x = a.?;
    const y = b.?;
    return x.err == y.err and std.mem.eql(u8, x.lexeme, y.lexeme) and x.line == y.line and
        x.col == y.col and x.pos == y.pos and eqlOptStr(x.msg, y.msg) and std.meta.eql(x.detail, y.detail);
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
    var p = try Parser.initFromTape(a, a, t, opts);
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
        const par = pp.parseAllAstParTuned(a, a, t, opts, ctx.pool, tuning, &diag, &fb);
        ctx.runs += 1;
        ctx.fallbacks[@backingInt(fb)] += 1;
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
    var bp = try Parser.initFromTape(a, a, t, .{});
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
    _ = try corpus_lib.walkCorpusWith(a, corpus_lib.SRC, &c, Collect.cb);
    _ = try corpus_lib.walkCorpusWith(a, corpus_lib.TESTS, &c, Collect.cb);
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

    const core = try corpus_lib.readFile(a, corpus_lib.CORE);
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
    _ = try corpus_lib.walkCorpusWith(arena.allocator(), corpus_lib.SRC, &fc, fileCb);
    _ = try corpus_lib.walkCorpusWith(arena.allocator(), corpus_lib.TESTS, &fc, fileCb);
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

    const core = try corpus_lib.readFile(la, corpus_lib.CORE);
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
    const core = try corpus_lib.readFile(a, corpus_lib.CORE);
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
        if (ctx.fallbacks[@backingInt(fb)] == 0) std.debug.print("fallback never taken: {s}\n", .{@tagName(fb)});
        try testing.expect(ctx.fallbacks[@backingInt(fb)] > 0);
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

/// Fails exactly one allocation (index `fail_index`); every other one goes
/// to `testing.allocator`. Unlike `testing.FailingAllocator`, which fails
/// every allocation from the index on, this lets a fallback recover.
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

/// One parse with allocation `fail_index` failing. A failure on the parallel
/// path falls back to the sequential parse (`.oom`); one in the sequential
/// parse surfaces as `error.OutOfMemory`. Any completed outcome must equal the
/// sequential one (tree, or error + diagnostic). Returns whether a failure
/// was induced, and bumps `oom_fallbacks` when it was absorbed.
fn sweepOnce(args: SweepArgs, fail_index: usize, oom_fallbacks: *usize) !bool {
    var fa: OneShotFail = .{ .fail_index = fail_index };
    const a = fa.allocator();
    var diag: ?Diagnostic = null;
    var fb: pp.Fallback = .none;
    if (pp.parseAllAstParTuned(a, a, args.t, .{}, args.pool, args.tuning, &diag, &fb)) |tree_c| {
        var tree = tree_c;
        defer tree.deinit();
        try testing.expect(args.seq.tree != null);
        try testing.expectEqual(@as(u64, 0), diff(&args.seq.tree.?, &tree));
        if (fa.induced) {
            try testing.expectEqual(pp.Fallback.oom, fb);
            oom_fallbacks.* += 1;
        }
    } else |e| {
        if (e == error.OutOfMemory) {
            try testing.expect(fa.induced);
            return true;
        }
        try testing.expect(args.seq.tree == null);
        try testing.expectEqual(args.seq.err.?, e);
        try testing.expect(diagEql(diag, args.seq.diag));
        if (fa.induced) oom_fallbacks.* += 1;
    }
    return fa.induced;
}

/// Fails each allocation index in turn (leaks are caught by
/// `testing.allocator`). Returns how many failures the `.oom` fallback absorbed.
fn sweep(src: []const u8, expect_fb: pp.Fallback) !usize {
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
    if (pp.parseAllAstParTuned(a, a, t, .{}, pool, tuning, &diag, &fb)) |tree_c| {
        var tree = tree_c;
        tree.deinit();
    } else |_| {}
    try testing.expectEqual(expect_fb, fb);
    const args: SweepArgs = .{ .t = t, .pool = pool, .seq = &seq, .tuning = tuning };
    var absorbed: usize = 0;
    var i: usize = 0;
    while (try sweepOnce(args, i, &absorbed)) i += 1;
    try testing.expect(i > 0);
    return absorbed;
}

test "par_parse: allocation-failure sweep over core.clj (chunks = 7)" {
    // Full core.clj: each sweep step is one parallel parse, and the parallel
    // path makes only a few dozen caller-thread allocations.
    const src = try corpus_lib.readFile(testing.allocator, corpus_lib.CORE);
    defer testing.allocator.free(src);
    // Every parallel-path allocation failure is absorbed (clz#476).
    try testing.expect(try sweep(src, .none) > 0);
}

test "par_parse: allocation-failure sweep over a chunk_failed fallback" {
    // Frees the slab block, then the sequential fallback allocates (and fails).
    _ = try sweep("(a) (b) {:k} (c) (d) (e) (f) (g)", .chunk_failed);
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
    if (pp.parseAllAstParTuned(a, a, t, .{}, pool, tuning, &diag, &fb)) |tree_c| {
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
    try testing.expectError(seq.err.?, pp.parseAllAstPar(a, a, t, .{}, pool, &diag));
    try testing.expect(diagEql(diag, seq.diag));

    var ok_t = try Tape.build(a, "(a) (b)");
    defer ok_t.deinit(a);
    var tree = try pp.parseAllAstPar(a, a, ok_t, .{}, pool, &diag);
    defer tree.deinit();
    try testing.expect(diag == null);
}

test "par_parse: a repeated key or an invalid number in any chunk is the sequential diagnostic (clz#560)" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    for ([_]struct { bad: []const u8, msg: []const u8, lexeme: []const u8 }{
        .{ .bad = "(when x {:a 1 :a 2})", .msg = "Duplicate key", .lexeme = ":a" },
        .{ .bad = "#_#{1 2 3 4 5 6 7 8 9 10 [k] 12 [k]}", .msg = "Duplicate key", .lexeme = "[k]" },
        .{ .bad = "[1 08]", .msg = "Invalid number", .lexeme = "08" },
    }) |c| {
        const head = try manyForms(a, "(a) {:k 1 :j 2} #{1 2 3 4 5 6 7 8 9 10} 017", 1500);
        defer a.free(head);
        const src = try std.mem.concat(a, u8, &.{ head, " ", c.bad, " ", head });
        defer a.free(src);
        var t = try Tape.build(a, src);
        defer t.deinit(a);
        const seq = try sequential(a, t, .{});
        try testing.expect(seq.tree == null);
        try testing.expectEqualStrings(c.msg, seq.diag.?.msg.?);
        try testing.expectEqualStrings(c.lexeme, seq.diag.?.lexeme);
        var diag: ?Diagnostic = null;
        try testing.expectError(error.UnexpectedToken, pp.parseAllAstPar(a, a, t, .{}, pool, &diag));
        try testing.expect(diagEql(diag, seq.diag));
    }
}

// ---------------------------------------------------------------------------
// (h) nesting depth (clz#476)

/// Recursive shapes: `open` repeated `d` times around `x`, then `close` `d`
/// times, inside `pre`/`post`. Each adds >= 1 `parseFormAstOpt` frame per level.
const DeepShape = struct { pre: []const u8 = "", open: []const u8, close: []const u8 = "", post: []const u8 = "" };
const deep_shapes = [_]DeepShape{
    .{ .open = "(", .close = ")" },
    .{ .open = "[", .close = "]" },
    .{ .open = "{:k ", .close = "}" },
    .{ .open = "#{", .close = "}" },
    .{ .open = "'" },
    .{ .open = "`" },
    .{ .open = "~" },
    .{ .open = "@" },
    .{ .open = "#'" },
    .{ .open = "^:a " },
    .{ .open = "^{:a 1} " },
    .{ .open = "#foo " },
    .{ .open = "#_", .close = " y" },
    .{ .open = "#?(:clj ", .close = ")" },
    .{ .pre = "[", .open = "#?@(:clj [", .close = "])", .post = "]" },
    .{ .open = "#:a{:k ", .close = "}" },
};

fn deepSource(a: Allocator, sh: DeepShape, d: usize) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(a);
    try buf.appendSlice(a, sh.pre);
    for (0..d) |_| try buf.appendSlice(a, sh.open);
    try buf.appendSlice(a, "x");
    for (0..d) |_| try buf.appendSlice(a, sh.close);
    try buf.appendSlice(a, sh.post);
    return buf.toOwnedSlice(a);
}

/// Parse `src` with `max_depth`; true on success, false on "Nesting too deep".
fn parsesWithin(a: Allocator, src: []const u8, max_depth: u32) !bool {
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var p = try Parser.initFromTape(a, a, t, .{ .max_depth = max_depth });
    defer p.deinit();
    var tree = p.parseAllAst() catch |e| {
        try testing.expectEqual(error.UnexpectedToken, e);
        try testing.expectEqualStrings("Nesting too deep", p.diag.?.msg.?);
        return false;
    };
    tree.deinit();
    return true;
}

/// Smallest `max_depth` that parses `src`.
fn depthOf(a: Allocator, src: []const u8) !u32 {
    var k: u32 = 1;
    while (!try parsesWithin(a, src, k)) k += 1;
    return k;
}

test "parser: max_depth counts every recursive shape once per level" {
    const a = testing.allocator;
    for (deep_shapes) |sh| {
        const s10 = try deepSource(a, sh, 10);
        defer a.free(s10);
        const s20 = try deepSource(a, sh, 20);
        defer a.free(s20);
        const k10 = try depthOf(a, s10);
        const k20 = try depthOf(a, s20);
        // >= 1 frame per level, and a failing limit is below the need.
        try testing.expect(k20 - k10 >= 10);
        try testing.expect(!try parsesWithin(a, s20, k20 - 1));
        // The default is the reader's limit, far above real nesting.
        var t = try Tape.build(a, s20);
        defer t.deinit(a);
        var p = try Parser.initFromTape(a, a, t, .{});
        defer p.deinit();
        try testing.expectEqual(reader.parser.MAX_DEPTH, p.opts.max_depth);
        var tree = try p.parseAllAst();
        tree.deinit();
    }
}

/// `id` and what is under it as text: lists, vectors, symbols and integers.
fn writeForm(tree: *const reader.ast.Ast, id: reader.ast.NodeId, out: *std.ArrayListUnmanaged(u8), a: Allocator) !void {
    switch (tree.node(id).tag) {
        .symbol => try out.appendSlice(a, tree.symbolName(id)),
        .integer => try out.print(a, "{d}", .{tree.integerValue(id)}),
        .list, .vector => |tag| {
            try out.append(a, if (tag == .list) '(' else '[');
            for (tree.children(id), 0..) |kid, i| {
                if (i > 0) try out.append(a, ' ');
                try writeForm(tree, kid, out, a);
            }
            try out.append(a, if (tag == .list) ')' else ']');
        },
        else => try out.append(a, '?'),
    }
}

test "parser: `#()` reads as the JVM's `fn*` form, named by the literal's offset" {
    const a = testing.allocator;
    for ([_][2][]const u8{
        .{ "#(inc %)", "(fn* [p1__0#] (inc p1__0#))" },
        // `%` and `%1` are one parameter.
        .{ "#(+ % %1)", "(fn* [p1__0#] (+ p1__0# p1__0#))" },
        .{ " #(f %2 %&)", "(fn* [p1__1# p2__1# & rest__1#] (f p2__1# rest__1#))" },
        .{ "#(g)", "(fn* [] (g))" },
        .{ "#(g [% (h %3)])", "(fn* [p1__0# p2__0# p3__0#] (g [p1__0# (h p3__0#)]))" },
        // Each literal of a source has its own names.
        .{ "[#(%) #(%)]", "[(fn* [p1__1#] (p1__1#)) (fn* [p1__6#] (p1__6#))]" },
        // Outside a `#()` the symbols are ordinary.
        .{ "(% %1 %&)", "(% %1 %&)" },
    }) |case| {
        var p = try Parser.init(a, case[0], .{});
        defer p.deinit();
        var tree = try p.parseAllAst();
        defer tree.deinit();
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(a);
        try writeForm(&tree, tree.roots()[0], &out, a);
        try testing.expectEqualStrings(case[1], out.items);
    }
    // A caller that parses a piece of a text names the literal as a parse of
    // all of it would (`Options.fn_id_base`).
    var p = try Parser.init(a, "#(inc %)", .{ .fn_id_base = 57 });
    defer p.deinit();
    var tree = try p.parseAllAst();
    defer tree.deinit();
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try writeForm(&tree, tree.roots()[0], &out, a);
    try testing.expectEqualStrings("(fn* [p1__57#] (inc p1__57#))", out.items);
}

test "parser: a nested `#()` and a `%` symbol that is no parameter are errors" {
    const a = testing.allocator;
    for ([_][2][]const u8{
        .{ "#(a #(b))", reader.parser.NESTED_FN_LITERAL },
        .{ "#(a [#(%)])", reader.parser.NESTED_FN_LITERAL },
        .{ "#(%0)", reader.parser.BAD_FN_ARG },
        .{ "#(%01)", reader.parser.BAD_FN_ARG },
        .{ "#(%a)", reader.parser.BAD_FN_ARG },
        .{ "#(%&&)", reader.parser.BAD_FN_ARG },
        .{ "#(f '%x)", reader.parser.BAD_FN_ARG },
    }) |case| {
        var p = try Parser.init(a, case[0], .{});
        defer p.deinit();
        try testing.expectError(error.UnexpectedToken, p.parseAllAst());
        try testing.expectEqualStrings(case[1], p.diag.?.msg.?);
    }
    // A literal after a closed one is not nested.
    var p = try Parser.init(a, "[#(%) #(a)]", .{});
    defer p.deinit();
    var tree = try p.parseAllAst();
    tree.deinit();
}

/// The default parse of `src` fails with "Nesting too deep", away from the
/// end of input (so a value read reports it instead of waiting for more).
fn expectTooDeep(a: Allocator, src: []const u8) !void {
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var p = try Parser.initFromTape(a, a, t, .{});
    defer p.deinit();
    try testing.expectError(error.UnexpectedToken, p.parseAllAst());
    try testing.expectEqualStrings("Nesting too deep", p.diag.?.msg.?);
    try testing.expect(!p.failedAtEnd());
}

test "parser: input nested 100k and 1M deep is a syntax error, not a stack overflow (clz#540)" {
    // Every recursion of the parser, closed and left open (as `read-string`
    // sees `(((`...). No testing.allocator: it records a stack trace per
    // allocation, and the 1M-token tapes are the point here, not leaks.
    const a = std.heap.smp_allocator;
    for (deep_shapes) |sh| {
        for ([_]usize{ 100_000, 1_000_000 }) |d| {
            const src = try deepSource(a, sh, d);
            defer a.free(src);
            try expectTooDeep(a, src);
            // Openers only: the limit, not "unterminated", is the error.
            try expectTooDeep(a, src[0 .. sh.pre.len + d * sh.open.len]);
        }
    }
}

/// `n` top-level copies of `sh`, each nested to exactly `need` frames.
fn deepForms(a: Allocator, sh: DeepShape, need: u32, n: usize) ![]u8 {
    // Frames grow by a fixed step per level: solve for the level count.
    const one = try deepSource(a, sh, 1);
    defer a.free(one);
    const two = try deepSource(a, sh, 2);
    defer a.free(two);
    const k1 = try depthOf(a, one);
    const step = try depthOf(a, two) - k1;
    const d: usize = 1 + (need - k1) / step;
    const form = try deepSource(a, sh, d);
    defer a.free(form);
    try testing.expectEqual(need, try depthOf(a, form));
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(a);
    for (0..n) |_| {
        try buf.appendSlice(a, form);
        try buf.append(a, ' ');
    }
    return buf.toOwnedSlice(a);
}

test "par_parse: chunks nested to MAX_CHUNK_DEPTH parse in parallel on production-size worker stacks" {
    const a = testing.allocator;
    // The production pool: `STACK_SIZE` workers, `defaultWorkers()` of them.
    const n = reader.work_pool.defaultWorkers();
    if (n == 0) return error.SkipZigTest;
    const pool = try WorkPool.create(a, n);
    defer pool.destroy(a);
    var tuning = DIFF_TUNING;
    tuning.chunks = 4 * pool.parallelism();
    // The deepest frames per level (Debug: `#?@(:clj [` ~5.6 KiB, `#:a{:k`
    // ~4.2 KiB, `#?(:clj` ~3.9 KiB).
    for ([_]DeepShape{ deep_shapes[14], deep_shapes[15], deep_shapes[13], deep_shapes[0] }) |sh| {
        const src = try deepForms(a, sh, pp.MAX_CHUNK_DEPTH, 64);
        defer a.free(src);
        try expectFallback(src, pool, tuning, .none);
    }
}

test "par_parse: a chunk nested past MAX_CHUNK_DEPTH falls back to the sequential parse" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    var tuning = DIFF_TUNING;
    tuning.chunks = 8;
    const shallow = try manyForms(a, "", 200);
    defer a.free(shallow);
    for (deep_shapes) |sh| {
        const deep = try deepForms(a, sh, pp.MAX_CHUNK_DEPTH + 1, 1);
        defer a.free(deep);
        const src = try std.mem.concat(a, u8, &.{ shallow, deep, shallow });
        defer a.free(src);
        try expectFallback(src, pool, tuning, .chunk_failed);
    }
}

// ---------------------------------------------------------------------------
// (i) two allocators and planned slabs (clz#489, clz#481; ADR 0002)

const alloc_lib = @import("alloc_lib.zig");

/// `src` parsed in parallel with the AST in `long` and transient state in a
/// counting scratch; returns the fallback. The outcome must equal the
/// sequential one, and the scratch must be empty on return.
fn parseTwoAlloc(long: Allocator, src: []const u8, pool: *WorkPool, tuning: pp.Tuning) !pp.Fallback {
    return parseTwoAllocIn(testing.allocator, long, src, pool, tuning);
}

/// `parseTwoAlloc` with the tape, the sequential reference and the scratch
/// in `a`.
fn parseTwoAllocIn(a: Allocator, long: Allocator, src: []const u8, pool: *WorkPool, tuning: pp.Tuning) !pp.Fallback {
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var seq = try sequential(a, t, .{});
    defer if (seq.tree) |*tr| tr.deinit();
    var sc: alloc_lib.Counting = .{ .child = a };
    var diag: ?Diagnostic = null;
    var fb: pp.Fallback = .none;
    if (pp.parseAllAstParTuned(long, sc.allocator(), t, .{}, pool, tuning, &diag, &fb)) |tree_c| {
        var tree = tree_c;
        defer tree.deinit();
        try testing.expectEqual(@as(u64, 0), diff(&seq.tree.?, &tree));
    } else |e| {
        try testing.expectEqual(seq.err.?, e);
    }
    try testing.expectEqual(@as(usize, 0), sc.live);
    try testing.expect(sc.allocs > 0);
    return fb;
}

test "parser: initFromTape keeps the tree in its allocator and the stack in the scratch" {
    const a = testing.allocator;
    var t = try Tape.build(a, "(a [b {:c #(d %)}]) (e)");
    defer t.deinit(a);
    var sc: alloc_lib.Counting = .{ .child = a };
    var long: alloc_lib.Counting = .{ .child = a };
    var p = try Parser.initFromTape(long.allocator(), sc.allocator(), t, .{});
    var tree = try p.parseAllAst();
    try testing.expect(sc.live > 0);
    p.deinit();
    try testing.expectEqual(@as(usize, 0), sc.live);
    try testing.expect(long.live > 0);
    tree.deinit();
    try testing.expectEqual(@as(usize, 0), long.live);
}

test "par_parse: the corpus fits its planned slabs at the default tuning" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    const files = try collectFiles(arena.allocator());
    const corpus = try corpusOf(arena.allocator(), files);
    // A slab short of what a chunk appends fails it: `.chunk_failed`.
    try testing.expectEqual(pp.Fallback.none, try parseTwoAlloc(testing.allocator, corpus, pool, .{}));
}

test "par_parse: plans cover big numbers, ratios, `#()` and `(Object.)` without falling back" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    // Dense in every table the plan sizes from lexemes, not from tags alone.
    const item = " [1/2 6/3 -4/2 3N +7N 99999999999999999999 -99999999999999999999 4.5M ##NaN #(+ %1 %8 %&) #(%) (Object.) \"a\\nb\" ::k #\"r\" \\a true]";
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(a);
    for (0..400) |_| try buf.appendSlice(a, item);
    for ([_]u32{ 0, 7, 64 }) |nc| {
        try testing.expectEqual(pp.Fallback.none, try parseTwoAlloc(a, buf.items, pool, .{ .chunks = nc }));
    }
    // Up to the reader's `%N` bound (`parser.MAX_FN_ARG`, 20) a `#(` is planned.
    const many = try manyForms(a, "#(+ %1 %20)", 2000);
    defer a.free(many);
    try testing.expectEqual(pp.Fallback.none, try parseTwoAlloc(a, many, pool, .{}));
}

test "par_parse: plans cover the duplicate check of literals in literals" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    const keys = comptime blk: {
        @setEvalBranchQuota(100_000);
        var s: []const u8 = "#{";
        for (0..200) |n| s = s ++ std.fmt.comptimePrint("#{{a {d}}} ", .{n});
        break :blk s ++ "}";
    };
    for ([_][]const u8{
        "{:id 1 :deps #{{:name \"a\" :v 1} {:name \"b\" :v 2} {:name \"c\" :v 3}}}",
        // Equal parts, whose elements are sorted as well.
        "#{[#{a b c} 0] [#{c b a} 1] {#{1} #{2}} {#{1} #{3} #{4} 0}}",
        "#{#{#{#{#{1} 2} 3} 4} #{#{#{#{1} 2} 3} 5} #:a{:b #{1}} #:c{:b #{1}}}",
        keys,
    }) |form| {
        const src = try repeatForm(a, form, 400_000 / form.len);
        defer a.free(src);
        for ([_]Options{ .{}, .{ .tagged_data = true } }) |opts| {
            var tape = try Tape.build(a, src);
            defer tape.deinit(a);
            var diag: ?Diagnostic = null;
            var fallback: pp.Fallback = undefined;
            var tree = try pp.parseAllAstParTuned(a, a, tape, opts, pool, .{ .min_tokens = 0, .chunks = 7 }, &diag, &fallback);
            defer tree.deinit();
            try testing.expectEqual(pp.Fallback.none, fallback);
        }
    }
}

test "par_parse: `#=` takes one form, so the chunks end where the parser's forms do" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    for ([_][]const u8{ "#=x", "#=(f 1) y", "'#= #_a 1", "^#=m x" }) |form| {
        errdefer std.debug.print("{s}\n", .{form});
        const src = try repeatForm(a, form, 5000);
        defer a.free(src);
        var tape = try Tape.build(a, src);
        defer tape.deinit(a);
        const opts: Options = .{ .read_eval = .pass };
        var p = try Parser.initFromTape(a, a, tape, opts);
        defer p.deinit();
        var seq = try p.parseAllAst();
        defer seq.deinit();
        var diag: ?Diagnostic = null;
        var fallback: pp.Fallback = undefined;
        var tree = try pp.parseAllAstParTuned(a, a, tape, opts, pool, .{ .min_tokens = 0, .chunks = 7 }, &diag, &fallback);
        defer tree.deinit();
        try testing.expectEqual(pp.Fallback.none, fallback);
        try testing.expectEqual(@as(usize, 5000) * (1 + std.mem.count(u8, form, ") y")), tree.roots().len);
        try testing.expectEqualSlices(ast.NodeId, seq.roots(), tree.roots());
        for (seq.roots()) |id| try testing.expectEqualDeep(seq.node(id), tree.node(id));
    }
}

/// `form` repeated `n` times at top level, space-separated.
fn repeatForm(a: Allocator, form: []const u8, n: usize) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(a);
    for (0..n) |_| {
        try buf.appendSlice(a, form);
        try buf.append(a, ' ');
    }
    return buf.toOwnedSlice(a);
}

/// "1 2 ... 400": 400 distinct set keys, or the 200 keys and 200 values of a map.
const NUMBERS_400 = blk: {
    @setEvalBranchQuota(100_000);
    var s: []const u8 = "1";
    for (2..401) |n| s = s ++ std.fmt.comptimePrint(" {d}", .{n});
    break :blk s;
};

test "par_parse: plans cover dense top-level forms that add nodes, bytes or roots" {
    // Unwrapped, so no closing bracket's unused node slot absorbs a shortfall:
    // each probe pins one term of `planChunk`.
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    const forms = [_][]const u8{
        // A `#(` adds `%N + 4` nodes past its `#(`/`)` pair and PARAM_BYTES per `%N` name.
        "#(%7)",        "#(%8)",    "#(%9)",    "#(%19)",    "#(%20)",
        "#(%5 %&)",     "#(%8 %&)", "#(%9 %&)", "#(%20 %&)", "#(vector % %2 %20 %&)",
        "#(+ % %1 %&)",
        "#inst \"x\"", "#t x", // a tag token yields two nodes
        "#?@(:clj [a b c])", // one item, several roots
        "3N",                                  "99999999999999999999", // bigs
        // Big ints of fewer than 19 characters, and with more digits than the token has.
        "36r1Y2P0IJ32E8E8",                    "0xFFFFFFFFFFFFFFFF",
        "-0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF",
        "4.5M", // big_decimals
        "(Object.)", // the shim's `clz/sentinel` symbol
        "200000000000000000000/2", "1/3", // a ratio reducing to a big int; a ratio
        "010N",                                  "01000000000000000000000",         "0777", // octal: two bigs the reader formats, an i64
        // Past 128 keys a literal's duplicate check takes its sort array from the slab (`dup_keys`).
        "#{" ++ NUMBERS_400 ++ "}",              "{" ++ NUMBERS_400 ++ "}",         "[#{" ++ NUMBERS_400 ++ " [#{" ++ NUMBERS_400 ++ "}]}]",
        // "1 2 ... 100": the sort array on the stack. 9 keys: no sort.
        "#{" ++ NUMBERS_400[0..291] ++ "}",      "{" ++ NUMBERS_400[0..291] ++ "}", "#{1 2 3 4 5 6 7 8 9}",
        "{1 0 2 0 3 0 4 0 5 0 6 0 7 0 8 0 9 0}",
    };
    // `testing.allocator` records a stack trace per allocation; these inputs
    // make hundreds of thousands. The scratch is still counted and checked.
    const fast = std.heap.smp_allocator;
    for (forms) |form| {
        // About 32768 tokens: past the parallel threshold, and enough forms per
        // chunk that a per-form shortfall outgrows `CHUNK_SLACK`.
        var one = try Tape.build(a, form);
        const per_form = one.len() - 1;
        one.deinit(a);
        const src = try repeatForm(a, form, 32768 / per_form + 1);
        defer a.free(src);
        for ([_]u32{ 0, 7 }) |nc| {
            const fb = try parseTwoAllocIn(fast, fast, src, pool, .{ .chunks = nc });
            if (fb != .none) std.debug.print("probe {s} (chunks {d}): {s}\n", .{ form, nc, @tagName(fb) });
            try testing.expectEqual(pp.Fallback.none, fb);
        }
    }
}

test "par_parse: a `%N` past the reader's bound declines the plan; the sequential parse rejects it (clz#583)" {
    // Unbounded, `%4000000000` would overflow a u32 node count (a ReleaseSafe
    // panic) and reserve gigabytes. The plan declines every `%N` the reader
    // rejects, and the sequential parse reports it without synthesizing a
    // parameter: the budget below is a fraction of 4e9 symbols.
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    for ([_][]const u8{ "#(%21)", "#(%4000000000)", "#(%99999999999999999999)", "#(a [%21])" }) |head| {
        const src = try manyForms(a, head, 2000);
        defer a.free(src);
        var t = try Tape.build(a, src);
        defer t.deinit(a);
        var long: alloc_lib.Counting = .{ .child = std.heap.smp_allocator, .limit = 16 << 20 };
        var sc: alloc_lib.Counting = .{ .child = a };
        var diag: ?Diagnostic = null;
        var fb: pp.Fallback = .none;
        try testing.expectError(error.UnexpectedToken, pp.parseAllAstParTuned(long.allocator(), sc.allocator(), t, .{}, pool, .{}, &diag, &fb));
        try testing.expectEqual(pp.Fallback.chunk_failed, fb);
        try testing.expectEqualStrings("arg literal exceeds %20", diag.?.msg.?);
        try testing.expectEqual(@as(u32, 1), diag.?.line);
        try testing.expectEqual(@as(usize, 0), sc.live);
        try testing.expectEqual(@as(usize, 0), long.live);
    }
}

test "par_parse: a parallel parse keeps nothing transient in the long-lived allocator" {
    // Peak == live once the tree is built: the pair table, chunks and plans
    // went to the scratch, which an arena caller frees for real.
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    const src = try repeatForm(a, "(a [b 1/2 3N] {:c #(d %)} \"s\")", 2000);
    defer a.free(src);
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var long: alloc_lib.Counting = .{ .child = a };
    var sc: alloc_lib.Counting = .{ .child = a };
    var diag: ?Diagnostic = null;
    var fb: pp.Fallback = .none;
    var tree = try pp.parseAllAstParTuned(long.allocator(), sc.allocator(), t, .{}, pool, .{}, &diag, &fb);
    defer tree.deinit();
    try testing.expectEqual(pp.Fallback.none, fb);
    try testing.expect(sc.peak > 0);
    try testing.expectEqual(@as(usize, 0), sc.live);
    try testing.expectEqual(long.live, long.peak);
}

/// Out-of-order frees on the AST's allocator for one parse whose long-lived
/// allocation `fail_index` fails (none if past them all); `induced` reports
/// whether it did. Also checks that the scratch and the AST's allocator are
/// both empty once the tree is freed.
fn lifoViolations(t: Tape, pool: *WorkPool, tuning: pp.Tuning, fail_index: usize, induced: *bool) !usize {
    var fa: OneShotFail = .{ .fail_index = fail_index };
    var lifo: alloc_lib.LifoCheck = .{ .child = fa.allocator() };
    defer lifo.deinit();
    var sc: alloc_lib.Counting = .{ .child = testing.allocator };
    var diag: ?Diagnostic = null;
    var fb: pp.Fallback = .none;
    if (pp.parseAllAstParTuned(lifo.allocator(), sc.allocator(), t, .{}, pool, tuning, &diag, &fb)) |tree_c| {
        var tree = tree_c;
        tree.deinit();
    } else |_| {}
    induced.* = fa.induced;
    try testing.expectEqual(@as(usize, 0), sc.live);
    try testing.expectEqual(@as(usize, 0), lifo.blocks.items.len);
    return lifo.violations;
}

test "par_parse: a fallback frees the parallel attempt last-in-first-out and the scratch whole" {
    // An arena reclaims only in-order frees: the parallel attempt must leave
    // none behind, so a fallback costs no more arena than the sequential parse.
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    var tuning = DIFF_TUNING;
    tuning.chunks = 7;
    const seq_only: pp.Tuning = .{ .min_tokens = std.math.maxInt(u32) };
    const never = std.math.maxInt(usize);
    var induced = false;

    // chunk_failed: the slab block is the attempt's only long-lived memory.
    var bad = try Tape.build(a, "(a) (b) {:k} (c) (d) (e) (f) (g)");
    defer bad.deinit(a);
    try testing.expectEqual(try lifoViolations(bad, pool, seq_only, never, &induced), try lifoViolations(bad, pool, tuning, never, &induced));

    // OOM at each long-lived allocation of the parallel path (the slab block,
    // then the final tables), each absorbed by the sequential fallback.
    const src = try manyForms(a, "[1 2.5 \\c \"s\" :k #\"r\" true 1/2 3N 4M]", 300);
    defer a.free(src);
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    const seq = try lifoViolations(t, pool, seq_only, never, &induced);
    var i: usize = 0;
    while (true) : (i += 1) {
        const v = try lifoViolations(t, pool, tuning, i, &induced);
        // Past the parallel path's allocations nothing fails.
        if (!induced) break;
        if (v != seq) std.debug.print("allocation {d}: {d} out-of-order frees (sequential {d})\n", .{ i, v, seq });
        try testing.expectEqual(seq, v);
    }
    try testing.expect(i > 10);
}

/// The message of the first error in `src`, as `Diagnostic.writeMessage`
/// words it; null if `src` parses.
fn readError(a: std.mem.Allocator, src: []const u8, out: *std.Io.Writer.Allocating) !?[]const u8 {
    var p = try Parser.init(a, src, .{});
    defer p.deinit();
    var tree = p.parseAllAst() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnexpectedToken, error.UnterminatedCollection => {
            try p.diag.?.writeMessage(&out.writer);
            return out.written();
        },
    };
    tree.deinit();
    return null;
}

test "parser: an atom the JVM reader rejects fails with its message" {
    const a = testing.allocator;
    // JVM 1.12.6 `(read-string src)`: the exception's message.
    for ([_][2][]const u8{
        .{ "1x", "Invalid number: 1x" },
        .{ "[a 08]", "Invalid number: 08" },
        .{ "1/0", "Divide by zero" },
        .{ "-08/00", "Divide by zero" },
        .{ "1/0N", "Invalid number: 1/0N" },
        .{ "0x1/0", "Invalid number: 0x1/0" },
        .{ "##Foo", "Unknown symbolic value: ##Foo" },
        .{ "##1", "Invalid token: ##1" },
        .{ "##a/", "Invalid token: a/" },
        .{ "a/", "Invalid token: a/" },
        .{ "/a", "Invalid token: /a" },
        .{ "//", "Invalid token: //" },
        .{ "a/10", "Invalid token: a/10" },
        .{ "a/0", "Invalid token: a/0" },
        .{ ":", "Invalid token: :" },
        .{ "::", "Invalid token: ::" },
        .{ ":a/", "Invalid token: :a/" },
        .{ ":a/1", "Invalid token: :a/1" },
        .{ "::/", "Invalid token: ::/" },
        .{ "(f :/a)", "Invalid token: :/a" },
        .{ "\"\\q\"", "Unsupported escape character: \\q" },
        .{ "\"a\\\xc3\xa9\"", "Unsupported escape character: \\\xc3\xa9" },
        .{ "\"\\ug\"", "Invalid unicode escape: \\ug" },
        .{ "\"\\u\"", "Invalid unicode escape: \\u\"" },
        .{ "\"\\u12\"", "Invalid character length: 2, should be: 4" },
        .{ "\"\\u123 \"", "Invalid character length: 3, should be: 4" },
        .{ "\"\\u12g4\"", "Invalid digit: g" },
        .{ "\"\\8\"", "Invalid digit: 8" },
        .{ "\"\\1a\"", "Invalid digit: a" },
        .{ "\"\\400\"", "Octal escape sequence must be in range [0, 377]." },
        .{ "\\ab", "Unsupported character: \\ab" },
        .{ "\\u12", "Invalid unicode character: \\u12" },
        .{ "\\u12g4", "Invalid digit: g" },
        .{ "\\uD800", "Invalid character constant: \\ud800" },
        .{ "\\udFFF", "Invalid character constant: \\udfff" },
        .{ "\\o8", "Invalid digit: 8" },
        .{ "\\o400", "Octal escape sequence must be in range [0, 377]." },
        .{ "\\o1234", "Invalid octal escape sequence length: 4" },
        .{ "{:a 1 :a 2}", "Duplicate key: :a" },
        .{ "{:a}", "Map literal must contain an even number of forms" },
        .{ "#:x 1", "Namespaced map must specify a map" },
        .{ "#?(:clj)", "read-cond requires an even number of forms." },
        .{ "#?(1 2)", "Feature should be a keyword: 1" },
        // No message: a closer where a feature belongs is an unmatched
        // delimiter, which the caller that tracks the brackets words.
        .{ "#?(]", "" },
        .{ "[#?(:clj 1 } 2)]", "" },
        .{ "#?[1]", "read-cond body must be a list" },
        .{ "[#?@(:clj 1)]", "Spliced form list in read-cond-splicing must implement java.util.List" },
        // Bytes that are no UTF-8, which the JVM's reader never sees: alone,
        // cut short, overlong, a surrogate, past U+10FFFF.
        .{ "[a\x80b 1x]", "Invalid token: a\x80b" },
        .{ ":\xff", "Invalid token: :\xff" },
        .{ "(f ::a\xe2\x82", "Invalid token: ::a\xe2\x82" },
        .{ "\xc0\xaf 1x", "Invalid token: \xc0\xaf" },
        .{ "\xed\xa0\x80 1x", "Invalid token: \xed\xa0\x80" },
        .{ "\xf4\x90\x80\x80 1x", "Invalid token: \xf4\x90\x80\x80" },
        .{ "#t\xff 1x", "Invalid token: t\xff" },
        .{ "#:n\xff{:a 1x}", "Namespaced map must specify a valid namespace: n\xff" },
        .{ "1\x80 1x", "Invalid number: 1\x80" },
        .{ "\\\xff 1x", "Unsupported character: \\\xff" },
    }) |case| {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const got = try readError(a, case[0], &out) orelse {
            std.debug.print("{s} parses\n", .{case[0]});
            return error.TestExpectedError;
        };
        try testing.expectEqualStrings(case[1], got);
    }
}

test "parser: atoms the JVM reader accepts" {
    const a = testing.allocator;
    for ([_][]const u8{
        "/",       "a//",       "clojure.core//", "a/1",       "a/b/9",    "a/b/c",              "a/b//",
        ":/",      ":1",        ":1/a",           ":a/b/c",    ":a//",     "::a",                "::a/b",
        "\\o",     "\\u",       "\\o0",           "\\o377",    "\\u0041",  "\\uD7FF",            "\\uE000",
        "\"\\0\"", "\"\\7 a\"", "\"\\12\\n\"",    "\"\\377\"", "\"\\1(\"", "\"\\uD83D\\uDE00\"",
    }) |src| {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        if (try readError(a, src, &out)) |msg| {
            std.debug.print("{s}: {s}\n", .{ src, msg });
            return error.TestUnexpectedError;
        }
    }
    // A string's octal escape is the character of that code, in UTF-8.
    var p = try Parser.init(a, "[\"\\101\\7 \\377\" \\o101 \\o377]", .{});
    defer p.deinit();
    var tree = try p.parseAllAst();
    defer tree.deinit();
    const kids = tree.children(tree.roots()[0]);
    try testing.expectEqualStrings("A\x07 \xc3\xbf", tree.stringValue(kids[0]));
    try testing.expectEqual(@as(u21, 'A'), tree.characterValue(kids[1]));
    try testing.expectEqual(@as(u21, 0xff), tree.characterValue(kids[2]));
}

test "parser: a keyword's diagnostic lexeme has its colon; a lone surrogate has no message" {
    const a = testing.allocator;
    var p = try Parser.init(a, "(x\n  :a/)", .{});
    defer p.deinit();
    try testing.expectError(error.UnexpectedToken, p.parseAllAst());
    const d = p.diag.?;
    try testing.expectEqualStrings(":a/", d.lexeme);
    try testing.expectEqual(@as(u32, 2), d.line);
    try testing.expectEqual(@as(u32, 3), d.col);
    // The JVM reads the half as a UTF-16 unit; clz has no string for it.
    var q = try Parser.init(a, "\"\\uD800\"", .{});
    defer q.deinit();
    try testing.expectError(error.UnexpectedToken, q.parseAllAst());
    try testing.expect(q.diag.?.msg == null);
}

// ---------------------------------------------------------------------------
// (j) options, errors, limits and callers as docs/qa/running.md has them (F-9
// to F-22, F-54). Limits are written as numbers: a constant that moves is a
// change of what the reader promises.

const EVERY_KIND_EDN = @import("dump_lib.zig").EVERY_KIND_EDN;
const EVERY_KIND = @import("dump_lib.zig").EVERY_KIND;

test "par_parse: with every option the tree and the plan are those of the whole parse" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    var ctx: Ctx = .{ .pool = pool };
    const evals = " #=(+ 1 2) #=[x] '#=(y)";
    const bb: []const []const u8 = &.{ "bb", "x" };
    for ([_]struct { []const u8, Options }{
        .{ EVERY_KIND_EDN, .{ .dialect = .edn } },
        .{ EVERY_KIND_EDN, .{ .dialect = .edn, .tagged_data = true, .borrow_source = true } },
        .{ EVERY_KIND_EDN, .{ .read_cond = .reject } },
        .{ EVERY_KIND, .{ .read_cond = .preserve } },
        .{ EVERY_KIND ++ evals, .{ .read_eval = .pass } },
        .{ EVERY_KIND, .{ .features = bb } },
        .{ EVERY_KIND, .{ .tagged_data = true } },
        .{ EVERY_KIND, .{ .fn_id_base = 1000 } },
        .{ EVERY_KIND, .{ .borrow_source = true } },
        .{ EVERY_KIND ++ evals, .{ .read_cond = .preserve, .read_eval = .pass, .features = bb, .tagged_data = true, .fn_id_base = 7, .borrow_source = true } },
    }) |case| {
        const src = try std.mem.concat(a, u8, &.{ case[0], "\n", case[0], "\n", case[0] });
        errdefer std.debug.print("options {any}\n", .{case[1]});
        const rep = try checkSource(&ctx, a, "options", src, case[1]);
        try testing.expect(rep.seq_ok);
        // The plan has room for what these options make of the tokens.
        try testing.expect(rep.every_parallel);
    }
    // An error under one option only: a chunk that drops it reads them.
    for ([_]struct { []const u8, Options }{
        .{ "(a) (b) #{#t 1 #t 1} (c) (d)", .{ .tagged_data = true } },
        .{ "(a) (b) #?(:clj 1) (c) (d)", .{ .read_cond = .reject } },
        .{ "(a) (b) 'c (d) (e)", .{ .dialect = .edn } },
    }) |case| {
        errdefer std.debug.print("options {any}\n", .{case[1]});
        try testing.expect((try checkSource(&ctx, a, case[0], case[0], .{})).seq_ok);
        try testing.expect(!(try checkSource(&ctx, a, case[0], case[0], case[1])).seq_ok);
    }
    try testing.expectEqual(@as(u64, 0), ctx.mismatches);
}

test "par_parse: the first error of the source, with what completes its message, whichever chunk has it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    var ctx: Ctx = .{ .pool = pool };
    const bads = [_][2][]const u8{
        .{ "1x", "Invalid number: 1x" },
        .{ "(\"\\" ++ "u12\")", "Invalid character length: 2, should be: 4" },
        .{ "[\\" ++ "uD800]", "Invalid character constant: \\" ++ "ud800" },
        .{ "\"\\q\"", "Unsupported escape character: \\q" },
        .{ "{:a 1 :a 2}", "Duplicate key: :a" },
        .{ "{:k}", "Map literal must contain an even number of forms" },
    };
    for (bads, 0..) |bad, i| {
        const other = bads[(i + 1) % bads.len][0];
        for ([_][]const []const u8{
            &.{ bad[0], " (x) (x)\n (x) (x)" },
            &.{ "(x) (x)\n ", bad[0], " (x) (x)" },
            &.{ "(x) (x)\n (x) (x) ", bad[0] },
            &.{ "(x) (x)\n ", bad[0], " (x) (x) ", other, " (x)" },
        }) |parts| {
            const src = try std.mem.concat(a, u8, parts);
            const rep = try checkSource(&ctx, a, src, src, .{});
            try testing.expect(!rep.seq_ok);
            const t = try Tape.build(a, src);
            var diag: ?Diagnostic = null;
            var fb: pp.Fallback = .none;
            var tuning = DIFF_TUNING;
            tuning.chunks = t.len();
            try testing.expectError(error.UnexpectedToken, pp.parseAllAstParTuned(a, a, t, .{}, pool, tuning, &diag, &fb));
            var w: std.Io.Writer.Allocating = .init(a);
            try diag.?.writeMessage(&w.writer);
            try testing.expectEqualStrings(bad[1], w.written());
        }
    }
    try testing.expectEqual(@as(u64, 0), ctx.mismatches);
}

test "par_parse: 4,095 tokens are parsed on the caller, 4,096 on the pool, and one form alone never" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    // The last token is .eof.
    const below = try repeatForm(a, "a", 4094);
    defer a.free(below);
    try expectFallback(below, pool, .{}, .below_threshold);
    const at = try repeatForm(a, "a", 4095);
    defer a.free(at);
    try expectFallback(at, pool, .{}, .none);
    const one = try std.mem.concat(a, u8, &.{ "[", at, "]" });
    defer a.free(one);
    try expectFallback(one, pool, .{}, .one_chunk);
}

/// Three small forms, d brackets around an x, three small forms.
fn nested(a: Allocator, d: usize) ![]u8 {
    const deep = try deepSource(a, .{ .open = "[", .close = "]" }, d);
    defer a.free(deep);
    return std.mem.concat(a, u8, &.{ "(a) b (c) ", deep, " (d) e (f)" });
}

test "par_parse: 128 levels are parsed on the pool, 129 on the caller" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    for ([_]struct { usize, pp.Fallback }{ .{ 127, .none }, .{ 128, .chunk_failed } }) |case| {
        // The atom is a level too.
        const src = try nested(a, case[0]);
        defer a.free(src);
        try expectFallback(src, pool, .{ .min_tokens = 0, .min_chunk = 1, .chunks = 7 }, case[1]);
    }
}

test "par_parse: the caller's max_depth holds in a chunk, below the chunks' own limit and above it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pool = try WorkPool.create(testing.allocator, 3);
    defer pool.destroy(testing.allocator);
    var ctx: Ctx = .{ .pool = pool };
    for ([_]struct { brackets: usize, max: u32, ok: bool }{
        .{ .brackets = 19, .max = 20, .ok = true },
        .{ .brackets = 20, .max = 20, .ok = false },
        .{ .brackets = 1000, .max = 2000, .ok = true },
        .{ .brackets = 2000, .max = 2000, .ok = false },
    }) |c| {
        const rep = try checkSource(&ctx, a, "nested", try nested(a, c.brackets), .{ .max_depth = c.max });
        try testing.expectEqual(c.ok, rep.seq_ok);
    }
    try testing.expectEqual(@as(u64, 0), ctx.mismatches);
}

/// One of several threads that read with one pool.
const PoolSharer = struct {
    pool: *WorkPool,
    src: []const u8,
    parallel: u32 = 0,
    busy: u32 = 0,
    failure: ?anyerror = null,

    fn go(self: *PoolSharer) void {
        self.read() catch |e| {
            self.failure = e;
        };
    }
    fn read(self: *PoolSharer) !void {
        // Not the testing allocator: its lock would make the threads take turns.
        const a = std.heap.smp_allocator;
        var want_tape = try Tape.buildScalar(a, self.src);
        defer want_tape.deinit(a);
        const seq = try sequential(a, want_tape, .{});
        var want = seq.tree orelse return error.TestUnexpectedResult;
        defer want.deinit();
        for (0..60) |_| {
            var stats: reader.par_tape.Stats = undefined;
            var t = try reader.par_tape.buildTuned(a, a, self.src, self.pool, .{ .min_bytes = 0, .min_range = 64, .ranges = 16 }, &stats);
            defer t.deinit(a);
            if (!std.mem.eql(u32, want_tape.starts, t.starts) or !std.mem.eql(u32, want_tape.ends, t.ends)) return error.WrongTape;
            var diag: ?Diagnostic = null;
            var fb: pp.Fallback = .none;
            var tree = try pp.parseAllAstParTuned(a, a, t, .{}, self.pool, DIFF_TUNING, &diag, &fb);
            defer tree.deinit();
            if (diff(&want, &tree) != 0) return error.WrongTree;
            self.parallel += @intFromBool(fb == .none);
            self.busy += @intFromBool(fb == .busy);
            // A held pool is the only reason not to use it.
            if (fb != .none and fb != .busy) return error.OtherFallback;
        }
    }
};

test "par_parse: threads that share a pool each read their own source" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    var sharers: [4]PoolSharer = undefined;
    var threads: [4]std.Thread = undefined;
    for (&sharers, 0..) |*s, i| s.* = .{ .pool = pool, .src = try repeatForm(a, EVERY_KIND ++ "\n", 6 + i) };
    defer for (sharers) |s| a.free(s.src);
    for (&sharers, &threads) |*s, *th| th.* = try std.Thread.spawn(.{}, PoolSharer.go, .{s});
    for (threads) |th| th.join();
    var parallel: u32 = 0;
    for (sharers) |s| {
        if (s.failure) |e| return e;
        try testing.expectEqual(@as(u32, 60), s.parallel + s.busy);
        parallel += s.parallel;
    }
    try testing.expect(parallel > 0);
}

test "par_parse: only the calling thread allocates and frees, for the tape and for the tree" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    const src = try repeatForm(a, EVERY_KIND ++ "\n", 400);
    defer a.free(src);
    var long: alloc_lib.ThreadCheck = .init(std.heap.smp_allocator);
    var scratch: alloc_lib.ThreadCheck = .init(std.heap.smp_allocator);
    var stats: reader.par_tape.Stats = undefined;
    var t = try reader.par_tape.buildTuned(long.allocator(), scratch.allocator(), src, pool, .{}, &stats);
    defer t.deinit(long.allocator());
    try testing.expectEqual(reader.par_tape.Fallback.none, stats.fallback);
    var diag: ?Diagnostic = null;
    var fb: pp.Fallback = .none;
    var tree = try pp.parseAllAstParTuned(long.allocator(), scratch.allocator(), t, .{}, pool, .{}, &diag, &fb);
    defer tree.deinit();
    try testing.expectEqual(pp.Fallback.none, fb);
    try testing.expectEqual(@as(u32, 0), long.foreign.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), scratch.foreign.load(.monotonic));
}

test "par_parse: an allocator for each role: each gets its own blocks back, whichever allocation fails" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    var tuning = DIFF_TUNING;
    tuning.chunks = 7;
    for ([_][]const u8{ EVERY_KIND ++ "\n" ++ EVERY_KIND, "(a) (b) {:k} (c) (d) (e) (f) (g)" }) |src| {
        var t = try Tape.build(a, src);
        defer t.deinit(a);
        var seq = try sequential(a, t, .{});
        defer if (seq.tree) |*tr| tr.deinit();
        for ([_]bool{ true, false }) |fail_long| for ([_]bool{ false, true }) |all_after| {
            var i: usize = 0;
            while (true) : (i += 1) {
                var fail: alloc_lib.FailAt = .{ .at = i, .all_after = all_after };
                // Their free of a block that is not theirs panics.
                var long: alloc_lib.LifoCheck = .{ .child = if (fail_long) fail.allocator() else a };
                defer long.deinit();
                var scratch: alloc_lib.LifoCheck = .{ .child = if (fail_long) a else fail.allocator() };
                defer scratch.deinit();
                var diag: ?Diagnostic = null;
                var fb: pp.Fallback = .none;
                if (pp.parseAllAstParTuned(long.allocator(), scratch.allocator(), t, .{}, pool, tuning, &diag, &fb)) |got_c| {
                    var got = got_c;
                    try testing.expectEqual(@as(u64, 0), diff(&seq.tree.?, &got));
                    got.deinit();
                } else |e| if (e == error.OutOfMemory) {
                    try testing.expect(fail.induced);
                } else {
                    try testing.expectEqual(seq.err.?, e);
                    try testing.expect(diagEql(diag, seq.diag));
                }
                try testing.expectEqual(@as(usize, 0), long.blocks.items.len);
                try testing.expectEqual(@as(usize, 0), scratch.blocks.items.len);
                if (!fail.induced) break;
            }
            try testing.expect(i > 5);
        };
    }
}

test "parser: 512 levels are read and the token at level 513 is refused, in every recursive shape" {
    const a = testing.allocator;
    // The units that fit, by the rule: a collection, a prefix, each ^m, a
    // conditional and the innermost atom take one level, #?@ none.
    // at: which byte of the unit after the last that fits is refused; null
    // is the x after it.
    const Limit = struct { units: usize, at: ?usize = null };
    const limits = [deep_shapes.len]Limit{
        .{ .units = 511 }, // (
        .{ .units = 511 }, // [
        .{ .units = 511, .at = 1 }, // {:k
        .{ .units = 511 }, // #{
        .{ .units = 511 }, // '
        .{ .units = 511 }, // syntax quote
        .{ .units = 511 }, // ~
        .{ .units = 511 }, // @
        .{ .units = 511 }, // #'
        // Metadata is one level further in than its ^, and a map there has its own.
        .{ .units = 511, .at = 1 }, // ^:a
        .{ .units = 510, .at = 2 }, // ^{:a 1}
        .{ .units = 511 }, // #foo
        .{ .units = 511 }, // #_
        .{ .units = 511 }, // #?(:clj
        .{ .units = 510 }, // [ and #?@(:clj [
        .{ .units = 511, .at = 4 }, // #:a{:k
    };
    for (deep_shapes, limits) |sh, limit| {
        errdefer std.debug.print("shape {s}{s}\n", .{ sh.pre, sh.open });
        const fits = try deepSource(a, sh, limit.units);
        defer a.free(fits);
        var p = try Parser.init(a, fits, .{});
        defer p.deinit();
        var tree = try p.parseAllAst();
        tree.deinit();

        const over = try deepSource(a, sh, limit.units + 1);
        defer a.free(over);
        var q = try Parser.init(a, over, .{});
        defer q.deinit();
        try testing.expectError(error.UnexpectedToken, q.parseAllAst());
        try testing.expectEqualStrings("Nesting too deep", q.diag.?.msg.?);
        const unit = sh.pre.len + limit.units * sh.open.len;
        // A conditional may be refused at its feature already.
        if (std.mem.startsWith(u8, sh.open, "#?(")) {
            try testing.expect(q.tape.starts[q.diag.?.pos] > unit);
        } else {
            try testing.expectEqual(unit + (limit.at orelse sh.open.len), q.tape.starts[q.diag.?.pos]);
        }
    }
}

test "parser: a max_depth of 1, 2 and 3" {
    const a = testing.allocator;
    for ([_]struct { u32, []const u8 }{
        .{ 1, "x" },
        .{ 1, "a [] \"s\"" },
        .{ 2, "[x]" },
        .{ 2, "'x" },
        .{ 2, "(() [])" },
        .{ 3, "[[x]]" },
        .{ 3, "''x" },
        .{ 3, "{[] {a b}}" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[1]});
        try testing.expectEqual(case[0], try depthOf(a, case[1]));
    }
}

test "parser: levels cut at the limit wait for more only when they can be closed" {
    const a = testing.allocator;
    // 512 brackets lack closers alone; a prefix lacks a form, which would be one level too deep.
    for ([_]struct { []const u8, usize, bool }{
        .{ "(", 512, true },   .{ "[", 512, true },  .{ "#{", 512, true },
        .{ "'", 511, true },   .{ "#_", 511, true }, .{ "#t ", 511, true },
        .{ "'", 512, false },  .{ "@", 512, false }, .{ "#t ", 512, false },
        .{ "#_", 512, false }, .{ "^", 512, false },
    }) |c| {
        errdefer std.debug.print("{d} x {s}\n", .{ c[1], c[0] });
        const src = try repeatForm(a, c[0], c[1]);
        defer a.free(src);
        var p = try Parser.init(a, src, .{});
        defer p.deinit();
        try testing.expect(std.meta.isError(p.parseAllAst()));
        try testing.expectEqual(c[2], p.failedAtEnd());
    }
}
