//! Indexed stage 1 (clz#456 part 4) vs the scalar reference build: tags,
//! starts, ends, newlines must be exactly equal for every input, for every
//! block classifier.
const std = @import("std");
const testing = std.testing;
const clz = @import("clz");
const tape = clz.tape;
const ti = clz.tape_index;
const o = @import("reader_grammar_oracle_lib.zig");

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
    const ok = std.mem.eql(clz.lexer.TokenTag, want.tags, got.tags) and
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

const PROBES = [_][]const u8{ "~@x", "::kw", " nil", " true", " false", "\\a", "\\\"", "\"a\\\\\"b\"", "\"\\\"\"", "1.5", "-1", "'a", "''a", "#{}", ":::a", "; c\nx", "\\", "\"abc", "#\"re\"", "12abc", "a#", "#_x" };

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
    _ = try o.walkCorpusWith(a, "src/clj", &ctx, appendCb);
    _ = try o.walkCorpusWith(a, "test/clojure", &ctx, appendCb);
    return ctx.buf.items;
}

test "index: (a) whole corpus and core.clj" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const corpus = try loadCorpus(arena.allocator());
    const core = try o.readFile(arena.allocator(), "src/clj/clz/core.clj");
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
        const n = try o.walkCorpusWith(a, "src/clj", {}, fileCb(C)) + try o.walkCorpusWith(a, "test/clojure", {}, fileCb(C));
        try testing.expectEqual(@as(usize, 94), n);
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

test "index: hard token at EOF" {
    const CASES = [_][]const u8{ "-1", "#\"x", "1.5", "##Inf", "\\", "a -1", "x" ** 63 ++ "-1" };
    inline for (CLASSIFIERS) |C| {
        for (CASES) |src| try check(C, testing.allocator, src);
    }
}

test "index: fallback resume skips blocks, newlines kept" {
    const CASES = [_][]const u8{
        "-1 " ++ "\"" ++ ("ab\n" ** 60) ++ "\" z",
        "#_" ++ (";c\n" ** 50) ++ "x",
    };
    inline for (CLASSIFIERS) |C| {
        for (CASES) |src| try check(C, testing.allocator, src);
    }
}

test "index: keyword prefilter false positives" {
    const CASES = [_][]const u8{ "nils true? falsey nil true false (nil)", "x" ** 61 ++ " nil" ++ " truex" };
    inline for (CLASSIFIERS) |C| {
        for (CASES) |src| try check(C, testing.allocator, src);
    }
}

test "index: NUL and non-ASCII" {
    const CASES = [_][]const u8{ "a\x00b", "\x00" ** 70, "\"\x00\"", "é", "aé b", "(:kλ)", "a" ** 63 ++ "é" ++ "b" };
    inline for (CLASSIFIERS) |C| {
        for (CASES) |src| try check(C, testing.allocator, src);
    }
}

fn buildAndFree(a: std.mem.Allocator, src: []const u8) !void {
    var t = try ti.build(ti.Classifier.native, a, src);
    t.deinit(a);
}

test "index: survives every allocation failure point" {
    try testing.checkAllAllocationFailures(testing.allocator, buildAndFree, .{"(defn f [x] \"s\" ;c\n -1 #\"r\" nil)"});
    // Token- and newline-dense: forces both column regrows past the initial
    // capacity.
    try testing.checkAllAllocationFailures(testing.allocator, buildAndFree, .{("()" ** 100) ++ ("\n" ** 100) ++ "-1 x"});
}

/// Per-byte definition of every plane (spec §1); 0x00 is in no class.
fn expectPlanes(p: ti.Planes, lane: u6, c: u8) !void {
    const b = struct {
        fn at(m: u64, l: u6) bool {
            return (m >> l) & 1 != 0;
        }
    }.at;
    try testing.expectEqual(clz.lexer.char_class[c] & clz.lexer.SYMBOL_CHAR != 0, b(p.sym, lane));
    try testing.expectEqual(c == ':', b(p.colon, lane));
    try testing.expectEqual(c == '\'', b(p.apos, lane));
    try testing.expectEqual(c == '~', b(p.tilde, lane));
    try testing.expectEqual(c >= '0' and c <= '9', b(p.digit, lane));
    try testing.expectEqual(c == '#', b(p.hash, lane));
    try testing.expectEqual(c == '+' or c == '-', b(p.plus_minus, lane));
    try testing.expectEqual(c == '@', b(p.at, lane));
    try testing.expectEqual(std.mem.indexOfScalar(u8, " \t\r\n,", c) != null, b(p.ws, lane));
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
                var block = [_]u8{0} ** 64;
                block[lane] = c;
                const p = C.classify(&block);
                expectPlanes(p, lane, c) catch |e| {
                    std.debug.print("{s}: byte 0x{x} lane {d}\n", .{ @typeName(C), c, lane });
                    return e;
                };
                // Only `lane` may be set: 0x00 is in no class.
                inline for (@typeInfo(ti.Planes).@"struct".fields) |f| {
                    try testing.expectEqual(@as(u64, 0), @field(p, f.name) & ~(@as(u64, 1) << lane));
                }
            }
        }
    }
}

test "index: fallback resume exactly at a block edge after a multi-block jump" {
    // A regex (hard, scalar-lexed) whose closing `"` sits at byte r-1 for r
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
            var block = [_]u8{'a'} ** 64;
            block[lane] = @intCast(b);
            const p = ti.Classifier.portable.classify(&block);
            const n = ti.Classifier.neon.classify(&block);
            try testing.expectEqualDeep(p, n);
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
                var block = [_]u8{fill} ** 64;
                block[lane] = @intCast(b);
                const p = ti.Classifier.portable.classify(&block);
                const n = SSSE3.classify(&block);
                try testing.expectEqualDeep(p, n);
            }
        }
    }
}
