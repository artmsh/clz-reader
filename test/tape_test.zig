const std = @import("std");
const testing = std.testing;
const reader = @import("clz_reader");
const tape = reader.tape;
const Lexer = reader.lexer.Lexer;
const Parser = reader.parser.Parser;
const corpus_lib = @import("corpus_lib.zig");
const alloc_lib = @import("alloc_lib.zig");

const EDGE_CASES = [_][]const u8{
    "",
    "   \n\t , ,",
    "; only a comment",
    "; comment\n; another\n",
    "(a b)",
    "(a b)\n",
    "(a\r\nb)\r\n:k",
    "\"ab\ncd\nef\" :done",
    "(défini \"ñandú\" :ключ)",
    "#",
    "(a #)",
    "\"unterminated",
    "\\",
    "(a \\",
    "\x01",
    "(a) \x7f",
    "#_",
    "(a #_)",
    "#?@(:clj [1 2] :default [3 4])",
    "[#?@(:clj [1] :default [2 3])]",
    ":kw ::auto #\"re+g\" :a/b ::al/b",
    "sym",
    "12",
    "\"s\"",
    "#{1 2} #(inc %) #'v @a ^:m x `(a ~b ~@c) 'q",
    "{:a 1 :b}",
    "(a]",
    ")",
    "#:ns{:a 1} #::{:b 2} #inst \"2020-01-01\" ##Inf ##-Inf ##NaN",
    "1/2 12N 1.5M 0x1F -0xff \\a \\newline \\( \\u0041",
    // Regression coverage for #456 part 2 R9: unterminated `#"...` regex's
    // `.err` token has a `#` prefix the tape must strip from its lexeme
    // start but not from its span start.
    "#\"abc",
    "x#\"abc",
    "(#\"a",
    "#)",
};

/// Generates sources that exercise the vector-boundary paths of
/// `lexer.readStringAs`/`findQuoteOrBackslash` (16 bytes/step) and
/// `tape.scanNewlines` (64 bytes/step): the differential corpus (94 fixed
/// files) and `EDGE_CASES` (all < 64 bytes, strings < 16 bytes) only cross
/// those boundaries by chance. Calls `f(ctx, allocator, tag, src)` once per
/// generated case, each on its own arena rooted at `base`, and returns the
/// case count.
fn forEachSimdBoundaryCase(
    base: std.mem.Allocator,
    ctx: anytype,
    comptime f: fn (@TypeOf(ctx), std.mem.Allocator, []const u8, []const u8) anyerror!void,
) anyerror!usize {
    const BS: u8 = 92; // '\\', built as a byte value — never a typed escape.
    var count: usize = 0;

    var n: usize = 0;
    while (n <= 40) : (n += 1) {
        inline for (.{ false, true }) |regex| {
            const prefix: usize = if (regex) 1 else 0;

            // Family A: quote-escape landing at every offset across (and
            // past) the 16-byte vector window: `"`+N*'a'+BS+`"`+'b'+`"`.
            {
                var arena = std.heap.ArenaAllocator.init(base);
                defer arena.deinit();
                const a = arena.allocator();
                const s = try a.alloc(u8, prefix + n + 5);
                var i: usize = 0;
                if (regex) {
                    s[i] = '#';
                    i += 1;
                }
                s[i] = '"';
                i += 1;
                @memset(s[i .. i + n], 'a');
                i += n;
                s[i] = BS;
                i += 1;
                s[i] = '"';
                i += 1;
                s[i] = 'b';
                i += 1;
                s[i] = '"';
                i += 1;
                try f(ctx, a, "simd-quote-escape", s);
                count += 1;
            }

            // Family B: backslash-escape right before the closing quote:
            // `"`+N*'a'+BS+BS+`"`.
            {
                var arena = std.heap.ArenaAllocator.init(base);
                defer arena.deinit();
                const a = arena.allocator();
                const s = try a.alloc(u8, prefix + n + 4);
                var i: usize = 0;
                if (regex) {
                    s[i] = '#';
                    i += 1;
                }
                s[i] = '"';
                i += 1;
                @memset(s[i .. i + n], 'a');
                i += n;
                s[i] = BS;
                i += 1;
                s[i] = BS;
                i += 1;
                s[i] = '"';
                i += 1;
                try f(ctx, a, "simd-bslash-escape", s);
                count += 1;
            }

            // Family C: unterminated string ending mid-escape at EOF:
            // `"`+N*'a'+BS.
            {
                var arena = std.heap.ArenaAllocator.init(base);
                defer arena.deinit();
                const a = arena.allocator();
                const s = try a.alloc(u8, prefix + n + 2);
                var i: usize = 0;
                if (regex) {
                    s[i] = '#';
                    i += 1;
                }
                s[i] = '"';
                i += 1;
                @memset(s[i .. i + n], 'a');
                i += n;
                s[i] = BS;
                i += 1;
                try f(ctx, a, "simd-unterminated", s);
                count += 1;
            }
        }
    }

    // Newline filler sweep: `a b\n`-style filler at every length 0..200.
    var l: usize = 0;
    while (l <= 200) : (l += 1) {
        var arena = std.heap.ArenaAllocator.init(base);
        defer arena.deinit();
        const a = arena.allocator();
        const pattern = "a b\n";
        const s = try a.alloc(u8, l);
        for (s, 0..) |*c, idx| c.* = pattern[idx % pattern.len];
        try f(ctx, a, "simd-newline-filler", s);
        count += 1;
    }

    // Newline exactly at a 64-byte SIMD block boundary offset, as the last byte.
    for ([_]usize{ 63, 64, 127, 128 }) |off| {
        var arena = std.heap.ArenaAllocator.init(base);
        defer arena.deinit();
        const a = arena.allocator();
        const s = try a.alloc(u8, off + 1);
        @memset(s, 'a');
        s[off] = '\n';
        try f(ctx, a, "simd-newline-boundary", s);
        count += 1;
    }

    // Newline as the very last byte of sources at block-relevant lengths.
    for ([_]usize{ 64, 128, 200 }) |length| {
        var arena = std.heap.ArenaAllocator.init(base);
        defer arena.deinit();
        const a = arena.allocator();
        const s = try a.alloc(u8, length);
        @memset(s, 'a');
        s[length - 1] = '\n';
        try f(ctx, a, "simd-newline-last-byte", s);
        count += 1;
    }

    // Fully-set block masks: all-newline sources of length 64 and 128.
    for ([_]usize{ 64, 128 }) |length| {
        var arena = std.heap.ArenaAllocator.init(base);
        defer arena.deinit();
        const a = arena.allocator();
        const s = try a.alloc(u8, length);
        @memset(s, '\n');
        try f(ctx, a, "simd-all-newlines", s);
        count += 1;
    }

    return count;
}

/// Naive reference: walk the source byte by byte, exactly as master's
/// Lexer.advance did.
fn naiveLineCol(src: []const u8, x: u32) tape.LineCol {
    var line: u32 = 1;
    var col: u32 = 1;
    for (src[0..x]) |c| {
        if (c == '\n') {
            line += 1;
            col = 1;
        } else col += 1;
    }
    return .{ .line = line, .col = col };
}

/// Checks invariants T1–T4 of spec §1 and the §2 derivation over `src`.
fn checkTape(a: std.mem.Allocator, src: []const u8) !void {
    var t = try tape.Tape.build(a, src);
    defer t.deinit(a);
    const n = t.len();
    try testing.expect(n >= 1);
    // T3: exactly one eof, last, at source.len
    try testing.expectEqual(reader.lexer.TokenTag.eof, t.tags[n - 1]);
    try testing.expectEqual(@as(u32, @intCast(src.len)), t.starts[n - 1]);
    try testing.expectEqual(@as(u32, @intCast(src.len)), t.ends[n - 1]);
    // T1/T2 + agreement with the lexer's own token stream
    var lx = Lexer.init(src);
    var cur: tape.LineCursor = .{};
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const tok = lx.next();
        try testing.expectEqual(tok.tag, t.tags[i]);
        // Independent of the tape's own derivation: the tape's start must
        // match the lexer's own `tok_start`, not merely be self-consistent
        // with how the tape re-derives a lexeme start from it.
        try testing.expectEqual(lx.tok_start, t.starts[i]);
        try testing.expectEqualStrings(tok.lexeme, t.lexeme(i));
        try testing.expect(t.starts[i] <= t.ends[i]);
        if (i + 1 < n) try testing.expect(t.ends[i] <= t.starts[i + 1]);
        const sp = t.span(i, &cur);
        const s = naiveLineCol(src, t.starts[i]);
        const e = naiveLineCol(src, t.ends[i]);
        try testing.expectEqual(s.line, sp.start_line);
        try testing.expectEqual(s.col, sp.start_col);
        try testing.expectEqual(e.line, sp.end_line);
        try testing.expectEqual(e.col, sp.end_col);
        try testing.expectEqual(t.starts[i], sp.start);
        try testing.expectEqual(t.ends[i], sp.end);
    }
    // T4
    var nl: usize = 0;
    for (src, 0..) |c, off| {
        if (c == '\n') {
            try testing.expectEqual(@as(u32, @intCast(off)), t.newlines[nl]);
            nl += 1;
        }
    }
    try testing.expectEqual(nl, t.newlines.len);
}

test "tape: edge cases" {
    for (EDGE_CASES) |src| try checkTape(testing.allocator, src);
}

test "tape: SIMD boundary cases" {
    const n = try forEachSimdBoundaryCase(testing.allocator, {}, corpusCb);
    try testing.expect(n > 0);
}

test "tape: whole corpus" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = try corpus_lib.walkCorpusWith(a, corpus_lib.SRC, {}, corpusCb) + try corpus_lib.walkCorpusWith(a, corpus_lib.TESTS, {}, corpusCb);
    try testing.expectEqual(corpus_lib.FILES, n);
}

fn corpusCb(_: void, a: std.mem.Allocator, _: []const u8, src: []const u8) anyerror!void {
    try checkTape(a, src);
}

test "tape: sources of 2^32 - 1 bytes or more are rejected before any byte is read" {
    if (@sizeOf(usize) < 8) return error.SkipZigTest;
    const one = [_]u8{'x'};
    // Safety: each slice claims far more bytes than the 1-byte buffer behind
    // it. `Tape.build` checks `source.len` before touching any byte, so
    // nothing past index 0 is ever read; this only exercises the length guard.
    const p: [*]const u8 = &one;
    // Exactly at the new threshold: token count would be `maxInt(u32) + 1`
    // (one token per byte, plus the trailing `.eof`), which overflows u32 —
    // this must be rejected even though it's `== maxInt(u32)`, not `>`.
    const at_limit: []const u8 = p[0..std.math.maxInt(u32)];
    try testing.expectError(error.SourceTooLarge, tape.Tape.build(testing.allocator, at_limit));
    const past_limit: []const u8 = p[0 .. @as(usize, std.math.maxInt(u32)) + 1];
    try testing.expectError(error.SourceTooLarge, tape.Tape.build(testing.allocator, past_limit));
}

fn buildAndFreeTape(a: std.mem.Allocator, src: []const u8) !void {
    var t = try tape.Tape.build(a, src);
    t.deinit(a);
}

test "tape: build survives every allocation failure point" {
    // Token-dense (forces >1 TokenBuf.grow: cap starts at len/4+1) with a
    // leading comment, a string, and newlines mixed in.
    const src = "; leading comment\n" ++ "\"a string\"\n" ++ (corpus_lib.strTimes("()", 100));
    try alloc_lib.checkAllAllocationFailures(buildAndFreeTape, .{src});
}

test "tape: line cursor matches naive reference at every offset" {
    const src = "a\nbc\r\n\ndé\n";
    var t = try tape.Tape.build(testing.allocator, src);
    defer t.deinit(testing.allocator);
    var cur: tape.LineCursor = .{};
    var x: u32 = 0;
    while (x <= src.len) : (x += 1) {
        const got = cur.lineCol(t.newlines, x);
        const want = naiveLineCol(src, x);
        try testing.expectEqual(want.line, got.line);
        try testing.expectEqual(want.col, got.col);
    }
}

// --- Stage-2 (Parser) diagnostic + AST span line/col gating (#456 part 2
// final review Important 1). The standing tape-level tests above pin stage 1
// only; without these, a stage-2 regression like 78f901e's could slip. ---

test "parser: diagnostic line/col + lexeme pin against master's own CLI output" {
    // Verified against the promoted `clz` binary (~/.local/bin/clz) on
    // 2026-09-28: both sources print exactly these line:col + lexeme pairs.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    {
        var p = try Parser.init(arena.allocator(), "#\"abc", .{});
        try testing.expectError(error.UnexpectedToken, p.parseAllAst());
        const diag = p.diag.?;
        try testing.expectEqual(error.UnexpectedToken, diag.err);
        try testing.expectEqualStrings("\"abc", diag.lexeme);
        try testing.expectEqual(@as(u32, 1), diag.line);
        try testing.expectEqual(@as(u32, 1), diag.col);
    }
    {
        var p = try Parser.init(arena.allocator(), "(a\n  #\"x", .{});
        try testing.expectError(error.UnexpectedToken, p.parseAllAst());
        const diag = p.diag.?;
        try testing.expectEqualStrings("\"x", diag.lexeme);
        try testing.expectEqual(@as(u32, 2), diag.line);
        try testing.expectEqual(@as(u32, 3), diag.col);
    }
}

const SpanCheckCounts = struct { nodes: usize = 0, diags: usize = 0 };

/// On a parse failure, `p.diag.lexeme` must locate a real tape token (by
/// pointer+length; a zero-length lexeme like `.eof`'s can share a pointer
/// with a neighbour, so the first tape-order match wins) whose true start
/// offset (`tape.starts[i]`, not the lexeme-stripped offset) reproduces
/// `diag.line`/`diag.col` under the naive byte-walk reference.
fn checkDiagLineCol(counts: *SpanCheckCounts, src: []const u8, p: *const Parser) !void {
    const diag = p.diag.?;
    var found: ?u32 = null;
    var i: u32 = 0;
    const n = p.tape.len();
    while (i < n) : (i += 1) {
        const lx = p.tape.lexeme(i);
        if (lx.ptr == diag.lexeme.ptr and lx.len == diag.lexeme.len) {
            found = i;
            break;
        }
    }
    try testing.expect(found != null);
    const want = naiveLineCol(src, p.tape.starts[found.?]);
    try testing.expectEqual(want.line, diag.line);
    try testing.expectEqual(want.col, diag.col);
    counts.diags += 1;
}

/// Parses `src` and checks every AST node's span line/col (on success) or the
/// diagnostic's line/col (on failure) against `naiveLineCol` — the same
/// invariant `checkTape` pins at the tape level, carried through stage 2.
fn checkAstSpans(counts: *SpanCheckCounts, a: std.mem.Allocator, src: []const u8) !void {
    var p = try Parser.init(a, src, .{});
    defer p.deinit();
    if (p.parseAllAst()) |tree| {
        for (tree.nodes.items) |n| {
            const s = naiveLineCol(src, n.span.start);
            const e = naiveLineCol(src, n.span.end);
            try testing.expectEqual(s.line, n.span.start_line);
            try testing.expectEqual(s.col, n.span.start_col);
            try testing.expectEqual(e.line, n.span.end_line);
            try testing.expectEqual(e.col, n.span.end_col);
        }
        counts.nodes += tree.nodes.items.len;
    } else |_| {
        try checkDiagLineCol(counts, src, &p);
    }
}

fn astSpanCorpusCb(counts: *SpanCheckCounts, a: std.mem.Allocator, _: []const u8, src: []const u8) anyerror!void {
    try checkAstSpans(counts, a, src);
}

fn astSpanSimdCb(counts: *SpanCheckCounts, a: std.mem.Allocator, _: []const u8, src: []const u8) anyerror!void {
    try checkAstSpans(counts, a, src);
}

test "ast: every node span and every diagnostic line/col matches the naive reference" {
    var counts: SpanCheckCounts = .{};

    for (EDGE_CASES) |src| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try checkAstSpans(&counts, arena.allocator(), src);
    }

    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const simd_n = try forEachSimdBoundaryCase(arena.allocator(), &counts, astSpanSimdCb);
        try testing.expect(simd_n > 0);
    }

    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const corpus_n = try corpus_lib.walkCorpusWith(arena.allocator(), corpus_lib.SRC, &counts, astSpanCorpusCb) +
            try corpus_lib.walkCorpusWith(arena.allocator(), corpus_lib.TESTS, &counts, astSpanCorpusCb);
        try testing.expectEqual(corpus_lib.FILES, corpus_n);
    }

    // Guard against a vacuous pass: this must actually have exercised both
    // the success path (nodes) and the failure path (diagnostics) — the
    // EDGE_CASES and SIMD-boundary generators both contain malformed inputs.
    try testing.expect(counts.nodes > 0);
    try testing.expect(counts.diags > 0);
}

test "tape: buildScalar is the reference build and matches build" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (EDGE_CASES) |src| {
        var s = try tape.Tape.buildScalar(a, src);
        defer s.deinit(a);
        var t = try tape.Tape.build(a, src);
        defer t.deinit(a);
        try testing.expectEqualSlices(reader.lexer.TokenTag, s.tags, t.tags);
        try testing.expectEqualSlices(u32, s.starts, t.starts);
        try testing.expectEqualSlices(u32, s.ends, t.ends);
        try testing.expectEqualSlices(u32, s.newlines, t.newlines);
    }
}

test "unpoisoned: alloc of zero items allocates nothing (an arena asserts len > 0)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const empty = try reader.unpoisoned.alloc(a, u32, 0);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    a.free(empty);
    const some = try reader.unpoisoned.alloc(a, u32, 3);
    try std.testing.expectEqual(@as(usize, 3), some.len);
    a.free(some);
}

test "tape: parallel parse into an arena with empty AST tables" {
    // No floats, regexes, characters, ...: `allocExact` of zero-length tables.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src: std.ArrayListUnmanaged(u8) = .empty;
    for (0..3000) |_| try src.appendSlice(a, "(x y)\n");
    const pool = try reader.work_pool.WorkPool.create(std.testing.allocator, 3);
    defer pool.destroy(std.testing.allocator);
    const t = try reader.par_tape.build(a, a, src.items, pool);
    var diag: ?reader.parser.Diagnostic = null;
    var fb: reader.par_parse.Fallback = undefined;
    const tree = try reader.par_parse.parseAllAstParTuned(a, a, t, .{}, pool, .{}, &diag, &fb);
    try std.testing.expectEqual(reader.par_parse.Fallback.none, fb);
    try std.testing.expectEqual(@as(usize, 3000), tree.roots().len);
}
