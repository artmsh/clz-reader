//! Reading from a stream (docs/qa/running.md, F-4, F-21, F-29, F-30, F-35, F-37, F-39, F-42 to F-46): what the random
//! sources of running_sim_test.zig do not reach. The reader around the tracker is the one of stream_lib.zig.
const std = @import("std");
const testing = std.testing;
const reader = @import("clz_reader");
const alloc_lib = @import("alloc_lib.zig");
const st = @import("stream_lib.zig");
const strTimes = @import("corpus_lib.zig").strTimes;
const ft = reader.form_tracker;
const parser = reader.parser;
const Parser = parser.Parser;
const FormSkip = reader.form_skip.FormSkip;
const Options = parser.Options;
const A = std.mem.Allocator;

fn repeat(a: A, head: []const u8, unit: []const u8, n: usize, tail: []const u8) ![]u8 {
    const out = try a.alloc(u8, head.len + unit.len * n + tail.len);
    @memcpy(out[0..head.len], head);
    for (0..n) |i| @memcpy(out[head.len + i * unit.len ..][0..unit.len], unit);
    @memcpy(out[out.len - tail.len ..], tail);
    return out;
}

/// What a stream read of src, a byte at a time, reports up to its first error.
fn byBytes(a: A, src: []const u8, opts: Options) !st.Events {
    var s: st.Stream = .init(a, a, opts);
    defer s.deinit();
    for (1..src.len + 1) |n| try s.give(src, @intCast(n));
    try s.finish(src);
    return s.out;
}

fn expectSame(want: st.Events, got: st.Events) !void {
    try testing.expectEqual(want.items.len, got.items.len);
    for (want.items, got.items) |x, y| {
        errdefer std.debug.print("want {t} {d}..{d} {s}\ngot  {t} {d}..{d} {s}\n", .{ x.kind, x.start, x.end, x.text, y.kind, y.start, y.end, y.text });
        try testing.expect(x.eql(y));
    }
}

test "stream: a source of 2^32 - 1 bytes is refused before a byte is read" {
    const one = [_]u8{'x'};
    // As in tape_test: only the length is looked at.
    const p: [*]const u8 = &one;
    const huge = p[0..std.math.maxInt(u32)];
    var t: ft.FormTracker = .{};
    defer t.deinit(testing.allocator);
    try testing.expectError(error.SourceTooLarge, t.feed(testing.allocator, huge));
    try testing.expectError(error.SourceTooLarge, t.feedOne(testing.allocator, huge));
    try testing.expectError(error.SourceTooLarge, ft.bracketStatus(testing.allocator, huge));
}

test "stream: an error at top level, in or after a prefix chain, shows at the token that makes it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { src: []const u8, start: u32, at: u32 }{
        .{ .src = "^08 x ", .start = 1, .at = 4 },
        .{ .src = "'#:x @y ", .start = 5, .at = 6 },
        .{ .src = "^:m 1 x ", .start = 4, .at = 6 },
        .{ .src = "#?[ x ", .start = 2, .at = 3 },
        .{ .src = ") x ", .start = 0, .at = 1 },
        .{ .src = "'') x ", .start = 2, .at = 3 },
        .{ .src = "#_ #_ ## ' #_z Inf x ", .start = 6, .at = 19 },
        .{ .src = "a ^:b ^1 c ", .start = 7, .at = 9 },
        .{ .src = "#t ^:b \"s\" c ", .start = 7, .at = 10 },
    }) |c| {
        errdefer std.debug.print("[{s}]\n", .{c.src});
        const got = try byBytes(a, c.src, .{ .tagged_data = true });
        const e = got.items[got.items.len - 1];
        try testing.expect(e.kind == .err);
        try testing.expectEqual(c.start, e.start);
        try testing.expectEqual(c.at, e.at);
        const want = (try st.whole(a, c.src, .{ .tagged_data = true })).items;
        try testing.expectEqualStrings(want[want.len - 1].text, e.text);
    }
}

test "stream: an error inside a bracket or a string shows at the closer, and in the input so far at a line end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, []const u8, u32 }{
        .{ "(08 ", ")", 1 },
        .{ "[a :b: ", "]", 3 },
        .{ "{\\ab 1 ", "}", 1 },
        .{ "(#{1 1} ", ")", 5 },
        .{ "[{:a} ", "]", 4 },
        .{ "(##Foo ", ")", 1 },
        .{ "(^1 ", "x)", 2 },
        .{ "(#:n 1 ", ")", 5 },
        .{ "(#(#( ", ")))", 3 },
        .{ "'(08 ", ")", 2 },
        .{ "\"\\q", "\"", 0 },
        .{ "(\"\\q abc", "\")", 1 },
    }) |c| {
        errdefer std.debug.print("[{s}]\n", .{c[0]});
        // What a prompt asks when a line ends (R44).
        var p = try Parser.init(a, c[0], .{});
        try testing.expectError(error.UnexpectedToken, p.parseAllAst());
        try testing.expectEqual(c[2], p.tape.starts[p.diag.?.pos]);
        try testing.expect(!p.failedAtEnd());
        const src = try std.mem.concat(a, u8, &.{ c[0], c[1] });
        const got = try byBytes(a, src, .{});
        try testing.expectEqual(@as(usize, 1), got.items.len);
        try testing.expect(got.items[0].kind == .err);
        try testing.expectEqual(c[2], got.items[0].start);
        try testing.expectEqual(@as(u32, @intCast(src.len)), got.items[0].at);
    }
}

test "stream: every read_cond and read_eval gives the forms of the whole parse, each at its last byte" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // After how many bytes the first form or error is reported. A #? is
    // final with the byte after it, which might have made it a #?@.
    const Case = struct { src: []const u8, reject: u32, preserve: u32 };
    for ([_]Case{
        .{ .src = "#?(:clj a) b ", .reject = 3, .preserve = 10 },
        .{ .src = "#?@(:clj [a]) b ", .reject = 3, .preserve = 13 },
        .{ .src = "'#?(:clj a) b ", .reject = 4, .preserve = 11 },
        .{ .src = "(#?(:clj a)) b ", .reject = 12, .preserve = 12 },
        .{ .src = "#?(:cljs a) b ", .reject = 3, .preserve = 11 },
        .{ .src = "[#?@(:clj [a])] b ", .reject = 15, .preserve = 15 },
        .{ .src = "a #?(:clj 1) ", .reject = 2, .preserve = 2 },
    }) |c| for ([_]parser.ReadCond{ .reject, .preserve }) |mode| {
        const opts: Options = .{ .read_cond = mode };
        errdefer std.debug.print("{t} [{s}]\n", .{ mode, c.src });
        const got = try byBytes(a, c.src, opts);
        try expectSame(try st.whole(a, c.src, opts), got);
        try testing.expectEqual(if (mode == .reject) c.reject else c.preserve, got.items[0].at);
    };
    for ([_]struct { []const u8, u32 }{ .{ "#=(f) y ", 5 }, .{ "'#=(f x) y ", 8 }, .{ "#=[1] y ", 5 }, .{ "(#=(f)) y ", 7 }, .{ "^:m #=(f) y ", 9 }, .{ "#=x y ", 4 }, .{ "'#=x y ", 5 }, .{ "#= x y ", 5 }, .{ "#='x y ", 5 }, .{ "(#=x) y ", 5 } }) |c| {
        errdefer std.debug.print("read_eval [{s}]\n", .{c[0]});
        const passed = try byBytes(a, c[0], .{ .read_eval = .pass });
        try expectSame(try st.whole(a, c[0], .{ .read_eval = .pass }), passed);
        try testing.expectEqual(@as(usize, 2), passed.items.len);
        try testing.expectEqual(c[1], passed.items[0].at);
        const refused = try byBytes(a, c[0], .{ .read_eval = .reject });
        try expectSame(try st.whole(a, c[0], .{ .read_eval = .reject }), refused);
        try testing.expect(refused.items[0].kind == .err);
        // At the token itself, or at the closer of the bracket around it.
        const eval = std.mem.indexOf(u8, c[0], "#=").?;
        try testing.expectEqual(if (c[0][0] == '(') c[1] else eval + 2, refused.items[0].at);
    }
}

test "stream: a chain of one opener, never closed, is refused at the token the whole parse refuses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]u32{ 64, 512, 1000 }) |max| for ([_][]const u8{ "(", "[", "{:k ", "#{", "'", "\x60", "~", "@", "#'", "^:a ", "^{:a 1} ", "#foo ", "#_", "#?(:clj ", "#:a{:k ", "~@" }) |open| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        errdefer std.debug.print("opener {s}, max_depth {d}\n", .{ open, max });
        const src = try repeat(a, "", open, max + 88, "");
        const want = (try st.whole(a, src, .{ .max_depth = max })).items[0];
        const got = (try byBytes(a, src, .{ .max_depth = max })).items[0];
        try testing.expectEqualStrings(parser.TOO_DEEP, want.text);
        try testing.expectEqualStrings(parser.TOO_DEEP, got.text);
        try testing.expectEqual(want.start, got.start);
        // With that token; the tracker counts no atom as a level, so where one is refused with the next opener.
        try testing.expect(got.at <= want.end + open.len);
    };
}

test "stream: a form within the caller's max_depth is parsed once, when it ends" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try std.mem.concat(a, u8, &.{ try repeat(a, "", "[", 1000, "x"), try repeat(a, "", "]", 1000, " y ") });
    var s: st.Stream = .init(a, a, .{ .max_depth = 2000 });
    defer s.deinit();
    for (1..2002) |n| try s.give(src, @intCast(n));
    try testing.expectEqual(@as(usize, 1), s.out.items.len);
    try testing.expectEqual(@as(u32, 2001), s.out.items[0].at);
    try testing.expectEqual(@as(u64, 1), s.attempts);
}

test "feedOne: end is the end of the number that ended, whatever follows the blanks after it" {
    for ([_][]const u8{ "1", "1x" }) |head| for ([_][]const u8{ "", " ", " ;c\n", "\n\n" }) |blanks| for ([_][]const u8{ "", "a", "(", ";c", "\"", "\"a", "#\"", "\"a\" " }) |next| {
        var buf: [32]u8 = undefined;
        const input = try std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ head, blanks, next });
        // Else the number goes on, or may.
        if (blanks.len == 0 and (next.len == 0 or next[0] == 'a' or next[0] == '#')) continue;
        errdefer std.debug.print("[{s}]\n", .{input});
        var t: ft.FormTracker = .{};
        defer t.deinit(testing.allocator);
        const fed = try t.feedOne(testing.allocator, input);
        try testing.expect(fed.boundary);
        try testing.expectEqual(@as(u32, @intCast(head.len)), fed.end);
    };
}

test "stream: after a reset a tracker is as a new one, wherever the input stopped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const heads = [_][]const u8{
        "\"ab", "#\"ab", "; c",       "08",  "abc", "\\",                            "'#?(:clj 1)",                   "'#?(:clj",    "'''",
        "^:a ", "^",     "[)",        ")",   "#",   "#:",                            "#:a",                           "(((",         "#_ #_ 1",
        "##",   "\\new", "a\xe2\x80", "~",   "#?",  "#?@(:clj [",                    "^{:a [",                        "'#?(:clj 1 ", "#?@",
        "#? ",  "#:a ",  "#t ",       "## ", "1'",  try repeat(a, "", "'", 600, ""), try repeat(a, "", "(", 600, ""),
    };
    const tails = [_][]const u8{ "a b ", "'x y ", "(a) b ", "#?(:cljs 1) 2 ", "\") x\" y ", "] a ", "{:a} ", ":k 1'a x " };
    for ([_]parser.Dialect{ .source, .edn }) |d| for (heads) |head| for (tails) |tail| {
        var used: ft.FormTracker = .{ .opts = .{ .dialect = d } };
        var fresh: ft.FormTracker = .{ .opts = .{ .dialect = d } };
        for (1..head.len + 1) |n| while ((try used.feedOne(a, head[0..n])).more) {};
        used.reset();
        for (1..tail.len + 1) |n| while (true) {
            const x = try used.feedOne(a, tail[0..n]);
            const y = try fresh.feedOne(a, tail[0..n]);
            errdefer std.debug.print("{t}, [{s}], reset, [{s}]\n", .{ d, head[0..@min(head.len, 20)], tail[0..n] });
            try testing.expectEqual(y, x);
            if (!x.more) break;
        };
    };
}

test "stream: whichever allocation fails, nothing leaks, and after a reset the rest is read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "(a [b #{c}]) '#?(:cljs 1) ^:a ^{:b [1]} x \"s\" #_ #_ 1 2 ''(1) " ++
        strTimes("(", 40) ++ "1" ++ strTimes(")", 40) ++ " " ++ strTimes("'", 40) ++ "x ";
    const want = try st.whole(a, src, .{});
    for ([_]bool{ false, true }) |all_after| {
        var i: usize = 0;
        while (true) : (i += 1) {
            // Over the testing allocator, which finds the leaks.
            var fail: alloc_lib.FailAt = .{ .at = i, .all_after = all_after };
            var s: st.Stream = .init(a, fail.allocator(), .{});
            defer s.deinit();
            for (1..src.len + 1) |n| s.give(src, @intCast(n)) catch |e| {
                try testing.expectEqual(error.OutOfMemory, e);
                fail.at = std.math.maxInt(usize);
                // Good for this and deinit only.
                s.tracker.reset();
                try s.give(src, @intCast(n));
            };
            try s.finish(src);
            try expectSame(want, s.out);
            if (!fail.induced) break;
        }
        try testing.expect(i >= 3);
    }
}

fn statusAndSkip(a: A, src: []const u8) !void {
    _ = try ft.bracketStatus(a, src);
    var skip = (try FormSkip.init(a, src[0 .. src.len / 2], .{})).?;
    defer skip.deinit();
    for (src[src.len / 2 ..]) |b| _ = try skip.feed(b);
}

test "stream: bracketStatus and a skip free all, whichever allocation fails" {
    // Conditionals in a prefix chain are what a skip allocates for.
    const src = strTimes("'#?(:clj ", 300) ++ strTimes("(", 40) ++ "1";
    for ([_]bool{ false, true }) |all_after| {
        var i: usize = 0;
        while (true) : (i += 1) {
            var fail: alloc_lib.FailAt = .{ .at = i, .all_after = all_after };
            if (statusAndSkip(fail.allocator(), src)) |_| {
                if (!fail.induced) break;
                return error.TestUnexpectedResult;
            } else |e| try testing.expectEqual(error.OutOfMemory, e);
        }
        try testing.expect(i >= 4);
    }
}

/// How many bytes of text a skip that began with head takes, those it hands
/// back not counted; null when it goes on.
fn skipped(a: A, head: []const u8, text: []const u8, opts: Options) !?usize {
    var skip = (try FormSkip.init(a, head, opts)).?;
    defer skip.deinit();
    for (text, 1..) |b, n| if (try skip.feed(b)) |past| {
        try testing.expectEqualStrings(text[n - past.len .. n], past);
        return n - past.len;
    };
    return null;
}

test "skip: a form refused for its depth ends where a parser without the limit ends it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const Shape = struct { open: []const u8, close: []const u8 = "", edn: bool = true };
    const shapes = [_]Shape{
        .{ .open = "(", .close = ")" },
        .{ .open = "[", .close = "]" },
        .{ .open = "{1 ", .close = "}" },
        .{ .open = "#{", .close = "}" },
        .{ .open = "'", .edn = false },
        .{ .open = "\x60", .edn = false },
        .{ .open = "@", .edn = false },
        .{ .open = "#'", .edn = false },
        .{ .open = "^:a " },
        .{ .open = "^", .close = " a" },
        .{ .open = "^{:a ", .close = "} b" },
        .{ .open = "#_", .close = " 1" },
        .{ .open = "#t " },
        .{ .open = "@[", .close = "]", .edn = false },
        .{ .open = "#:n{:a ", .close = "}" },
        .{ .open = "#?(:clj ", .close = ")", .edn = false },
        .{ .open = "'#?(:cljs 1 :clj ", .close = ")", .edn = false },
        .{ .open = "[#?@(:clj [", .close = "])]", .edn = false },
    };
    const mids = [_][]const u8{
        "x",              "\")\"",                "\\)",              "; )\n x",              "#\"]\\\"\"",  "(1 2)",                      "\\(",                                   "#_(a) b",   "1'a",        "#?(:cljs 1) 2",
        "'#?(:cljs 1) 3", "##Inf",                "#'a",              "#?@(:clj []) 8",       "#\\a",        "\"\\\"]\"",                  "a\"]\"b",                               "\\newline", "#_#_ 1 2 3", "\\\xe3\x80\x81",
        // A feature of the caller's, and what reads as nothing beside it.
        "#?(:bb x)",      "'#?(:cljs 1 :bb x) 2", "'#?(:bb #_1 x) 2", "'#?(#_:cljs :bb x) 2", "'#?(:x 1) 2", "'#?(:bb x :clj #?(:x 1)) 2",
        // The first active branch is the one that counts: a feature that is not active, so the 1 is dropped.
        "'#?(#?(:clj :cljs :default :clj) 1) 2",
    };
    var read: usize = 0;
    var ended: usize = 0;
    const modes = [_]struct { parser.Dialect, parser.ReadCond }{ .{ .source, .allow }, .{ .source, .preserve }, .{ .edn, .allow } };
    for ([_]u32{ 64, 512 }) |max| for (modes) |mode| for (shapes) |sh| for (mids) |mid| {
        const d, const conds = mode;
        if (d == .edn and !sh.edn) continue;
        const units = max + 88;
        const opts: Options = .{ .dialect = d, .read_cond = conds, .tagged_data = true, .max_depth = max, .features = &.{"bb"} };
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const src = try std.mem.concat(a, u8, &.{ try repeat(a, "", sh.open, units, mid), try repeat(a, "", sh.close, units, " :next ") });
        var deep = opts;
        deep.max_depth = 1300;
        var p = try Parser.init(a, src, deep);
        // Not every shape takes every form in the middle.
        _ = p.parseFormAstOpt() catch continue;
        const end = p.consumedEnd();
        read += 1;
        errdefer std.debug.print("{t}, {t}, max_depth {d}, {s} around [{s}]\n", .{ d, conds, max, sh.open, mid });
        var s: st.Stream = .init(a, a, opts);
        defer s.deinit();
        s.stop_at_error = false;
        for (1..src.len + 1) |n| try s.give(src, @intCast(n));
        try s.finish(src);
        try testing.expectEqualStrings(parser.TOO_DEEP, s.out.items[0].text);
        // What is left of the source once the refused form is gone.
        const rest = try st.whole(a, src[end..], opts);
        try testing.expectEqual(rest.items.len + 1, s.out.items.len);
        for (rest.items, s.out.items[1..]) |x, y| {
            try testing.expectEqual(x.start + end, y.start);
            try testing.expectEqualStrings(x.text, y.text);
        }
        ended += 1;
    };
    try testing.expectEqual(read, ended);
    try testing.expect(read > 250);
}

// The parser can be first to refuse, at the `)` that ends the conditional: then
// nothing of the form is left, and a skip would take the next one.
test "skip: a form refused by its last token leaves the one after it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const max = 8;
    var refused: usize = 0;
    for ([_]parser.ReadCond{ .allow, .preserve }) |conds| for ([_][2][]const u8{
        .{ "#?(:clj ", ")" },   .{ "#?(:cljs 1 :clj ", ")" },  .{ "'#?(:clj ", ")" }, .{ "#?(:cljs ", ")" },
        .{ "[#?(:clj ", ")]" }, .{ "#?(:clj #?(:clj ", "))" }, .{ "", "" },
    }) |wrap| for ([_][2][]const u8{ .{ "[", "]" }, .{ "'", "" }, .{ "^:m ", "" }, .{ "{:a ", "}" } }) |nest| for (max - 4..max + 3) |units| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const opts: Options = .{ .read_cond = conds, .max_depth = max };
        const src = try std.mem.concat(a, u8, &.{ wrap[0], try repeat(a, "", nest[0], units, "x"), try repeat(a, "", nest[1], units, wrap[1]), " :lost :after " });
        errdefer std.debug.print("{t}, {s}\n", .{ conds, src });
        var deep = opts;
        deep.max_depth = 100;
        var p = try Parser.init(a, src, deep);
        _ = try p.parseFormAstOpt();
        const end = p.consumedEnd();
        var s: st.Stream = .init(a, a, opts);
        defer s.deinit();
        s.stop_at_error = false;
        for (1..src.len + 1) |n| try s.give(src, @intCast(n));
        try s.finish(src);
        const got = s.out.items;
        const rest = try st.whole(a, src[end..], opts);
        try testing.expectEqual(2, rest.items.len);
        if (got[0].kind == .err) {
            try testing.expectEqualStrings(parser.TOO_DEEP, got[0].text);
            try testing.expectEqual(3, got.len);
        }
        for (rest.items, got[got.len - 2 ..]) |x, y| {
            try testing.expectEqual(x.start + end, y.start);
            try testing.expectEqualStrings(x.text, y.text);
        }
        refused += @intFromBool(got[0].kind == .err);
    };
    try testing.expect(refused > 100);
}

test "skip: only a conditional that is resolved can read as nothing" {
    // Kept as written it is a form; refused, it is an error, after which no branch of it is the caller's to drop.
    const src = "#?(:cljs 1) x y";
    try testing.expectEqual(13, try skipped(testing.allocator, "'''", src, .{}));
    try testing.expectEqual(11, try skipped(testing.allocator, "'''", src, .{ .read_cond = .preserve }));
    try testing.expectEqual(11, try skipped(testing.allocator, "'''", src, .{ .read_cond = .reject }));
    try testing.expectEqual(11, try skipped(testing.allocator, "#t #t ", src, .{ .dialect = .edn }));
    // Begun in what the failed read had.
    try testing.expectEqual(3, try skipped(testing.allocator, "'''#?(:cljs", " 1) x y", .{ .read_cond = .preserve }));
    try testing.expectEqual(3, try skipped(testing.allocator, "'''#?@(:cljs", " 1) x y", .{ .read_cond = .preserve }));
}

test "skip: a feature of the caller's is active, in what the failed read had and in what follows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opts: Options = .{ .features = &.{ "x/y", "bb" } };
    for ([_][]const u8{ "'#?(:bb 1) :next ", "'#?(:cljs 1 :bb 2) :next ", "'#?(:x/y 1 :clj 2) :next ", "'#?(:b 1) :next ", "'#?(:cljs 1 :clj 2) :next " }) |src| {
        var p = try Parser.init(a, src, opts);
        _ = try p.parseFormAstOpt();
        const end = p.consumedEnd();
        // Up to each token of the conditional.
        for ([_]usize{ 1, 3, 4, std.mem.indexOfScalar(u8, src, ' ').? }) |cut| {
            errdefer std.debug.print("[{s}] | [{s}]\n", .{ src[0..cut], src[cut..] });
            var skip = (try FormSkip.init(a, src[0..cut], opts)).?;
            defer skip.deinit();
            const got = for (src[cut..], cut + 1..) |b, n| {
                if (try skip.feed(b)) |past| break n - past.len;
            } else return error.TestUnexpectedResult;
            try testing.expectEqual(end, got);
        }
    }
}

test "skip: strings, comments and names of any length are skipped in constant memory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, []const u8, []const u8, usize }{
        .{ "\"", ")", "\" y", 2 },
        .{ "\"", "\\\"", "\" y", 2 },
        .{ "#\"", "];(", "\" y", 2 },
        .{ ";", "\")", "\nx y", 2 },
        .{ "a", "b", " y", 2 },
        .{ "\\a", "\xe3\x80\x81", " y", 2 },
        .{ "a", "b", "\xe3\x80\x80y", 4 },
        .{ "1", "7", "[y", 2 },
    }) |c| {
        errdefer std.debug.print("{s}{s}...\n", .{ c[0], c[1] });
        const text = try repeat(a, c[0], c[1], (256 << 10) / c[1].len, c[2]);
        var held: alloc_lib.Counting = .{ .child = testing.allocator };
        try testing.expectEqual(text.len - c[3], (try skipped(held.allocator(), "''", text, .{})).?);
        try testing.expectEqual(@as(usize, 0), held.peak);
    }
}

test "skip: ends at an atom that a bracket ends, at a closer with nothing open, and not before the end of input" {
    for ([_]struct { []const u8, ?usize }{
        .{ "x[1]", 1 },
        .{ "\\a(", 2 },
        .{ "\"s\"x", 3 },
        .{ ")", 1 },
        .{ " ] a", 2 },
        .{ "\"a) ", null },
        .{ "(a ", null },
        .{ "#_ a ", null },
        .{ "; x ", null },
        .{ "", null },
    }) |c| {
        errdefer std.debug.print("[{s}]\n", .{c[0]});
        try testing.expectEqual(c[1], try skipped(testing.allocator, "''", c[0], .{}));
    }
    // Two forms in one dialect, one number in the other.
    try testing.expectEqual(1, try skipped(testing.allocator, "#t", "1'a ", .{}));
    try testing.expectEqual(3, try skipped(testing.allocator, "#t", "1'a ", .{ .dialect = .edn }));
}

test "firstErrorAt: the diagnostic of the whole parse, or false where nothing is wrong or it cannot know" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const form = struct {
        fn at(tok: u32, depth: u32) parser.Resume {
            return .{ .form = .{ .tok = tok, .depth = depth } };
        }
    }.at;
    for ([_]struct { []const u8, parser.Resume, bool }{
        .{ "a (b 08 c) :d:", form(3, 1), true },
        .{ "a\n(b 08 c) :d:", form(1, 0), true },
        .{ "a (b 08 c) :d:", form(0, 0), false },
        .{ "a (b 08 c) :d:", form(2, 1), false },
        .{ "\n [{:a 1 :b} 08]", .{ .odd_map = 5 }, true },
        .{ "{:a 1 [2] 3 :a 4}", .{ .repeat = .{ .first = 1, .again = 7, .depth = 1 } }, true },
        .{ "{:a 1 [2] 3 :b 4}", .{ .repeat = .{ .first = 1, .again = 7, .depth = 1 } }, false },
        .{ "#:n{:a 1 :n/a 4}", .{ .repeat = .{ .first = 2, .again = 4, .depth = 2, .ns = "n" } }, true },
        .{ "#:n{:a 1 :m/a 4}", .{ .repeat = .{ .first = 2, .again = 4, .depth = 2, .ns = "n" } }, false },
        .{ "(a ]", form(0, 0), true },
        .{ "(a (b", form(2, 1), true },
        .{ "x \"\\q\"", form(1, 0), true },
        .{ "[^1 x]", form(1, 1), true },
        // Whether a #( is an error depends on what is around it.
        .{ "#(a #(b))", form(0, 0), false },
        .{ "#(a #(b))", form(2, 1), false },
    }) |c| {
        errdefer std.debug.print("[{s}] {any}\n", .{ c[0], c[1] });
        var p = try Parser.init(a, c[0], .{});
        try testing.expectEqual(c[2], try p.firstErrorAt(c[1]));
        if (!c[2]) {
            try testing.expectEqual(null, p.diag);
            continue;
        }
        var w = try Parser.init(a, c[0], .{});
        _ = w.parseAllAst() catch {};
        const x = p.diag.?;
        const y = w.diag.?;
        try testing.expectEqual(y.err, x.err);
        try testing.expectEqual(y.pos, x.pos);
        try testing.expectEqual(y.line, x.line);
        try testing.expectEqual(y.col, x.col);
        try testing.expectEqual(y.detail, x.detail);
        try testing.expectEqualStrings(y.lexeme, x.lexeme);
        try testing.expectEqualStrings(y.msg orelse "", x.msg orelse "");
    }
}
