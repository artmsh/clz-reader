//! Indexed stage 1 (clz#456 part 4) vs the scalar reference build: tags,
//! starts, ends, newlines must be exactly equal for every input, for every
//! block classifier.
const std = @import("std");
const testing = std.testing;
const reader = @import("clz_reader");
const os = @import("os_lib.zig");
const tape = reader.tape;
const ti = reader.tape_index;
const corpus_lib = @import("corpus_lib.zig");
const alloc_lib = @import("alloc_lib.zig");
const qb = @import("quote_blocks_lib.zig");

const SSSE3 = ti.Classifier.ssse3;
/// Every classifier of this build. `ssse3` is listed wherever it exists, also
/// when it is not `native`: a baseline (SSE2) build picks it at run time
/// (clz#468).
const CLASSIFIERS = .{ ti.Classifier.portable, ti.Classifier.native } ++ if (SSSE3 != void) .{SSSE3} else .{};

/// `ssse3` needs the CPU to have SSSE3; the others always run. Checked in
/// `check` (a runtime `continue` cannot leave an `inline for`).
fn runs(comptime C: type) bool {
    return if (comptime C == SSSE3) ti.hasSsse3() else true;
}

fn check(comptime C: type, a: std.mem.Allocator, src: []const u8) !void {
    if (!runs(C)) return;
    var want = try tape.Tape.buildScalar(a, src);
    defer want.deinit(a);
    var got = try ti.build(C, a, src);
    defer got.deinit(a);
    const ok = std.mem.eql(reader.lexer.TokenTag, want.tags, got.tags) and
        std.mem.eql(u32, want.starts, got.starts) and
        std.mem.eql(u32, want.ends, got.ends) and
        std.mem.eql(u32, want.newlines, got.newlines);
    if (!ok) {
        std.debug.print("tape mismatch ({s}) for src {any}\n", .{ @typeName(C), src });
        return error.TestExpectedEqual;
    }
}

/// `check` on a reused arena (reset per case, capacity kept): the bulk
/// generators run tens of thousands of cases in Debug, where each
/// `testing.allocator` call costs a stack capture.
fn checkReuse(comptime C: type, arena: *std.heap.ArenaAllocator, src: []const u8) !void {
    _ = arena.reset(.retain_capacity);
    try check(C, arena.allocator(), src);
}

const DENSE = "\"\\;#:'@^~`()[]{} \n\t\r,abcdefghijklmnopqrstuvwxyzeNMrRXE0123456789.-+/_?!*&%$=<>|" ++ [_]u8{ 0x00, 0x01, 0x7F, 0x80, 0xC3 };
const CODE = DENSE ++ "\r\n";

const PROBES = [_][]const u8{ "~@x", "::kw", " nil", " true", " false", "\\a", "\\\"", "\"a\\\\\"b\"", "\"\\\"\"", "1.5", "-1", "'a", "''a", "#{}", ":::a", "; c\nx", "\\", "\"abc", "#\"re\"", "12abc", "a#", "#_x" } ++ INLINE_PROBES;

/// clz#469: kinds read without the scalar lexer (numbers, `##` and regexes on
/// the index, other `#` forms inline in a hard zone), and their near misses (still lexed), each
/// placed across the block edges by (d).
const INLINE_PROBES = NUM_PROBES ++ LEXED_NUM_PROBES ++ REGEX_PROBES ++ HASH_PROBES;
const NUM_PROBES = [_][]const u8{ "-", "-a", "+", "+1", "-12", "-1.5", "1.", "-1.", ".5", "-.5", "1..", "1.2.3", "--1", "+-1", "'-1", "-1:k", "123.456789", "1.5abc", "1.5'", "x-1", "1#\"r\"", "1.-2", "12.3.", "-1..5", "1.5-" };
const LEXED_NUM_PROBES = [_][]const u8{ "1.5e3", "1e5", "1/2", "0x1F", "-0x1F", "2r101", "1N", "1.5M", "1.x", "1.5/2" };
const REGEX_PROBES = [_][]const u8{ "#\"\\\"\"", "#\"", "#\"a\\", "#\"\"", "#\"a\"b", "x#\"a\"", "'#\"a\"", "#\"a;b\"\n" };
/// `##`, `#_`, `#'`, `#?`.
const HASH_PROBES = [_][]const u8{ "##Inf", "##-Inf", "###", "##a:b", "##", "#_ #_ a b c", "#_-1", "#_(a)", "#'a/b", "#'-1", "#'a:b", "#'nil", "#?(:clj 1)", "#?@(:clj [1])", "#?", "#?@", "#_", "#'" };

const CorpusBuf = struct {
    a: std.mem.Allocator,
    buf: std.ArrayListUnmanaged(u8) = .empty,
};

fn appendCb(ctx: *CorpusBuf, _: std.mem.Allocator, _: []const u8, src: []const u8) anyerror!void {
    try ctx.buf.appendSlice(ctx.a, src);
    try ctx.buf.append(ctx.a, '\n');
}

/// The corpus concatenation of `bench/reader_bench.zig` `appendCorpus`:
/// every file of both roots, each followed by `'\n'`. Owned by `a`.
fn loadCorpus(a: std.mem.Allocator) ![]const u8 {
    var ctx: CorpusBuf = .{ .a = a };
    _ = try corpus_lib.walkCorpusWith(a, corpus_lib.SRC, &ctx, appendCb);
    _ = try corpus_lib.walkCorpusWith(a, corpus_lib.TESTS, &ctx, appendCb);
    return ctx.buf.items;
}

test "index: (a) whole corpus and core.clj" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const corpus = try loadCorpus(arena.allocator());
    const core = try corpus_lib.readFile(arena.allocator(), corpus_lib.CORE);
    inline for (CLASSIFIERS) |C| {
        try check(C, testing.allocator, corpus);
        try check(C, testing.allocator, core);
    }
}

fn fileCb(comptime C: type) fn (void, std.mem.Allocator, []const u8, []const u8) anyerror!void {
    return struct {
        fn f(_: void, a: std.mem.Allocator, _: []const u8, src: []const u8) anyerror!void {
            try check(C, a, src);
        }
    }.f;
}

test "index: (b) every corpus file" {
    inline for (CLASSIFIERS) |C| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const n = try corpus_lib.walkCorpusWith(a, corpus_lib.SRC, {}, fileCb(C)) + try corpus_lib.walkCorpusWith(a, corpus_lib.TESTS, {}, fileCb(C));
        try testing.expectEqual(corpus_lib.FILES, n);
    }
}

test "index: (c) seeded random sources" {
    const SEED = 0x4564_c;
    const BOUNDARY_LENS = [_]usize{ 63, 64, 65, 127, 128, 129, 191, 192, 193 };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    inline for (CLASSIFIERS) |C| {
        var prng = std.Random.DefaultPrng.init(SEED);
        const rng = prng.random();
        var buf: [256]u8 = undefined;
        for (0..20_000) |i| {
            const n = if (i % 2 == 0) rng.uintAtMost(usize, 200) else BOUNDARY_LENS[rng.uintLessThan(usize, BOUNDARY_LENS.len)];
            const alpha: []const u8 = if ((i / 2) % 2 == 0) DENSE else CODE;
            for (buf[0..n]) |*c| c.* = alpha[rng.uintLessThan(usize, alpha.len)];
            checkReuse(C, &arena, buf[0..n]) catch |e| {
                std.debug.print("(c) seed 0x{x} case {d}\n", .{ SEED, i });
                return e;
            };
        }
    }
}

test "index: (d) boundary probes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [256]u8 = undefined;
    inline for (CLASSIFIERS) |C| {
        for (PROBES) |probe| {
            for (0..probe.len + 1) |k| {
                for ([_]u8{ ' ', 'x' }) |filler| {
                    for ([_][]const u8{ "", " " }) |tail| {
                        for ([_]usize{ 64, 128 }) |edge| {
                            const pre = edge - k;
                            @memset(buf[0..pre], filler);
                            @memcpy(buf[pre..][0..probe.len], probe);
                            @memcpy(buf[pre + probe.len ..][0..tail.len], tail);
                            try checkReuse(C, &arena, buf[0 .. pre + probe.len + tail.len]);
                        }
                    }
                }
            }
        }
    }
}

test "index: (d2) long cross-block zones" {
    const HEADS = [_][]const u8{ "#\"", "#tag.x", "##", "#:ns{", "123456789012", "\"", "\\abcdef", ";" };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [512]u8 = undefined;
    inline for (CLASSIFIERS) |C| {
        for (HEADS) |head| {
            const quoted = head[head.len - 1] == '"';
            for ([_]usize{ 70, 140, 200 }) |body| {
                for (0..70) |off| {
                    var n: usize = 0;
                    @memset(buf[0..off], ' ');
                    n = off;
                    @memcpy(buf[n..][0..head.len], head);
                    n += head.len;
                    for (0..body) |i| {
                        buf[n] = if (i % 50 == 49) '\n' else 'x';
                        n += 1;
                    }
                    if (quoted) {
                        buf[n] = '"';
                        n += 1;
                    }
                    @memcpy(buf[n..][0..3], " q\n");
                    n += 3;
                    try checkReuse(C, &arena, buf[0..n]);
                }
            }
        }
    }
}

test "index: (e) corpus mutations" {
    var corpus_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer corpus_arena.deinit();
    const corpus = try loadCorpus(corpus_arena.allocator());
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [2300 + 8]u8 = undefined;
    inline for (CLASSIFIERS) |C| {
        var prng = std.Random.DefaultPrng.init(0x4564_e);
        const rng = prng.random();
        for (0..3000) |i| {
            const wl = rng.intRangeAtMost(usize, 256, 2300);
            const w0 = rng.uintAtMost(usize, corpus.len - wl);
            @memcpy(buf[0..wl], corpus[w0..][0..wl]);
            var n = wl;
            const nmut = rng.intRangeAtMost(usize, 1, 8);
            for (0..nmut) |_| {
                const pos = rng.uintAtMost(usize, n);
                const c = DENSE[rng.uintLessThan(usize, DENSE.len)];
                switch (rng.uintLessThan(u8, 3)) {
                    0 => { // insert
                        std.mem.copyBackwards(u8, buf[pos + 1 .. n + 1], buf[pos..n]);
                        buf[pos] = c;
                        n += 1;
                    },
                    1 => if (pos < n) { // delete
                        std.mem.copyForwards(u8, buf[pos .. n - 1], buf[pos + 1 .. n]);
                        n -= 1;
                    },
                    else => if (pos < n) {
                        buf[pos] = c;
                    },
                }
            }
            checkReuse(C, &arena, buf[0..n]) catch |e| {
                std.debug.print("(e) seed 0x4564e case {d}\n", .{i});
                return e;
            };
        }
    }
}

/// Sources from `fuzzSources` (the local long run sets `CLZ_FUZZ_470`).
const FUZZ_SOURCES = 300;

/// `CLZ_FUZZ_470=N`: N sources, each checked at every prefix and suffix.
/// Unset: `FUZZ_SOURCES`, each at 8 random cuts.
fn fuzzSources() !?usize {
    const v = os.getenvOwned(testing.allocator, "CLZ_FUZZ_470") catch |e| switch (e) {
        error.EnvironmentVariableNotFound => return null,
        else => return e,
    };
    defer testing.allocator.free(v);
    return try std.fmt.parseInt(usize, v, 10);
}

test "index: (f) quote-only block regimes, prefixes and suffixes (clz#470)" {
    const long = try fuzzSources();
    const sources = long orelse FUZZ_SOURCES;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var cov: qb.Coverage = .{};
    var cases: u64 = 0;
    var buf: [7 * 64]u8 = undefined;
    inline for (CLASSIFIERS, 0..) |C, ci| {
        var prng = std.Random.DefaultPrng.init(0x470);
        const rng = prng.random();
        for (0..sources) |i| {
            const src = qb.generate(rng, &buf, rng.intRangeAtMost(usize, 1, 6));
            if (ci == 0) {
                _ = arena.reset(.retain_capacity);
                const t = try tape.Tape.buildScalar(arena.allocator(), src);
                cov.add(qb.coverage(src, t));
            }
            const cuts = if (long != null) src.len + 1 else 8;
            for (0..cuts) |j| {
                const k = if (long != null) j else rng.uintAtMost(usize, src.len);
                inline for (.{ true, false }) |prefix| {
                    const cut = if (prefix) src[0..k] else src[k..];
                    checkReuse(C, &arena, cut) catch |e| {
                        std.debug.print("(f) seed 0x470 source {d} {s} {d}\n", .{ i, if (prefix) "prefix" else "suffix", k });
                        return e;
                    };
                    cases += 1;
                }
            }
        }
    }
    if (long != null) std.debug.print("(f) {d} sources, {d} cases; coverage {any}\n", .{ sources, cases, cov });
    // The generator keeps reaching every fast-path entry and both exits.
    if (!cov.complete()) {
        std.debug.print("(f) coverage {any}\n", .{cov});
        return error.TestUnexpectedResult;
    }
}

test "index: hard token at EOF" {
    const CASES = [_][]const u8{ "-1", "#\"x", "1.5", "##Inf", "\\", "a -1", corpus_lib.strTimes("x", 63) ++ "-1" };
    inline for (CLASSIFIERS) |C| {
        for (CASES) |src| try check(C, testing.allocator, src);
    }
}

test "index: fallback resume skips blocks, newlines kept" {
    const CASES = [_][]const u8{
        "-1 " ++ "\"" ++ corpus_lib.strTimes("ab\n", 60) ++ "\" z",
        "#_" ++ corpus_lib.strTimes(";c\n", 50) ++ "x",
    };
    inline for (CLASSIFIERS) |C| {
        for (CASES) |src| try check(C, testing.allocator, src);
    }
}

test "index: keyword prefilter false positives" {
    const CASES = [_][]const u8{ "nils true? falsey nil true false (nil)", corpus_lib.strTimes("x", 61) ++ " nil" ++ " truex" };
    inline for (CLASSIFIERS) |C| {
        for (CASES) |src| try check(C, testing.allocator, src);
    }
}

test "index: NUL and non-ASCII" {
    const CASES = [_][]const u8{ "a\x00b", corpus_lib.strTimes("\x00", 70), "\"\x00\"", "é", "aé b", "(:kλ)", "a\u{3000}b", "\u{2003}\u{2003}(", "\\\u{3000}a", "\\a\u{2028}", "nil\u{3000}", "1\u{3000}2", corpus_lib.strTimes("a", 63) ++ "é" ++ "b" };
    inline for (CLASSIFIERS) |C| {
        for (CASES) |src| try check(C, testing.allocator, src);
    }
}

fn buildAndFree(a: std.mem.Allocator, src: []const u8) !void {
    var t = try ti.build(ti.Classifier.native, a, src);
    t.deinit(a);
}

test "index: survives every allocation failure point" {
    try alloc_lib.checkAllAllocationFailures(buildAndFree, .{"(defn f [x] \"s\" ;c\n -1 #\"r\" nil)"});
    // Token- and newline-dense: forces both column regrows past the initial
    // capacity.
    try alloc_lib.checkAllAllocationFailures(buildAndFree, .{corpus_lib.strTimes("()", 100) ++ corpus_lib.strTimes("\n", 100) ++ "-1 x"});
}

/// Per-byte definition of every plane (spec §1).
fn expectPlanes(p: ti.Planes, lane: u6, c: u8) !void {
    const b = struct {
        fn at(m: u64, l: u6) bool {
            return (m >> l) & 1 != 0;
        }
    }.at;
    try testing.expectEqual(reader.lexer.char_class[c] & reader.lexer.SYMBOL_CHAR != 0, b(p.sym, lane));
    try testing.expectEqual(c == ':', b(p.colon, lane));
    try testing.expectEqual(c == '\'', b(p.apos, lane));
    try testing.expectEqual(c == '~', b(p.tilde, lane));
    try testing.expectEqual(c >= '0' and c <= '9', b(p.digit, lane));
    try testing.expectEqual(c == '#', b(p.hash, lane));
    try testing.expectEqual(c == '+' or c == '-', b(p.plus_minus, lane));
    try testing.expectEqual(c == '@', b(p.at, lane));
    try testing.expectEqual(reader.lexer.char_class[c] & reader.lexer.WHITESPACE != 0, b(p.ws, lane));
    try testing.expectEqual(c == '"', b(p.quote, lane));
    try testing.expectEqual(c == '\\', b(p.bslash, lane));
    try testing.expectEqual(c == ';', b(p.semi, lane));
    try testing.expectEqual(c == '\n', b(p.nl, lane));
    try testing.expectEqual(c == 'n' or c == 't' or c == 'f', b(p.ntf, lane));
    try testing.expectEqual(c == 'i' or c == 'r' or c == 'a', b(p.ira, lane));
}

test "index: classifier planes match per-byte class definitions" {
    inline for (CLASSIFIERS) |C| {
        for (0..256) |ci| {
            const c: u8 = @intCast(ci);
            for (0..64) |lane_i| {
                if (!runs(C)) continue;
                const lane: u6 = @intCast(lane_i);
                // `"` is in one class of its own.
                var block: [64]u8 = @splat('"');
                block[lane] = c;
                const p = C.classify(&block);
                expectPlanes(p, lane, c) catch |e| {
                    std.debug.print("{s}: byte 0x{x} lane {d}\n", .{ @typeName(C), c, lane });
                    return e;
                };
                // The other lanes hold their `"` and nothing else.
                const others = ~(@as(u64, 1) << lane);
                inline for (@typeInfo(ti.Planes).@"struct".field_names) |name| {
                    const want: u64 = if (comptime std.mem.eql(u8, name, "quote")) others else 0;
                    try testing.expectEqual(want, @field(p, name) & others);
                }
            }
        }
    }
}

test "index: fallback resume exactly at a block edge after a multi-block jump" {
    // A regex whose closing `"` sits at byte r-1 for r
    // at and around each block edge, then a token whose start depends on the
    // carried previous-block planes at bit 0.
    const SUFFIXES = [_][]const u8{ "x", "'a", ":k", "::k", "#{}", "~@x", "1", "-1", "nil" };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [256]u8 = undefined;
    inline for (CLASSIFIERS) |C| {
        for ([_]usize{ 64, 128, 192 }) |edge| {
            for ([_]usize{ edge - 1, edge, edge + 1 }) |r| {
                for (SUFFIXES) |suffix| {
                    buf[0] = '#';
                    buf[1] = '"';
                    @memset(buf[2 .. r - 1], 'a');
                    buf[r - 1] = '"';
                    @memcpy(buf[r..][0..suffix.len], suffix);
                    try checkReuse(C, &arena, buf[0 .. r + suffix.len]);
                }
            }
        }
    }
}

test "index: neon planes equal portable planes for every byte at every lane" {
    // Comptime: off aarch64 `Classifier.neon` is `void` and must not be analyzed.
    if (comptime @import("builtin").cpu.arch != .aarch64) return error.SkipZigTest;
    var b: usize = 0;
    while (b < 256) : (b += 1) {
        for (0..64) |lane| {
            var block: [64]u8 = @splat('a');
            block[lane] = @intCast(b);
            const p = ti.Classifier.portable.classify(&block);
            const n = ti.Classifier.neon.classify(&block);
            try testing.expectEqualDeep(p, n);
        }
    }
}

test "index: (c2) seeded number- and dispatch-heavy sources (clz#469)" {
    // Signs, digits, dots, `#` dispatch bytes and the `readNumber` suffix
    // letters, dense enough that most atoms are numbers or `#` forms.
    const ALPHA = "0123456789012345.....----++##########\"\"\"__''??@@/eExXrRNM:abfn \n\\;()";
    const LENS = [_]usize{ 63, 64, 65, 127, 128, 129 };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    inline for (CLASSIFIERS) |C| {
        var prng = std.Random.DefaultPrng.init(0x469);
        const rng = prng.random();
        var buf: [160]u8 = undefined;
        for (0..10_000) |i| {
            const n = if (i % 2 == 0) rng.uintAtMost(usize, 140) else LENS[rng.uintLessThan(usize, LENS.len)];
            for (buf[0..n]) |*c| c.* = ALPHA[rng.uintLessThan(usize, ALPHA.len)];
            checkReuse(C, &arena, buf[0..n]) catch |e| {
                std.debug.print("(c2) seed 0x469 case {d}\n", .{i});
                return e;
            };
        }
    }
}

/// Hard zones entered and tokens lexed by the scalar `Lexer` in a
/// whole-source index build of `src`.
fn fallbacks(comptime C: type, a: std.mem.Allocator, src: []const u8) !ti.Out.Diag {
    var out = try ti.Out.initTokens(a, src.len + 2);
    defer out.deinit(a);
    const blocks: ti.Blocks = .init(src);
    _ = try ti.indexRange(C, false, a, &out, &blocks, src, .{}, @intCast(src.len));
    return out.diag;
}

test "index: inlined hard kinds never reach the scalar lexer (clz#469)" {
    // Dispatch forms (on the index, or inline in a hard zone): no lexer token.
    const INLINE = [_][]const u8{ "#\"re\"", "#\"a\\\"b\"", "#\"open", "##Inf", "##-Inf", "#_(a)", "#_ #_ a b c", "#?(:clj 1)", "#?@(:clj [1])", "#(x)", "#{1}" };
    // An inline prefix whose symbol the lexer reads: exactly one lexer token.
    const ONE = [_][]const u8{ "#'a/b", "#'x", "#_x" };
    // Numbers tagged on the index: no hard zone while inside one block.
    const MASK = [_][]const u8{ "-1", "+12", "1.5", "-1.5", "12.", "-0.25" };
    const LEXED = [_][]const u8{ "1/2", "0x1F", "2r101", "1N", "1.5M", "1e5", "-2.5e-3", "1.2.3", "1.e5", "#inst \"x\"", "#:a{}", "''a", "1#_2", "1'a" };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [128]u8 = undefined;
    inline for (CLASSIFIERS) |C| {
        // `fallbacks` runs the classifier: SSSE3 only where the CPU has it.
        if (runs(C)) {
            // Every offset from 0 to 70: the form at bits 62, 63 and 0 too.
            for (0..71) |off| {
                @memset(buf[0..off], ' ');
                for (INLINE ++ ONE ++ MASK ++ LEXED, 0..) |form, i| {
                    @memcpy(buf[off..][0..form.len], form);
                    @memcpy(buf[off + form.len ..][0..2], " z");
                    const src = buf[0 .. off + form.len + 2];
                    _ = arena.reset(.retain_capacity);
                    try check(C, arena.allocator(), src);
                    const f = try fallbacks(C, arena.allocator(), src);
                    const in_block = off + form.len <= 64 or off >= 64;
                    const ok = if (i < INLINE.len)
                        f.lexer_fallbacks == 0
                    else if (i < INLINE.len + ONE.len)
                        f.lexer_fallbacks == 1
                    else if (i < INLINE.len + ONE.len + MASK.len)
                        !in_block or f.hard_zones == 0
                    else
                        f.lexer_fallbacks > 0;
                    if (!ok) {
                        std.debug.print("{s}: {s} at offset {d}: {d} zones, {d} lexed\n", .{ @typeName(C), form, off, f.hard_zones, f.lexer_fallbacks });
                        return error.TestUnexpectedResult;
                    }
                }
            }
            // Inside a block, numbers, `##` and regexes are not even hard zones.
            try testing.expectEqual(ti.Out.Diag{ .hard_zones = 0, .lexer_fallbacks = 0 }, try fallbacks(C, arena.allocator(), "(f -1 +2 3.5 -4.25 6. 0 12 ##Inf ##-Inf #\"a\\\"b\" x a:b ::k:l é)"));
        }
    }
}

test "index: ssse3 planes equal portable planes for every byte at every lane" {
    // Comptime: where `Classifier.ssse3` is `void` it must not be analyzed.
    if (comptime SSSE3 == void) return error.SkipZigTest;
    if (!ti.hasSsse3()) return error.SkipZigTest;
    for ([_]u8{ 'a', 0x00, 0xFF }) |fill| {
        var b: usize = 0;
        while (b < 256) : (b += 1) {
            for (0..64) |lane| {
                var block: [64]u8 = @splat(fill);
                block[lane] = @intCast(b);
                const p = ti.Classifier.portable.classify(&block);
                const n = SSSE3.classify(&block);
                try testing.expectEqualDeep(p, n);
            }
        }
    }
}

// clz#471: `Out.emit`/`emitNewlines` store through raw column pointers; the
// only bound is the `SLACK` reserved before each call. Worst case per block is
// 64 starts, 64 ends and 64 newlines, far above the `n / 2` and `n / 32`
// pre-sizing, so the columns regrow between emissions too.
test "index: dense worst case, every byte a token or a newline (clz#471)" {
    comptime std.debug.assert(ti.SLACK >= 64);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [64 * 9 + 3]u8 = undefined;
    // Period-p fills: all tokens, all newlines, alternating, and a hard
    // zone (`#{`, `''`, `#_`) inside every block, at every block offset.
    const fills = [_][]const u8{ "(", "\n", "(\n", ")]", "((((#{((", "((((''(((((", "((((((#_(", "a(" };
    inline for (CLASSIFIERS) |C| {
        for (fills) |f| for ([_]usize{ 1, 63, 64, 65, 127, 128, 129, 64 * 8, buf.len }) |n| for (0..f.len) |shift| {
            for (buf[0..n], 0..) |*c, i| c.* = f[(i + shift) % f.len];
            try checkReuse(C, &arena, buf[0..n]);
        };
    }
}

test "index: (g) a three-byte space, its near misses and cut sequences over a block edge, beside every kind of token" {
    const wides = [_][]const u8{ "\u{1680}", "\u{2003}", "\u{2028}", "\u{205f}", "\u{3000}", "\u{2007}", "\u{200b}", "\u{202f}", "\u{3001}", "\xe2\x80", "\xe3" };
    const befores = [_][]const u8{ "", "abc", ":k", "::k", "12", "-1", "1.5", "nil", "true", "\\a", "\\", "\\newline", "#", "##", "#:n", "#t", "\"s\"", "\"", ";c", "-", "'", "(" };
    const afters = [_][]const u8{ "", "a", "1", "'", "\"s\"", "\\", ":k", ";c\n", ")" };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [128]u8 = undefined;
    inline for (CLASSIFIERS) |C| {
        for (wides) |wide| for (befores) |before| for (afters) |after| for ([_]u8{ ' ', 'x' }) |filler| {
            // The first k bytes of the character end the block.
            for (0..wide.len + 1) |k| {
                const pre = 64 - k - before.len;
                @memset(buf[0..pre], filler);
                var n = pre;
                for ([_][]const u8{ before, wide, after }) |part| {
                    @memcpy(buf[n..][0..part.len], part);
                    n += part.len;
                }
                try checkReuse(C, &arena, buf[0..n]);
            }
        };
    }
}
