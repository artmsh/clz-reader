// test/parinfer_test.zig
const std = @import("std");
const testing = std.testing;
const reader = @import("clz_reader");
const corpus_lib = @import("corpus_lib.zig");
const parinfer = reader.parinfer;
const Parser = reader.parser.Parser;
const Tape = reader.tape.Tape;

fn expectParinfer(input: []const u8, expected: []const u8) !void {
    const result = try parinfer.indentMode(input, testing.allocator);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings(expected, result);
}

test "already balanced — no change" {
    try expectParinfer("(+ 1 2)", "(+ 1 2)");
}

test "empty input — no change" {
    try expectParinfer("", "");
}

test "single unclosed paren" {
    try expectParinfer("(+ 1 2", "(+ 1 2)");
}

test "single unclosed bracket" {
    try expectParinfer("[1 2 3", "[1 2 3]");
}

test "single unclosed brace" {
    try expectParinfer("{:a 1", "{:a 1}");
}

test "nested: two unclosed" {
    try expectParinfer("(a (b (c", "(a (b (c)))");
}

test "multi-line — simple" {
    try expectParinfer("(defn foo\n  [x]\n  x", "(defn foo\n  [x]\n  x)");
}

test "multi-line — nested unclosed" {
    try expectParinfer(
        "(let [x 1\n      y 2]\n  (+ x y",
        "(let [x 1\n      y 2]\n  (+ x y))",
    );
}

test "string with parens — ignored" {
    try expectParinfer(
        "(defn foo [] \"str with (paren\"",
        "(defn foo [] \"str with (paren\")",
    );
}

test "comment with parens — ignored" {
    try expectParinfer("; comment (\n(+ 1 2", "; comment (\n(+ 1 2)");
}

test "mixed bracket types" {
    try expectParinfer("(vec {:a [1 2", "(vec {:a [1 2]})");
}

test "escaped quote in string" {
    try expectParinfer("(str \"say \\\"hi\\\"\"", "(str \"say \\\"hi\\\"\")");
}

test "already balanced multi-line" {
    const s = "(defn foo [x]\n  (+ x 1))";
    try expectParinfer(s, s);
}

test "mismatched bracket returns error" {
    const result = parinfer.indentMode("(+ 1]", testing.allocator);
    try testing.expectError(error.MismatchedBracket, result);
}

test "just whitespace — balanced" {
    try expectParinfer("   ", "   ");
}

fn expectRefused(input: []const u8, want: anyerror) !void {
    errdefer std.debug.print("input: {s}\n", .{input});
    if (parinfer.indentMode(input, testing.allocator)) |result| {
        defer testing.allocator.free(result);
        std.debug.print("result: {s}\n", .{result});
        return error.TestExpectedError;
    } else |err| try testing.expectEqual(want, err);
}

test "a comment at the end is closed by a line feed before the closers" {
    try expectParinfer("(a ; c", "(a ; c\n)");
    try expectParinfer("(a ; c\n", "(a ; c\n)");
    try expectParinfer("[1 ;; \"(", "[1 ;; \"(\n]");
    try expectParinfer("(a ;x\n ;y", "(a ;x\n ;y\n)");
    try expectParinfer("(a) ; c", "(a) ; c");
}

test "an open string or character is an error" {
    for ([_][]const u8{ "\"", "(a \"b", "(a \"b)", "(a \"b\\\"", "(a #\"b", "(a \"b\" \"" }) |s| try expectRefused(s, error.UnterminatedString);
    for ([_][]const u8{ "\\", "(a \\", "[\\( \\" }) |s| try expectRefused(s, error.UnterminatedCharacter);
}

test "characters, regexes and strings are read as the lexer reads them" {
    for ([_][2][]const u8{
        .{ "[\\( 1]", "[\\( 1]" },
        .{ "[\\( 1", "[\\( 1]" },
        .{ "[\\[ \\] 1", "[\\[ \\] 1]" },
        .{ "[\\[ \\] 1]", "[\\[ \\] 1]" },
        .{ "(\\\"", "(\\\")" },
        .{ "(a\"b\"", "(a\"b\")" },
        .{ "(\\\" a", "(\\\" a)" },
        .{ "(\\; 1", "(\\; 1)" },
        .{ "(\\newline", "(\\newline)" },
        .{ "(\\)", "(\\))" },
        .{ "(\\ ", "(\\ )" },
        .{ "(#\"[\"", "(#\"[\")" },
        .{ "#{#(a {", "#{#(a {})}" },
    }) |c| try expectParinfer(c[0], c[1]);
}

test "one to three open brackets of each kind" {
    for ([_][2][]const u8{
        .{ "(", ")" },  .{ "((", "))" },   .{ "(a (b (c", ")))" },
        .{ "[", "]" },  .{ "[[", "]]" },   .{ "[1 [2 [3", "]]]" },
        .{ "{", "}" },  .{ "{1 {", "}}" }, .{ "{1 {2 {3 4", "}}}" },
        .{ "#{", "}" }, .{ "#{#{", "}}" }, .{ "#{1 #{2 #{3", "}}}" },
        .{ "#(", ")" }, .{ "[#(", ")]" },  .{ "{1 [#(f %", ")]}" },
    }) |c| {
        var buf: [32]u8 = undefined;
        try expectParinfer(c[0], try std.fmt.bufPrint(&buf, "{s}{s}", .{ c[0], c[1] }));
    }
}

test "depth has no limit" {
    const a = testing.allocator;
    for ([_]usize{ 64, 65, 512, 513, 100_000 }) |n| {
        const text = try a.alloc(u8, 2 * n);
        defer a.free(text);
        @memset(text[0..n], '[');
        @memset(text[n..], ']');
        errdefer std.debug.print("{d} brackets\n", .{n});
        try expectParinfer(text[0..n], text);
        try expectParinfer(text, text);
    }
}

test "the first bracket error of the text is the one reported" {
    for ([_][]const u8{ ")", "(a))", "(a]", "(]", "{(}", "[\\( )", "(a] \"b", "(a] \\" }) |s| try expectRefused(s, error.MismatchedBracket);
}

test "input that closers alone do not make readable is an error" {
    for ([_][]const u8{
        // A form is missing.
        "'",        "(a '", "(a #_", "(a ^:m", "^{:a 1", "(a #inst", "{:a", "{:a 1 [2", "#?(:clj", "(a #:n", "(a ##", "(a #",
        // The last element repeats one as long as it goes no further.
        "#{[1] [1",
        // Wrong whatever follows.
        "(08",  "(a/ b",
    }) |s| try expectRefused(s, error.Unreadable);
}

test "the caller's options decide what is readable" {
    const a = testing.allocator;
    const src = "{:a #?(:cljs 1)";
    try expectRefused(src, error.Unreadable);
    const cljs = try parinfer.indentModeWith(src, a, .{ .features = &.{"cljs"} });
    defer a.free(cljs);
    try testing.expectEqualStrings("{:a #?(:cljs 1)}", cljs);
    try testing.expectError(error.Unreadable, parinfer.indentModeWith("(a @b", a, .{ .dialect = .edn }));
}

test "an allocation that fails is OutOfMemory and leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(a: std.mem.Allocator) !void {
            a.free(try parinfer.indentMode("(a [b {c #{[1] [2 3", a));
        }
    }.f, .{});
}

/// What the cuts of a run came to; a kind that never comes up is not tested.
const Seen = struct { closed: u32 = 0, comment: u32 = 0, string: u32 = 0, character: u32 = 0, unreadable: u32 = 0 };

/// `indentMode` of the readable `whole.source` cut at byte `k`, against the
/// closers that the tape of the whole source gives.
fn checkCut(a: std.mem.Allocator, whole: Tape, k: usize, seen: *Seen) !void {
    const cut = whole.source[0..k];
    var want: std.ArrayListUnmanaged(u8) = .empty;
    try want.appendSlice(a, cut);
    var open: std.ArrayListUnmanaged(u8) = .empty;
    var i: u32 = 0;
    while (whole.tags[i] != .eof and whole.ends[i] <= k) : (i += 1) switch (whole.tags[i]) {
        .lparen, .hash_fn => try open.append(a, ')'),
        .lbracket => try open.append(a, ']'),
        .lbrace, .hash_set => try open.append(a, '}'),
        .rparen, .rbracket, .rbrace => _ = open.pop(),
        else => {},
    };
    // Token `i` is the first to end past the cut.
    const start = whole.starts[i];
    const result = parinfer.indentMode(cut, testing.allocator);
    defer if (result) |r| testing.allocator.free(r) else |_| {};
    if (start < k) switch (whole.tags[i]) {
        .string, .regex => |tag| if (tag == .string or k > start + 1) {
            seen.string += 1;
            return testing.expectError(error.UnterminatedString, result);
        },
        .character => if (k == start + 1) {
            seen.character += 1;
            return testing.expectError(error.UnterminatedCharacter, result);
        },
        else => {},
    } else if (open.items.len != 0) {
        const gap = cut[if (i == 0) 0 else whole.ends[i - 1]..];
        const line = if (std.mem.lastIndexOfScalar(u8, gap, '\n')) |nl| gap[nl..] else gap;
        if (std.mem.indexOfScalar(u8, line, ';') != null) {
            seen.comment += 1;
            try want.append(a, '\n');
        }
    }
    while (open.pop()) |c| try want.append(a, c);

    var p = try Parser.init(a, want.items, .{});
    if (p.parseAllAst()) |_| {
        seen.closed += 1;
        try testing.expectEqualStrings(want.items, try result);
    } else |_| {
        seen.unreadable += 1;
        try testing.expectError(error.Unreadable, result);
        // After a whole token the input is right as far as it goes: what is
        // wrong is that it ends, or what ending early makes of its last form.
        // (Half of a whitespace character is no whole token but a bad name.)
        const in_char = whole.source[k] & 0xC0 == 0x80;
        const d = p.diag.?;
        const dup = if (d.msg) |m| std.mem.eql(u8, m, reader.dup_keys.MESSAGE) else false;
        if (start >= k and !in_char) try testing.expect(dup or p.tape.starts[d.pos] >= k);
    }
}

/// Writes random readable source. Atoms are numbered, so that few keys repeat.
const Gen = struct {
    rng: std.Random,
    a: std.mem.Allocator,
    out: std.ArrayListUnmanaged(u8) = .empty,
    n: u32 = 0,
    in_fn: bool = false,

    fn put(g: *Gen, comptime fmt: []const u8, args: anytype) !void {
        try g.out.print(g.a, fmt, args);
    }

    fn one(g: *Gen, of: []const []const u8) !void {
        try g.out.appendSlice(g.a, of[g.rng.uintLessThan(usize, of.len)]);
    }

    fn gap(g: *Gen) !void {
        try g.one(&.{ " ", " ", " ", "\n", ", ", " ; it's ( \" \\\n", " ;;[;\n  ", " #_x ", " #_ #_ [1 \\)] \"}\" ", "\xe3\x80\x80" });
    }

    fn forms(g: *Gen, count: usize, depth: u32) anyerror!void {
        for (0..count) |i| {
            if (i != 0 or g.rng.boolean()) try g.gap();
            try g.form(depth);
        }
        if (g.rng.boolean()) try g.gap();
    }

    fn around(g: *Gen, open: []const u8, close: []const u8, count: usize, depth: u32) anyerror!void {
        try g.out.appendSlice(g.a, open);
        try g.forms(count, depth);
        try g.out.appendSlice(g.a, close);
    }

    fn form(g: *Gen, depth: u32) anyerror!void {
        g.n += 1;
        const n = g.n;
        const count = g.rng.uintLessThan(usize, 4);
        const kinds: u8 = if (depth == 0) 8 else 26;
        switch (g.rng.uintLessThan(u8, kinds)) {
            0, 1 => try g.put("s{d}", .{n}),
            2 => try g.put(":a.b/k{d}", .{n}),
            3 => try g.put("{d}/7919", .{n}),
            4 => try g.put("\"{d} \\\" ([; \\\\\"", .{n}),
            5 => try g.put("#\"{d}[(\\\"{{]\"", .{n}),
            6 => try g.one(&.{ "\\(", "\\]", "\\\"", "\\;", "\\\\", "\\ ", "\\newline", "\\o101", "\\\xc3\xa9" }),
            7 => try g.put("##-Inf", .{}),
            8, 9, 10 => try g.around("(", ")", count, depth - 1),
            11, 12, 13 => try g.around("[", "]", count, depth - 1),
            14, 15 => try g.around("{", "}", 2 * count, depth - 1),
            16 => try g.around("#{", "}", count, depth - 1),
            // One element goes on where the other ends.
            17 => try g.put("#{{[{d}] [{d} 2]}}", .{ n, n }),
            18 => {
                const outer = g.in_fn;
                g.in_fn = true;
                defer g.in_fn = outer;
                try g.around(if (outer) "(" else "#(", ")", count, depth - 1);
            },
            19 => {
                try g.one(&.{ "'", "@", "`", "~", "~@", "#'", "#my/tag ", "#_x ' " });
                try g.form(depth - 1);
            },
            20 => try g.put("^:m{d} s", .{n}),
            21 => {
                try g.around("^{", "}", 2 * count, depth - 1);
                try g.around(" [", "]", count, depth - 1);
            },
            22 => try g.around("#:n{", "}", 2 * count, depth - 1),
            23, 24 => {
                try g.put("#?(:cljs ", .{});
                try g.form(depth - 1);
                try g.put(" :clj ", .{});
                try g.form(depth - 1);
                try g.put(")", .{});
            },
            25 => try g.around("#?@(:clj [", "])", 2 * count, depth - 1),
            else => unreachable,
        }
    }
};

test "a readable source cut anywhere is closed, or refused for the reason it has" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var seen: Seen = .{};
    var unread: u32 = 0;
    const seeds = 40;
    for (0..seeds) |seed| {
        _ = arena.reset(.retain_capacity);
        var prng = std.Random.DefaultPrng.init(seed);
        var g: Gen = .{ .rng = prng.random(), .a = a };
        try g.around("(", ")", 3, 4);
        const src = g.out.items;
        errdefer std.debug.print("seed {d}: {s}\n", .{ seed, src });
        var p = try Parser.init(a, src, .{});
        // A key can still repeat (`\(`), and `#?@` stand where one form must.
        _ = p.parseAllAst() catch {
            unread += 1;
            continue;
        };
        try expectParinfer(src, src);
        for (0..src.len) |k| {
            errdefer std.debug.print("cut at {d}: {s}\n", .{ k, src[0..k] });
            try checkCut(a, p.tape, k, &seen);
        }
    }
    errdefer std.debug.print("{d} of {d} sources unreadable; {any}\n", .{ unread, seeds, seen });
    try testing.expect(unread < seeds / 2);
    inline for (.{ seen.closed, seen.comment, seen.string, seen.character, seen.unreadable }) |n| try testing.expect(n > 20);
}

test "corpus files come back unchanged and cut files closed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var seen: Seen = .{};
    for ([_][]const u8{ corpus_lib.SRC, corpus_lib.TESTS }) |root| {
        _ = try corpus_lib.walkCorpusWith(arena.allocator(), root, &seen, struct {
            fn f(s: *Seen, a: std.mem.Allocator, path: []const u8, src: []const u8) anyerror!void {
                if (src.len > 16 << 10) return;
                errdefer std.debug.print("{s}\n", .{path});
                const whole = try Tape.build(a, src);
                try expectParinfer(src, src);
                var prng = std.Random.DefaultPrng.init(src.len);
                for (0..10) |_| {
                    const k = prng.random().uintLessThan(usize, src.len);
                    errdefer std.debug.print("cut at {d}\n", .{k});
                    try checkCut(a, whole, k, s);
                }
            }
        }.f);
    }
    try testing.expect(seen.closed > 100);
}
