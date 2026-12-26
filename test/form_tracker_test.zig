//! `form_tracker` (clz#480): bracket status for REPL continuation and
//! `clz/bracket-state`, top-level boundaries for `(read)` / `read-string`.
//! The cases of the byte scanners it replaced (`bracket_check`,
//! `form_boundary`) are kept as expected values; where the token-level answer
//! differs on purpose, the case says so.
const std = @import("std");
const testing = std.testing;
const reader = @import("clz_reader");
const os = @import("os_lib.zig");
const ft = reader.form_tracker;
const Tape = reader.tape.Tape;
const corpus_lib = @import("corpus_lib.zig");

const S = ft.Status;

fn status(src: []const u8) !S {
    return ft.bracketStatus(testing.allocator, src);
}

fn expectStatus(want: S, src: []const u8) !void {
    try testing.expectEqual(want, try status(src));
}

// --- balanced ---

test "balanced" {
    for ([_][]const u8{
        "",                            "()",                           "[]",
        "{}",                          "([{}])",                       "(let [x 1] x)",
        "\"(hello)\"",                 "(str \"[1 2 3]\")",            "; (this is a comment\n()",
        "(defn foo\n  [x]\n  x)",      "(println \"say \\\"hi\\\"\")", "(+ 1 2) ; adds",
        "                    (+ 1 2)", "#{1 #(+ % 1)}",                "(re-find #\"\\(\" s)",
        "#?(:clj [1] :cljs {})",       "#_ (a) b",                     "(a ; )\n)",
    }) |s| try expectStatus(.balanced, s);
}

// --- incomplete: offset of the innermost unclosed opener / string ---

test "incomplete" {
    try expectStatus(.{ .incomplete = 0 }, "(");
    try expectStatus(.{ .incomplete = 5 }, "(let [x");
    try expectStatus(.{ .incomplete = 18 }, "(defn foo\n  [x]\n  (+ x");
    try expectStatus(.{ .incomplete = 0 }, "{:a 1");
    try expectStatus(.{ .incomplete = 20 }, "                    (+ 1 2");
    try expectStatus(.{ .incomplete = 5 }, "(str \"abc");
    try expectStatus(.{ .incomplete = 3 }, "(a #(b");
}

// --- invalid: both bracket offsets ---

test "invalid" {
    try expectStatus(.{ .invalid = .{ .closer = 0, .opener = null } }, ")");
    try expectStatus(.{ .invalid = .{ .closer = 6, .opener = 0 } }, "(+ 1 2]");
    try expectStatus(.{ .invalid = .{ .closer = 4, .opener = 0 } }, "[1 2}");
    try expectStatus(.{ .invalid = .{ .closer = 1, .opener = 0 } }, "(]");
    try expectStatus(.{ .invalid = .{ .closer = 4, .opener = 1 } }, "[#{1)]");
    // The first error wins; later closers do not move it.
    try expectStatus(.{ .invalid = .{ .closer = 3, .opener = null } }, "() ) (]");
}

// --- intentional changes vs. the byte scanner (clz#480) ---

test "char literals are tokens, not brackets/quotes/comments (was mis-tracked)" {
    try expectStatus(.balanced, "(\\()");
    try expectStatus(.balanced, "[\\] \\[ \\{ \\}]");
    try expectStatus(.balanced, "(str \\\")"); // was incomplete: `"` opened a string
    try expectStatus(.balanced, "(list \\; 1)"); // was incomplete: `;` opened a comment
    try expectStatus(.{ .incomplete = 0 }, "(\\)");
}

test "an unterminated string at depth 0 is incomplete (was balanced)" {
    try expectStatus(.{ .incomplete = 0 }, "\"abc");
    try expectStatus(.{ .incomplete = 2 }, "1 #\"(");
    try expectStatus(.{ .incomplete = 0 }, "\"a\\\"");
}

test "nesting is unbounded (was invalid past 64)" {
    const a = testing.allocator;
    const n = 100_000;
    const deep = try a.alloc(u8, 2 * n);
    defer a.free(deep);
    @memset(deep[0..n], '(');
    @memset(deep[n..], ')');
    try testing.expectEqual(S{ .incomplete = n - 1 }, try ft.bracketStatus(a, deep[0..n]));
    try testing.expectEqual(S.balanced, try ft.bracketStatus(a, deep));
}

test "not affected: lone `\\` or `#`, and non-ASCII bytes outside strings" {
    try expectStatus(.balanced, "\\");
    try expectStatus(.balanced, "#");
    try expectStatus(.balanced, "(def \xcf\x80 3)");
}

// --- incremental == one-shot ---

/// Two-chunk feed at every split, byte by byte, and line by line all end in
/// the one-shot status.
fn expectIncremental(src: []const u8) !void {
    const a = testing.allocator;
    const want = try ft.bracketStatus(a, src);
    for (0..src.len + 1) |k| {
        var t: ft.FormTracker = .{};
        defer t.deinit(a);
        _ = try t.feed(a, src[0..k]);
        try testing.expectEqual(want, (try t.feed(a, src)).status);
    }
    {
        var t: ft.FormTracker = .{};
        defer t.deinit(a);
        for (1..src.len + 1) |k| {
            const got = (try t.feed(a, src[0..k])).status;
            try testing.expectEqual(try ft.bracketStatus(a, src[0..k]), got);
        }
    }
    {
        var t: ft.FormTracker = .{};
        defer t.deinit(a);
        var got: S = (try t.feed(a, src[0..0])).status;
        var end: usize = 0;
        while (end < src.len) {
            end = if (std.mem.indexOfScalarPos(u8, src, end, '\n')) |nl| nl + 1 else src.len;
            got = (try t.feed(a, src[0..end])).status;
        }
        try testing.expectEqual(want, got);
    }
}

test "incremental matches one-shot at every split" {
    for ([_][]const u8{
        "(defn foo\n  [x]\n  (+ x 1))",
        "(println \"say \\\"hi\\\" (not a paren)\")",
        "; (this is a comment\n(+ 1 2) ; trailing\n",
        "(defn foo\n  [x]\n  (+ x",
        "(+ 1 2]",
        ")",
        // Splits inside `#?@`, `~@`, `1e+5`, `#(`, `\(`, a regex.
        "[#?@(:clj [1e+5 ~@x]) #(f \\() #\"\\(\"]",
        // An escape at a line end: `\"` and `\\` then the closing quote.
        "(str \"a\\\n\" \"b\\\\\n\")",
        // A comment open at a chunk end.
        "(a ; ( [ {\n b)",
    }) |s| try expectIncremental(s);
}

test "a dangling escape at a feed boundary escapes the next byte" {
    const a = testing.allocator;
    var t: ft.FormTracker = .{};
    defer t.deinit(a);
    const src = "(\"a\\\")\" b)";
    try testing.expectEqual(S{ .incomplete = 1 }, (try t.feed(a, src[0..4])).status); // `("a\`
    try testing.expectEqual(S{ .incomplete = 1 }, (try t.feed(a, src[0..6])).status); // `\"` and `)` in the string
    try testing.expectEqual(S{ .incomplete = 0 }, (try t.feed(a, src[0..7])).status); // closed
    try testing.expectEqual(S.balanced, (try t.feed(a, src)).status);
}

test "invalid is sticky across feeds" {
    const a = testing.allocator;
    var t: ft.FormTracker = .{};
    defer t.deinit(a);
    const m: S = .{ .invalid = .{ .closer = 1, .opener = 0 } };
    try testing.expectEqual(m, (try t.feed(a, "(]")).status);
    try testing.expectEqual(m, (try t.feed(a, "(](+ 1 2)")).status);
    t.reset();
    try testing.expectEqual(S.balanced, (try t.feed(a, "()")).status);
}

// clz#143: a REPL feeding a large form line by line must not rescan it per
// line. Feeding the tracker the growing buffer is O(new line); recomputing
// the one-shot status per line is O(form) per line.
test "incremental feed avoids O(n^2) rescanning on a large multi-line form" {
    const a = testing.allocator;
    const line = "some harmless padding content, no brackets or quotes here\n";
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(a);
    try buf.append(a, '(');
    for (0..3000) |_| try buf.appendSlice(a, line);
    const full = buf.items;

    const naive_start = os.nanoTimestamp();
    var end: usize = 1;
    while (end < full.len) : (end = @min(end + line.len, full.len)) {
        _ = try ft.bracketStatus(a, full[0..end]);
    }
    const naive_ns = os.nanoTimestamp() - naive_start;

    const incr_start = os.nanoTimestamp();
    var t: ft.FormTracker = .{};
    defer t.deinit(a);
    var last: S = .balanced;
    end = 1;
    while (end < full.len) : (end = @min(end + line.len, full.len)) {
        last = (try t.feed(a, full[0..end])).status;
    }
    last = (try t.feed(a, full)).status;
    const incr_ns = os.nanoTimestamp() - incr_start;

    try testing.expectEqual(S{ .incomplete = 0 }, last);
    try testing.expect(incr_ns * 5 < naive_ns);
    try testing.expect(incr_ns < 50 * std.time.ns_per_ms);
}

// --- derived from the tape + bracket-pair table ---

/// `pairs.build(Tape.build(src)).balanced` iff the tracker saw no bracket
/// error and left nothing open.
fn expectPairsAgree(a: std.mem.Allocator, src: []const u8) !void {
    var tape = try Tape.build(a, src);
    defer tape.deinit(a);
    var pt = try reader.pairs.build(a, tape);
    defer pt.deinit(a);
    var t: ft.FormTracker = .{};
    defer t.deinit(a);
    const st = (try t.feed(a, src)).status;
    try testing.expectEqual(pt.balanced, st != .invalid and t.open.items.len == 0);
}

fn pairsCorpusCb(_: void, a: std.mem.Allocator, _: []const u8, src: []const u8) anyerror!void {
    try expectPairsAgree(a, src);
}

test "agrees with Tape + PairTable (corpus and seeded random)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try corpus_lib.walkCorpusWith(a, corpus_lib.SRC, {}, pairsCorpusCb);
    var prng = std.Random.DefaultPrng.init(0x480);
    const r = prng.random();
    const alpha = "()[]{}\"\\;#?_@'~^`:e+-1a \n,x\xcf\xe3\x80\x80";
    var buf: [32]u8 = undefined;
    for (0..20_000) |_| {
        const len = r.uintLessThan(usize, buf.len);
        for (buf[0..len]) |*c| c.* = alpha[r.uintLessThan(usize, alpha.len)];
        try expectPairsAgree(a, buf[0..len]);
    }
}

// --- boundaries (`(read)` feeds one byte at a time) ---

/// Byte indices at whose arrival `boundary` fired.
fn hits(a: std.mem.Allocator, src: []const u8) ![]usize {
    var out: std.ArrayListUnmanaged(usize) = .empty;
    var t: ft.FormTracker = .{};
    defer t.deinit(a);
    for (0..src.len) |i| {
        if ((try t.feed(a, src[0 .. i + 1])).boundary) try out.append(a, i);
    }
    return out.toOwnedSlice(a);
}

fn expectHits(src: []const u8, want: []const usize) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualSlices(usize, want, try hits(arena.allocator(), src));
}

test "boundary: depth-0 datums" {
    try expectHits("abc ", &.{3}); // the delimiter after an atom
    try expectHits("(a b)", &.{4}); // the closer that reaches depth 0
    try expectHits("\"x)\" ", &.{3}); // the closing quote
    try expectHits("[\\) ;)\n]", &.{7}); // `\)` and the comment are not brackets
    try expectHits("x(", &.{1}); // an opener ends the atom
    try expectHits(":a :b", &.{2}); // `:b` is still open
    try expectHits(")", &.{0}); // a bracket error
    try expectHits("[(a]", &.{3}); // nested: at the bad closer
}

test "boundary: prefixes wait for their form" {
    // One candidate per chain, at its last form (clz#552: was one per atom).
    try expectHits("'^:m0 ^:m1 x ", &.{12});
    try expectHits("^:a ^:b x ", &.{9});
    try expectHits("^{:a 1} [x]", &.{10});
    try expectHits("'`~@#'x ", &.{7});
    // `#_` drops its form: a top-level one is a candidate (nothing to read),
    // one inside a chain leaves the prefix around it waiting.
    try expectHits("#_ 1 2 ", &.{ 4, 6 });
    try expectHits("#_ #_ a b c ", &.{ 9, 11 });
    try expectHits("' #_ a b ", &.{8});
    try expectHits("^ #_ x :a y ", &.{11});
    try expectHits("#_ ^:a x y ", &.{ 8, 10 });
    // Dispatch prefixes wait like the rest (what the parser rejects early
    // is found by the probes below).
    try expectHits("#:x @", &.{});
    try expectHits("#a #b #c x ", &.{10});
    try expectHits("'#a #b x ", &.{8});
    // A `#?(...)` nobody resolves counts as a form at the next feed.
    try expectHits("#?(:clj 1)", &.{});
    try expectHits("#?(:clj 1) ", &.{10});
    try expectHits("'#?(:cljs a) x ", &.{ 12, 14 });
    // A depth-0 `.err` token is a candidate whatever waits for a form.
    try expectHits("^ # ", &.{3});
    // `##` alone waits for its form, as `'` does.
    try expectHits("## Inf ", &.{6});
    try expectHits("'###_x Inf ", &.{10});
    try expectHits("#_## Inf x ", &.{ 8, 10 });
}

/// `{index, Feed.probe}` for every feed that reports a probe span.
fn expectProbes(src: []const u8, want: []const [2]usize) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayListUnmanaged([2]usize) = .empty;
    var t: ft.FormTracker = .{};
    defer t.deinit(a);
    for (0..src.len) |i| {
        const fed = try t.feed(a, src[0 .. i + 1]);
        if (fed.probe) |from| try out.append(a, .{ i, from });
    }
    try testing.expectEqualSlices([2]usize, want, out.items);
}

// clz#552 review: what the parser rejects inside a prefix chain must throw
// at that token, as on 9f75da99, not when the chain's last form ends (which
// blocked a stream and took the next form with it). Every depth-0 token that
// ends no top-level form is in a probe span the reader parses on its own.
test "probe: every depth-0 token inside a chain, in a span the parser can judge alone" {
    // A prefix token alone (EDN rejects `'` where it stands).
    try expectProbes("''x ", &.{ .{ 0, 0 }, .{ 1, 1 } });
    // A dispatch prefix alone (`#=x`, `#?` without :allow), then with the
    // token after it (`#:x @`, `#?[`).
    try expectProbes("'#=x ", &.{ .{ 0, 0 }, .{ 2, 1 } });
    try expectProbes("#:x @", &.{ .{ 3, 0 }, .{ 4, 0 } });
    try expectProbes("^ #?[", &.{ .{ 0, 0 }, .{ 4, 2 } });
    try expectProbes("#a #b x ", &.{ .{ 2, 0 }, .{ 5, 0 } });
    // A form that ends no chain, with what came since the previous form.
    try expectProbes("^:a ^08 x ", &.{ .{ 0, 0 }, .{ 3, 0 }, .{ 4, 4 }, .{ 7, 3 } });
    try expectProbes("^ [a] x ", &.{ .{ 0, 0 }, .{ 2, 2 }, .{ 4, 0 } });
    // An opener (`#(` in EDN); nothing inside brackets.
    try expectProbes("' #(a 'b #=c) ", &.{ .{ 0, 0 }, .{ 3, 2 } });
    // No probe where a boundary parses the whole input anyway.
    try expectProbes("x (a) :k ", &.{.{ 2, 2 }});
}

test "#= is a prefix of the form after it" {
    // A token of its own, final where it stands; its form ends as any form.
    try expectHits("#=x y ", &.{ 3, 5 });
    try expectHits("#=(f) y ", &.{ 4, 7 });
    try expectHits("'#= 1 y ", &.{ 5, 7 });
    try expectHits("^#=a b ", &.{6});
    try expectIncremental("[#=(a #=b) #=#=c]");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // An error at once where it is not read, and never a form that ends no
    // sooner than the next one.
    try testing.expectEqual(2, try rejectedAfter(a, "#=x[7] ", .{}));
    try testing.expectEqual(3, try rejectedAfter(a, "'#=(f) ", .{}));
    // What it reads as is the caller's to say, also where tags are data.
    for ([_]bool{ false, true }) |tagged_data| {
        const opts: reader.parser.Options = .{ .read_eval = .pass, .tagged_data = tagged_data };
        for ([_][]const u8{ "^#= #_z 1 x ", "^:m #= #_z 1 y ", "^:m #=(f) y " }) |src| {
            errdefer std.debug.print("{s}\n", .{src});
            try testing.expectEqual(null, try rejectedAfter(a, src, opts));
        }
    }
    // A skip ends with that form, and takes no more.
    for ([_]struct { []const u8, usize }{ .{ "#=x y ", 3 }, .{ "#=(f) y ", 5 }, .{ "#= 1 y ", 4 } }) |c| {
        var skip = (try reader.form_skip.FormSkip.init(testing.allocator, "'", .{})).?;
        defer skip.deinit();
        errdefer std.debug.print("{s}\n", .{c[0]});
        const end = for (c[0], 1..) |b, i| {
            if (try skip.feed(b)) |past| break i - past.len;
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(c[1], end);
    }
}

test "probe: #! and #< are known to be errors as soon as the token ends" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "#<x> |1 ", "#! |a ", "'#!/b/c |a ", "^:m #<|[a] ", "#_#<x> |1 " }) |case| {
        errdefer std.debug.print("{s}\n", .{case});
        const at = std.mem.indexOfScalar(u8, case, '|').?;
        const src = try std.mem.concat(arena.allocator(), u8, &.{ case[0..at], case[at + 1 ..] });
        const want = if (src[at - 1] == ' ') at else at + 1;
        for ([_]reader.parser.Options{ .{}, .{ .dialect = .edn } }) |opts| {
            if (opts.dialect == .edn and src[0] == '\'') continue;
            try testing.expectEqual(want, try rejectedAfter(arena.allocator(), src, opts));
        }
    }
}

/// How much of `src`, fed a byte at a time, a reader has seen when it knows
/// that the parser rejects it: a boundary's parse, a probe or a `#?(...)`
/// fails, or the form it reads does not fit (`Role`). Null if none does.
fn rejectedAfter(a: std.mem.Allocator, src: []const u8, opts: reader.parser.Options) !?usize {
    var t: ft.FormTracker = .{ .opts = opts };
    defer t.deinit(a);
    for (1..src.len + 1) |i| {
        while (true) {
            const fed = try t.feedOne(a, src[0..i]);
            var spans = [_]?struct { u32, ft.Role }{ null, null, null };
            if (fed.boundary) spans[0] = .{ 0, .{} };
            if (fed.probe) |from| spans[1] = .{ from, fed.probe_role };
            if (fed.cond) |from| spans[2] = .{ from, fed.cond_role };
            for (spans) |maybe| {
                const from, const role = maybe orelse continue;
                var p = try reader.parser.Parser.init(a, src[from..fed.end], opts);
                while (p.current.tag != .eof) {
                    const form = p.parseFormAstOpt() catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        error.UnexpectedToken, error.UnterminatedCollection => {
                            if (p.tape.tags[p.diag.?.pos] == .eof) break;
                            return i;
                        },
                    };
                    if (form) |id| if (p.current.tag == .eof and !role.fits(&p, id)) return i;
                }
            }
            if (!fed.more) break;
        }
    }
    return null;
}

test "role: a form that is no metadata, or takes none, is rejected at its end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `|` in a case is where the read must fail; none, that it must not.
    for ([_][]const u8{
        "^1 |x ",              "^:m 1 |",            "^^:m 1 |x ",            "^^:m (a)| x ",
        "^ #_z 1 |x ",         "^^:m {} \"s\"| x ",  "#_ ^^{} \"s\"| x ",     "~#_ ^:m :k |1 ",
        "'^:m ^:n 1 |x ",      "^'a |x ",            "^' #_z a |x ",          "^:m ' #_z 1 x ",
        "^^:m ' #_z a |x ",    "^:m @ #_z a x ",     "^:m ## #_z Inf |",      "^## #_z Inf |x ",
        "'## #_z Foo |x ",     "'## #_z Inf x ",     "^ #?(:clj 1)| x ",      "^ #?(:clj :a) x ",
        "^## 'Inf |x ",        "^## ' #_z Inf |x ",  "'## ^:m Inf #_y x ",    "^:m #?(:clj 1)| x ",
        "^ #?(:cljs 1) :m x ", "^^:m #?(:clj 1)| x", "^#?(:clj #_a (b))| x ", "^`a x ",
        "^:m ` #_z 1 x ",      "^#t 1 x ",           "^:m #t #_z 1 x ",       "^#:a{:b 1} x ",
        "^^#:a{} #:b{} x ",    "^^:m x y ",          "#_^:m x 1 ",
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case});
        const at = std.mem.indexOfScalar(u8, case, '|');
        const src = try std.mem.concat(a, u8, &.{ case[0 .. at orelse case.len], case[if (at) |i| i + 1 else case.len..] });
        try testing.expectEqual(at, try rejectedAfter(a, src, .{}));
        // The parser alone says the same of the whole input.
        var p = try reader.parser.Parser.init(a, src, .{});
        try testing.expectEqual(at != null, if (p.parseAllAst()) |_| false else |_| true);
    }
    // To a caller that keeps tagged literals as data they are no symbol.
    try testing.expectEqual(10, try rejectedAfter(a, "^#t #_z 1 x ", .{ .tagged_data = true }) orelse 0);
    try testing.expectEqual(13, try rejectedAfter(a, "^:m #t #_z 1 x ", .{ .tagged_data = true }) orelse 0);
    try testing.expectEqual(4, try rejectedAfter(a, "^[a] x ", .{ .dialect = .edn }) orelse 0);
}

test "an EDN number goes on past a quote or a percent sign, to the end of the token" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "1'a |[2] ", "1%|", "^:m 2.5'|[1] ", "[1'a |2]", "0%x'1|#{} ", "1'\u{3001}|\u{3000}2 ", "1 2 " }) |case| {
        errdefer std.debug.print("{s}\n", .{case});
        const bar = std.mem.indexOfScalar(u8, case, '|');
        const src = try std.mem.concat(a, u8, &.{ case[0 .. bar orelse case.len], case[if (bar) |i| i + 1 else case.len..] });
        var p = try reader.parser.Parser.init(a, src, .{ .dialect = .edn });
        const rejected = if (p.parseAllAst()) |_| false else |_| true;
        try testing.expectEqual(bar != null, rejected);
        if (!rejected or src[0] == '[') continue;
        try testing.expectEqualStrings("Invalid number", p.diag.?.msg.?);
        // Nothing before the token has ended, and all of it once it has.
        const after = try rejectedAfter(a, src, .{ .dialect = .edn });
        const end = std.mem.trimEnd(u8, src[0..bar.?], " ").len;
        if (end == src.len) try testing.expectEqual(null, after) else try testing.expect(after.? > end and after.? <= end + 3);
    }
    // Source ends the number there.
    try testing.expectEqual(null, try rejectedAfter(a, "1'a [2] ", .{}));
    // Fed a byte at a time, a long one is not lexed again.
    const long = "7'" ++ @as([4000]u8, @splat('a')) ++ " ";
    var t: ft.FormTracker = .{ .opts = .{ .dialect = .edn } };
    defer t.deinit(a);
    for (1..long.len + 1) |i| _ = try t.feed(a, long[0..i]);
    try testing.expect(t.scanned < 4 * long.len);
    t.reset();
    try testing.expectEqual(.edn, t.opts.dialect);
}

// `#?~@ 1`: the error is `~`, and `@ 1` is left for the next read. Waiting for
// `@` would take it into the bad token.
test "feed: ~ after a prefix that needs an opener is final at once" {
    const a = testing.allocator;
    for ([_]struct { []const u8, u32 }{
        .{ "#?~", 3 },
        .{ "#:n~", 4 },
        .{ "' #?@~", 6 },
        // Anywhere else it may still be `~@`.
        .{ "#t ~", 3 },
        .{ "'~", 1 },
        .{ "(#?~", 3 },
    }) |c| {
        var t: ft.FormTracker = .{};
        defer t.deinit(a);
        var end: u32 = 0;
        for (0..c[0].len) |i| end = (try t.feed(a, c[0][0 .. i + 1])).end;
        errdefer std.debug.print("{s}\n", .{c[0]});
        try testing.expectEqual(c[1], end);
    }
}

test "cond: a depth-0 #?(...) is the caller's to resolve as a form or as nothing" {
    const a = testing.allocator;
    // `at_close`: the boundary `resolveCond` reports for the first `#?`.
    const Case = struct { src: []const u8, yields: bool, at_close: bool, hits: []const usize };
    for ([_]Case{
        // Top level: a form ends there; nothing ends there too (the reader drops it).
        .{ .src = "#?(:clj 1) x ", .yields = true, .at_close = true, .hits = &.{ 9, 12 } },
        .{ .src = "#?(:cljs 1) x ", .yields = false, .at_close = true, .hits = &.{ 10, 13 } },
        // Under a prefix: as a form it ends the chain; as nothing the prefix still waits.
        .{ .src = "'#?(:clj 1) x ", .yields = true, .at_close = true, .hits = &.{ 10, 13 } },
        .{ .src = "'#?(:cljs 1) x ", .yields = false, .at_close = false, .hits = &.{14} },
        // `^` takes it as its metadata; a second one (read as nothing) changes nothing.
        .{ .src = "^#?(:clj m) #?(:cljs 1) x ", .yields = true, .at_close = false, .hits = &.{25} },
    }) |c| {
        var t: ft.FormTracker = .{};
        defer t.deinit(a);
        var conds: usize = 0;
        var hit_list: std.ArrayListUnmanaged(usize) = .empty;
        defer hit_list.deinit(a);
        for (0..c.src.len) |i| {
            const fed = try t.feed(a, c.src[0 .. i + 1]);
            var boundary = fed.boundary;
            if (fed.cond) |from| {
                try testing.expectEqualStrings("#?(", c.src[from .. from + 3]);
                conds += 1;
                const at_close = t.resolveCond(conds == 1 and c.yields);
                if (conds == 1) try testing.expectEqual(c.at_close, at_close);
                boundary = boundary or at_close;
            }
            if (boundary) try hit_list.append(a, i);
        }
        errdefer std.debug.print("{s}: hits {any}\n", .{ c.src, hit_list.items });
        try testing.expect(conds >= 1);
        try testing.expectEqualSlices(usize, c.hits, hit_list.items);
    }
}

// clz#552: every link of a depth-0 prefix chain was a candidate, so its reader
// parsed the whole buffer once per link.
test "boundary: a prefix chain of any length is O(1) candidates, on an explicit stack" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const K = 40_000;
    const Chain = struct { link: []const u8, tail: []const u8, max_hits: usize };
    for ([_]Chain{
        .{ .link = "^:a ", .tail = "x ", .max_hits = 1 },
        .{ .link = "^{:a 1} ", .tail = "x ", .max_hits = 1 },
        .{ .link = "#t ", .tail = "x ", .max_hits = 1 },
        .{ .link = "'", .tail = "x ", .max_hits = 1 },
        .{ .link = "`", .tail = "x ", .max_hits = 1 },
        .{ .link = "~", .tail = "x ", .max_hits = 1 },
        .{ .link = "~@", .tail = "x ", .max_hits = 1 },
        .{ .link = "@", .tail = "x ", .max_hits = 1 },
        .{ .link = "#'", .tail = "x ", .max_hits = 1 },
        // 40K nested discards take 40K forms: one candidate, at the last.
        .{ .link = "#_", .tail = try shape(a, "", "x ", K, ""), .max_hits = 1 },
    }) |c| {
        const src = try shape(a, "", c.link, K, c.tail);
        var t: ft.FormTracker = .{};
        defer t.deinit(a);
        var n: usize = 0;
        var last: usize = 0;
        for (0..src.len) |i| {
            if ((try t.feed(a, src[0 .. i + 1])).boundary) {
                n += 1;
                last = i;
            }
        }
        errdefer std.debug.print("chain of {s}: {d} candidates, last at {d} of {d}\n", .{ c.link, n, last, src.len });
        // One more where the chain goes past the parser's nesting limit: its
        // reader fails there instead of buffering the rest (clz#540).
        try testing.expect(n >= 1 and n <= c.max_hits + 1);
        try testing.expectEqual(src.len - 1, last);
        try testing.expectEqual(@as(usize, 0), t.prefixes.items.len);
        try testing.expect(t.scanned <= 4 * src.len);
    }
    // A run of top-level discards: one candidate each, so its reader can
    // drop each as it ends.
    const flat = try shape(a, "", "#_ x ", K, "");
    try testing.expectEqual(@as(usize, K), (try hits(a, flat)).len);
}

/// Like `hits`, with the `Feed.end` of each boundary: `{index, end}` pairs.
fn expectEnds(src: []const u8, want: []const [2]usize) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayListUnmanaged([2]usize) = .empty;
    var t: ft.FormTracker = .{};
    defer t.deinit(a);
    for (0..src.len) |i| {
        const fed = try t.feed(a, src[0 .. i + 1]);
        if (fed.boundary) try out.append(a, .{ i, fed.end });
    }
    try testing.expectEqualSlices([2]usize, want, out.items);
}

test "boundary: `end` stops before the token still open (clz#552)" {
    // A numeric typo remains one open atom until its delimiter.
    try expectEnds("1xyz ", &.{.{ 4, 5 }});
    // The discarded typo is also one token, final at the space.
    try expectEnds("#_1ab ", &.{.{ 5, 6 }});
    // `1e` may still become `1e5`: the number waits with its exponent.
    try expectEnds("1e5 ", &.{.{ 3, 4 }});
    try expectEnds("1e+5 ", &.{.{ 4, 5 }});
    try expectEnds("1e ", &.{.{ 2, 3 }});
    try expectEnds("1ee ", &.{.{ 3, 4 }});
    try expectEnds("1e+x", &.{});
    // An open string after an atom is not parsed either.
    try expectEnds("a\"s", &.{.{ 1, 1 }});
    // Nor an open comment: dropping `#_a;` would leave ` c` to read as a form.
    try expectEnds("#_a; c\nb ", &.{ .{ 3, 3 }, .{ 8, 9 } });
    try expectEnds("#_a ; c", &.{.{ 3, 4 }});
}

test "boundary: a non-ASCII character is part of its name, or a space" {
    // No parse attempt inside the three bytes of `€`.
    try expectHits("\xe2\x82\xac (+ 1 2)", &.{ 3, 10 });
    try expectHits("\xf0\x9f\x98\x80 x ", &.{ 4, 6 });
    try expectHits("a\xe2\x82\xac ", &.{4});
    // U+3000 is one only once its last byte is there.
    try expectHits("a\u{3000}", &.{3});
    try expectHits("\u{3000}a ", &.{4});
    try expectHits("12\u{3000}", &.{4});
    try expectHits("\\\u{3000} ", &.{4});
    try expectHits("(a\u{3000}b)", &.{6});
}

test "a skip ends at a Unicode space, after a name of any length" {
    // The held part of the name is cut at `HELD_MAX`, and again as it grows.
    for ([_]usize{ 1, 30, 63, 64, 65, 66, 67, 100, 111, 112, 113, 114, 400 }) |n| {
        for ([_][]const u8{ "a", "\u{3001}", "\xe3" }) |fill| {
            var skip = (try reader.form_skip.FormSkip.init(testing.allocator, "'", .{})).?;
            defer skip.deinit();
            errdefer std.debug.print("{d} x {s}\n", .{ n, fill });
            for (0..n) |_| for (fill) |c| try testing.expectEqual(null, try skip.feed(c));
            for ("\u{3000}"[0..2]) |c| try testing.expectEqual(null, try skip.feed(c));
            try testing.expect(try skip.feed("\u{3000}"[2]) != null);
        }
    }
}

test "a skip ends an EDN number where the reader does" {
    for ([_]struct { reader.parser.Dialect, usize }{ .{ .edn, 3 }, .{ .source, 1 } }) |case| {
        const dialect, const want = case;
        var skip = (try reader.form_skip.FormSkip.init(testing.allocator, "#_", .{ .dialect = dialect })).?;
        defer skip.deinit();
        const end = for ("1'a [2] ", 1..) |b, i| {
            if (try skip.feed(b)) |past| break i - past.len;
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(want, end);
    }
}

test "a skip ends where the parser's form does, over random conditionals" {
    const pieces = [_][]const u8{ "#?(", "#?(", "#?(", ")", ")", ")", ")", ":clj ", ":clj ", ":cljs ", ":cljs ", "a ", "#_", "'", "^:m ", "[", "]", ":default " };
    var prng = std.Random.DefaultPrng.init(0x599);
    const rnd = prng.random();
    var compared: usize = 0;
    var src: std.ArrayListUnmanaged(u8) = .empty;
    defer src.deinit(testing.allocator);
    for (0..60_000) |_| {
        src.clearRetainingCapacity();
        try src.appendSlice(testing.allocator, "'#?(");
        for (0..rnd.intRangeAtMost(usize, 3, 16)) |_| try src.appendSlice(testing.allocator, pieces[rnd.uintLessThan(usize, pieces.len)]);
        try src.appendSlice(testing.allocator, " :next ");
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var p = try reader.parser.Parser.init(arena.allocator(), src.items, .{});
        _ = p.parseFormAst() catch continue;
        const want = p.consumedEnd();
        compared += 1;
        errdefer std.debug.print("{s}\n", .{src.items});
        var skip = (try reader.form_skip.FormSkip.init(testing.allocator, "'", .{})).?;
        defer skip.deinit();
        const end = for (src.items[1..], 1..) |b, i| {
            if (try skip.feed(b)) |past| break i + 1 - past.len;
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(@as(usize, want), end);
    }
    try testing.expect(compared > 3000);
}

test "a skip ends on malformed conditionals too" {
    for ([_][]const u8{ "#?) ", "(#?) ", "(a #?@) ", "#?x ", "#?(:clj ]) ", "#?#?) ", "(#?(:clj 1]) ", "#?(:clj #?]) ", "#?} ", "[#?(a #?)] " }) |src| {
        errdefer std.debug.print("{s}\n", .{src});
        var skip = (try reader.form_skip.FormSkip.init(testing.allocator, "'", .{})).?;
        defer skip.deinit();
        for (src) |b| {
            if (try skip.feed(b) != null) break;
        } else return error.TestUnexpectedResult;
    }
}

/// `head ++ fill * k ++ tail`.
fn shape(a: std.mem.Allocator, head: []const u8, fill: []const u8, k: usize, tail: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendSlice(a, head);
    for (0..k) |_| try out.appendSlice(a, fill);
    try out.appendSlice(a, tail);
    return out.toOwnedSlice(a);
}

test "feeding byte by byte scans each byte O(1) times, for every long token shape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Shape = struct { head: []const u8, fill: []const u8, tail: []const u8 };
    const shapes = [_]Shape{
        .{ .head = "", .fill = "a", .tail = " " }, // symbol
        .{ .head = ":", .fill = "a", .tail = " " }, // keyword
        .{ .head = "-", .fill = "a", .tail = " " }, // symbol after a sign
        .{ .head = "\\a", .fill = "b", .tail = " " }, // char literal
        .{ .head = "#", .fill = "a", .tail = " 1 " }, // tagged literal
        .{ .head = "#:", .fill = "a", .tail = "{} " }, // namespaced map
        .{ .head = "#::", .fill = "a", .tail = "{} " },
        .{ .head = "##", .fill = "a", .tail = " " }, // symbolic value
        .{ .head = "1", .fill = "2", .tail = " " }, // integer
        .{ .head = "1.", .fill = "2", .tail = " " }, // float
        .{ .head = "1/", .fill = "2", .tail = " " }, // ratio
        .{ .head = "0x", .fill = "f", .tail = " " }, // hex
        .{ .head = "2r", .fill = "z", .tail = " " }, // radix
        .{ .head = "1e", .fill = "5", .tail = " " }, // exponent
        .{ .head = "1", .fill = "e", .tail = " " }, // number + a symbol of `e`s
        .{ .head = "", .fill = "\xe2\x82\xac", .tail = " " }, // non-ASCII name
        .{ .head = "a", .fill = ":", .tail = " " },
        .{ .head = "\\", .fill = "\xe2\x82\xac", .tail = " " },
        .{ .head = "", .fill = "##", .tail = "Inf " }, // prefixes
        .{ .head = "\"", .fill = "a", .tail = "\" " }, // string
        .{ .head = ";", .fill = "a", .tail = "\n" }, // comment
        .{ .head = "", .fill = "[", .tail = "" }, // nesting
    };
    for (shapes) |s| {
        const src = try shape(a, s.head, s.fill, 20_000, s.tail);
        var t: ft.FormTracker = .{};
        defer t.deinit(a);
        for (0..src.len) |i| _ = try t.feed(a, src[0 .. i + 1]);
        if (t.scanned > 4 * src.len) {
            std.debug.print("shape {s}{s}...: scanned {d} bytes for {d}\n", .{ s.head, s.fill, t.scanned, src.len });
            return error.TestUnexpectedResult;
        }
    }
}

test "boundary: a long atom, string or comment fires once at its end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualSlices(usize, &.{100_000}, try hits(a, try shape(a, "", "a", 100_000, " ")));
    try testing.expectEqualSlices(usize, &.{100_001}, try hits(a, try shape(a, "\"", "a", 100_000, "\" ")));
    try testing.expectEqualSlices(usize, &.{}, try hits(a, try shape(a, ";", "a", 100_000, "\n")));
}

// --- the nesting-limit candidate (clz#540) ---

/// Feeds `src` a byte at a time; the end of the final tokens (`Feed.end`) at
/// the feed that set `deep`, or null if none did.
fn deepAt(a: std.mem.Allocator, src: []const u8) !?u32 {
    var t: ft.FormTracker = .{};
    defer t.deinit(a);
    for (0..src.len) |i| {
        const fed = try t.feed(a, src[0 .. i + 1]);
        if (t.deep) {
            try testing.expect(fed.boundary);
            return fed.end;
        }
    }
    return null;
}

/// The parse a reader makes at the candidate fails, and not for want of
/// input: it throws there instead of waiting for more.
fn expectRejected(a: std.mem.Allocator, src: []const u8) !void {
    var p = try reader.parser.Parser.init(a, src, .{});
    if (p.parseAllAst()) |_| return error.TestUnexpectedResult else |_| {}
    try testing.expect(!p.failedAtEnd());
}

test "boundary: every nesting shape reaches the limit candidate, where the parser rejects the input" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Shape = struct { head: []const u8 = "", unit: []const u8 };
    for ([_]Shape{
        .{ .unit = "(" },                       .{ .unit = "[" },                       .{ .unit = "{:k " },
        .{ .unit = "#{" },                      .{ .unit = "#(" },                      .{ .unit = "'" },
        .{ .unit = "`" },                       .{ .unit = "~" },                       .{ .unit = "~@" },
        .{ .unit = "@" },                       .{ .unit = "#'" },                      .{ .unit = "^:a " },
        .{ .unit = "##" },                      .{ .unit = "## " },                     .{ .head = "(", .unit = "##" },
        .{ .unit = "^{:a 1} " },                .{ .unit = "#_" },                      .{ .unit = "#t " },
        .{ .unit = "'(" },                      .{ .unit = "#?(:clj " },                .{ .unit = "#:a{:k " },
        .{ .unit = "#::{:k " },                 .{ .head = "[", .unit = "#?@(:clj [" }, .{ .head = "(", .unit = "'" },
        .{ .head = "(", .unit = "#_" },         .{ .head = "(", .unit = "#t " },        .{ .head = "(", .unit = "^:a " },
        .{ .head = "(", .unit = "^{:a 1} " },   .{ .head = "[", .unit = "^[a] " },      .{ .head = "[", .unit = "#?(:clj " },
        .{ .head = "{:k ", .unit = "#:a{:k " },
    }) |s| {
        errdefer std.debug.print("shape {s}{s}...\n", .{ s.head, s.unit });
        const src = try shape(a, s.head, s.unit, 2 * reader.parser.MAX_DEPTH, "");
        const end = try deepAt(a, src) orelse return error.TestUnexpectedResult;
        try expectRejected(a, src[0..end]);
    }
}

test "boundary: the limit candidate never comes while the parser still accepts (random nesting)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nest = [_][]const u8{
        "(",                "[",         "{:k ",       "#{",   "#(",       "'",  "`",   "~",        "~@",         "@",       "#'",
        "^:a ",             "^{:a 1} ",  "^[a] ",      "^'a ", "^^:b :a ", "#_", "#t ", "#?(:clj ", "#?@(:clj [", "#:a{:k ", "#::{:k ",
        "#?(:cljs 1 :clj ", "'#?(:clj ", "#t #:a{:k ",
    };
    const flat = [_][]const u8{ "x ", "(a) ", "\"s\" ", "#_x ", "^:m y ", "1 ", "[[]] ", "#?(:clj 1) ", "\\( " };
    var prng = std.Random.DefaultPrng.init(0x540);
    const rnd = prng.random();
    var fired: usize = 0;
    for (0..200) |_| {
        var src: std.ArrayListUnmanaged(u8) = .empty;
        if (rnd.boolean()) try src.appendSlice(a, "[");
        // A few shapes per input, so that runs of one shape get deep.
        var pick: [3]usize = undefined;
        for (&pick) |*p| p.* = rnd.uintLessThan(usize, nest.len);
        for (0..1200) |_| {
            if (rnd.uintLessThan(u8, 8) == 0) try src.appendSlice(a, flat[rnd.uintLessThan(usize, flat.len)]);
            try src.appendSlice(a, nest[pick[rnd.uintLessThan(usize, pick.len)]]);
        }
        errdefer std.debug.print("input {s}...\n", .{src.items[0..@min(src.items.len, 200)]});
        const end = try deepAt(a, src.items) orelse continue;
        fired += 1;
        try expectRejected(a, src.items[0..end]);
    }
    try testing.expect(fired > 50);
}

test "recovery boundaries agree with the parser through conditional prefixes (clz#599)" {
    for ([_][]const u8{
        "#?(:cljs 1) x",                      "#?(:clj 1)",                                 "#?(:clj #?(:cljs 1) 2) x",
        "#?(:cljs '#?(:cljs 1) :clj :clj 2)", "#?(:clj #_1 :default 2) x",                  "#?(:default #?(:cljs 1) :clj 2) x",
        "#_#?(:cljs 1) a b",                  "^#?(:cljs 1) :m #?(:cljs 1) x",              "#?(:clj ^#?(:cljs 1) :m x)",
        "#?(:clj '#?(:cljs 1) x)",            "#?(:cljs #?(:clj 1) :clj #?(:default [1]))",
        // `#_` and a conditional that yields nothing, where a feature or a
        // form is expected; what follows the active branch; a feature
        // without a form; a feature that is a form.
        "#?(#_a :clj #_b 2) x",
        "#?(:cljs #_a b #_c :clj 2) x",       "#?(:cljs #_a) x",                            "#?(#?(:cljs :a) :clj 2) x",
        "#?(:cljs #?(:cljs a) b :clj 2) x",   "#?(:clj 1 2) x",                             "#?(:clj 1 :cljs) x",
        "#?(:clj 1 :cljs #?(:cljs 1)) x",     "#?(:cljs) x",                                "#?(:cljs 1 :cljr) x",
        "#?() x",                             "#?(::clj 1) x",                              "#?(#?(:clj :clj) 2) x",
        "#?(#?(:clj :cljs) 2) x",             "#?(#?(:clj #?(:clj :clj)) #_a 2 3) x",       "#?(:cljs :clj) x",
        "#?(:cljs :clj :clj 2) x",            "#?(:clj #?(:clj 1 2) #?(:cljs 1)) x",
    }) |body| {
        const src = try std.mem.concat(testing.allocator, u8, &.{ "'", body, " :next " });
        defer testing.allocator.free(src);
        var p = try reader.parser.Parser.init(testing.allocator, src, .{ .read_cond = .allow });
        defer p.deinit();
        _ = try p.parseFormAst();
        const want = p.consumedEnd();
        var skip = (try reader.form_skip.FormSkip.init(testing.allocator, "'", .{})).?;
        defer skip.deinit();
        const end = for (src[1..], 1..) |b, i| {
            if (try skip.feed(b)) |past| break i + 1 - past.len;
        } else return error.TestUnexpectedResult;
        errdefer std.debug.print("recovery boundary for {s}\n", .{src});
        try testing.expectEqual(@as(usize, want), end);
    }
}
