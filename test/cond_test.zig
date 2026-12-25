const std = @import("std");
const testing = std.testing;
const reader = @import("clz_reader");
const Parser = reader.parser.Parser;
const ast = reader.ast;

test "reader-cond: clj branch wins" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#?(:clj 1)", .{});
    defer p.deinit();
    const id = try p.parseFormAstOpt();
    try testing.expect(id != null);
    try testing.expectEqual(@as(i64, 1), p.tree.integerValue(id.?));
}

test "reader-cond: clz beats clj (first-match)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#?(:clz 1 :clj 2)", .{});
    defer p.deinit();
    const id = try p.parseFormAstOpt();
    try testing.expect(id != null);
    try testing.expectEqual(@as(i64, 1), p.tree.integerValue(id.?));
}

test "reader-cond: cljs skipped, clj wins" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#?(:cljs 1 :clj 2)", .{});
    defer p.deinit();
    const id = try p.parseFormAstOpt();
    try testing.expect(id != null);
    try testing.expectEqual(@as(i64, 2), p.tree.integerValue(id.?));
}

test "reader-cond: default branch fallback" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#?(:cljs 1 :default 99)", .{});
    defer p.deinit();
    const id = try p.parseFormAstOpt();
    try testing.expect(id != null);
    try testing.expectEqual(@as(i64, 99), p.tree.integerValue(id.?));
}

test "reader-cond: no match returns null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#?(:cljs 1)", .{});
    defer p.deinit();
    const id = try p.parseFormAstOpt();
    try testing.expect(id == null);
}

test "reader-cond: top-level no-match produces zero roots" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#?(:cljs x)", .{});
    defer p.deinit();
    var tree = try p.parseAllAst();
    defer tree.deinit();
    try testing.expectEqual(@as(usize, 0), tree.roots().len);
}

test "reader-cond: nested resolution" {
    // (a #?(:clj (b #?(:clz c))) d) => (a (b c) d)
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "(a #?(:clj (b #?(:clz c))) d)", .{});
    defer p.deinit();
    const list_id = try p.parseFormAst();
    const children = p.tree.children(list_id);
    try testing.expectEqual(@as(usize, 3), children.len);
    try testing.expectEqual(ast.NodeTag.list, p.tree.node(children[1]).tag);
    const inner = p.tree.children(children[1]);
    try testing.expectEqual(@as(usize, 2), inner.len);
}

test "reader-cond splice: clj branch expands into vector" {
    // [0 #?@(:clj [1 2 3]) 4] → [0 1 2 3 4]
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "[0 #?@(:clj [1 2 3]) 4]", .{});
    defer p.deinit();
    const id = try p.parseFormAst();
    const children = p.tree.children(id);
    try testing.expectEqual(@as(usize, 5), children.len);
    try testing.expectEqual(@as(i64, 0), p.tree.integerValue(children[0]));
    try testing.expectEqual(@as(i64, 1), p.tree.integerValue(children[1]));
    try testing.expectEqual(@as(i64, 2), p.tree.integerValue(children[2]));
    try testing.expectEqual(@as(i64, 3), p.tree.integerValue(children[3]));
    try testing.expectEqual(@as(i64, 4), p.tree.integerValue(children[4]));
}

test "reader-cond splice: no match leaves surrounding elements" {
    // [0 #?@(:cljs [1 2]) 3] → [0 3]
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "[0 #?@(:cljs [1 2]) 3]", .{});
    defer p.deinit();
    const id = try p.parseFormAst();
    const children = p.tree.children(id);
    try testing.expectEqual(@as(usize, 2), children.len);
    try testing.expectEqual(@as(i64, 0), p.tree.integerValue(children[0]));
    try testing.expectEqual(@as(i64, 3), p.tree.integerValue(children[1]));
}

test "reader-cond splice: map parity preserved" {
    // {:a 1 #?@(:clj [:b 2 :c 3])} → {:a 1 :b 2 :c 3}
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "{:a 1 #?@(:clj [:b 2 :c 3])}", .{});
    defer p.deinit();
    const id = try p.parseFormAst();
    const children = p.tree.children(id);
    try testing.expectEqual(@as(usize, 6), children.len);
    try testing.expectEqual(ast.NodeTag.keyword, p.tree.node(children[0]).tag);
    try testing.expectEqual(ast.NodeTag.keyword, p.tree.node(children[2]).tag);
    try testing.expectEqual(ast.NodeTag.keyword, p.tree.node(children[4]).tag);
}

test "reader-cond splice: typical ns require form" {
    // (:require #?@(:clj [[a.b] [c.d]])) — 3 children: require + 2 vectors
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "(:require #?@(:clj [[a.b] [c.d]]))", .{});
    defer p.deinit();
    const id = try p.parseFormAst();
    const children = p.tree.children(id);
    try testing.expectEqual(@as(usize, 3), children.len);
    try testing.expectEqual(ast.NodeTag.vector, p.tree.node(children[1]).tag);
    try testing.expectEqual(ast.NodeTag.vector, p.tree.node(children[2]).tag);
}

test "reader-cond splice: top-level expands to multiple roots" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#?@(:clj [1 2 3])", .{});
    defer p.deinit();
    var tree = try p.parseAllAst();
    defer tree.deinit();
    try testing.expectEqual(@as(usize, 3), tree.roots().len);
}

test "reader-cond: non-winning branch with complex form is fully parsed" {
    // Non-winning branch contains a list — verifies full stream advancement, not just scalar skip
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#?(:cljs (+ 1 2) :clj 42)", .{});
    defer p.deinit();
    const id = try p.parseFormAstOpt();
    try testing.expect(id != null);
    try testing.expectEqual(@as(i64, 42), p.tree.integerValue(id.?));
}

test "reader-cond error: non-matching map key leaves value unpaired" {
    // {#?(:cljs :a) 1 :b 2} — non-matching #? at key position contributes zero
    // forms (like #_), so the flat form list is [1 :b 2] — odd, a real parity
    // error. Conditionally dropping a whole key+value pair requires #?@
    // splicing (see "reader-cond splice: map parity preserved"), not a bare
    // #? or #_ at the key position — those only ever remove their own slot.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "{#?(:cljs :a) 1 :b 2}", .{});
    defer p.deinit();
    try testing.expectError(error.UnexpectedToken, p.parseFormAst());
}

test "map: chained #_#_ discards a whole key+value pair" {
    // {#_#_:a 1 :b 2} → {:b 2} — the idiom clj-kondo's config.clj relies on.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "{#_#_:a 1 :b 2}", .{});
    defer p.deinit();
    const id = try p.parseFormAst();
    const children = p.tree.children(id);
    try testing.expectEqual(@as(usize, 2), children.len);
    try testing.expectEqual(ast.NodeTag.keyword, p.tree.node(children[0]).tag);
}

test "reader-cond error: missing opening paren" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#? :clj 1", .{});
    defer p.deinit();
    try testing.expectError(error.UnexpectedToken, p.parseFormAst());
}

test "reader-cond error: odd forms — keyword without value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#?(:clj)", .{});
    defer p.deinit();
    try testing.expectError(error.UnexpectedToken, p.parseFormAst());
}

test "reader-cond error: non-keyword key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#?(clj 1)", .{});
    defer p.deinit();
    try testing.expectError(error.UnexpectedToken, p.parseFormAst());
}

test "reader-cond splice error: non-sequential winning branch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "[#?@(:clj 42)]", .{});
    defer p.deinit();
    try testing.expectError(error.UnexpectedToken, p.parseFormAst());
}

test "reader-cond error: EOF at loop top" {
    // '#?(' with nothing after — EOF at top of pair loop
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#?(", .{});
    defer p.deinit();
    try testing.expectError(error.UnexpectedToken, p.parseFormAst());
}

test "reader-cond error: EOF after keyword" {
    // '#?(:clj' — EOF where value was required
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#?(:clj", .{});
    defer p.deinit();
    try testing.expectError(error.UnexpectedToken, p.parseFormAst());
}

test "reader-cond splice: bare at top-level rejected by parseFormAst" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#?@(:clj [1 2])", .{});
    defer p.deinit();
    try testing.expectError(error.UnexpectedToken, p.parseFormAst());
}

test "reader-cond splice error: missing opening paren" {
    // #?@ not followed by '(' — reaches parseReaderCondSplice's lparen guard
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "[#?@ 1]", .{});
    defer p.deinit();
    try testing.expectError(error.UnexpectedToken, p.parseFormAst());
}

test "reader-cond splice error: EOF inside" {
    // EOF inside #?@(...) — parseReaderCondSplice returns UnexpectedToken on EOF
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "[#?@(", .{});
    defer p.deinit();
    try testing.expectError(error.UnexpectedToken, p.parseFormAst());
}

test "reader-cond splice: a branch with metadata splices its elements" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "[0 #?@(:clj ^:a [1 2]) 3]", "[0 #?@(:clj ^:a ^{:b 1} (1 2)) 3]", "[0 #?@(:clj ^:a []) 1 2 3]" }) |src| {
        errdefer std.debug.print("{s}\n", .{src});
        var p = try Parser.init(arena.allocator(), src, .{});
        const items = p.tree.children(try p.parseFormAst());
        try testing.expectEqual(4, items.len);
        for (items, 0..) |id, i| try testing.expectEqual(@as(i64, @intCast(i)), p.tree.integerValue(id));
    }
    for ([_][]const u8{ "[#?@(:clj ^:a x)]", "[#?@(:clj ^:a {1 2})]", "[#?@(:clj '(1 2))]" }) |src| {
        var p = try Parser.init(arena.allocator(), src, .{});
        try testing.expectError(error.UnexpectedToken, p.parseFormAst());
        try testing.expectEqualStrings(reader.parser.COND_SPLICE_NO_LIST, p.diag.?.msg.?);
    }
}

/// The integers of the vector `src` reads as.
fn expectInts(src: []const u8, opts: reader.parser.Options, want: []const i64) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    errdefer std.debug.print("{s}\n", .{src});
    var p = try Parser.init(arena.allocator(), src, opts);
    const items = p.tree.children(try p.parseFormAst());
    try testing.expectEqual(want.len, items.len);
    for (want, items) |n, id| try testing.expectEqual(n, p.tree.integerValue(id));
}

/// The message `src` fails with, and the source text it is about.
fn expectError(src: []const u8, msg: ?[]const u8, lexeme: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    errdefer std.debug.print("{s}\n", .{src});
    var p = try Parser.init(arena.allocator(), src, .{});
    try testing.expectError(error.UnexpectedToken, p.parseAllAst());
    const d = p.diag.?;
    if (msg) |text| {
        var out: std.Io.Writer.Allocating = .init(arena.allocator());
        try d.writeMessage(&out.writer);
        try testing.expectEqualStrings(text, out.written());
    } else try testing.expectEqual(null, d.msg);
    try testing.expectEqualStrings(lexeme, d.lexeme);
}

test "reader-cond splice: an error without a message where one form is needed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "['#?@(:clj [a b])]",     "[^#?@(:clj [:a b])]",      "[^:a #?@(:clj [b])]",     "[#t #?@(:clj [1])",      "[#_#?@(:clj [1 2]) 3]",
        "[##;c\n#?@(:clj [Inf])", "#?(:clj #?@(:clj [1 2]))", "#?(:cljs #?@(:clj [1]))", "#?(#?@(:clj [:clj 1]))",
    }) |src| {
        errdefer std.debug.print("{s}\n", .{src});
        var p = try Parser.init(arena.allocator(), src, .{});
        try testing.expectError(error.UnexpectedToken, p.parseAllAst());
        const d = p.diag.?;
        try testing.expectEqual(null, d.msg);
        try testing.expectEqualStrings("#?@", d.lexeme);
        try testing.expectEqual(std.mem.indexOf(u8, src, "#?@").?, p.tape.starts[d.pos]);
        try testing.expect(!p.failedAtEnd());
    }
}

test "reader-cond: #_ and a conditional that yields nothing are skipped inside a conditional" {
    for ([_][]const u8{
        "[1 #?(:clj #_a 2)]",     "[1 #?(#_a :clj 2)]",             "[1 #?(:clj #?(:cljs 1) 2)]",
        "[1 #?(:clj 2 #_a)]",     "[1 #?(:cljs #_a b :clj 2)]",     "[1 #?(:cljs #?(:cljs a) b :clj 2)]",
        "[1 #?@(:clj #_a [2])]",  "[1 #?(#?(:cljs :a) :clj 2)]",    "[1 #?(:cljs #_a) #?(#_a) 2]",
        "[1 #?(:clj #_#_a b 2)]", "[1 #?(:clj #?(:clj #?() 2) 3)]", "[1 #?@(#_a :cljs [3] #_a :clj [2] #_a)]",
    }) |src| try expectInts(src, .{}, &.{ 1, 2 });
    for ([_][]const u8{ "[1 #?(:clj #_a)]", "[1 #?(:clj #?(:cljs 1))]", "[1 #?(:cljs 1 :clj #_a)]" }) |src|
        try expectError(src, reader.parser.COND_ODD, ")");
}

test "reader-cond: after the active branch forms are read, not features and not in pairs" {
    for ([_][]const u8{
        "[1 #?(:clj 2 3)]", "[1 #?(:clj 2 3 (4) x)]", "[1 #?(:clj 2 :cljs)]", "[1 #?(:clj 2 :else 3)]", "[1 #?@(:clj [2] 4)]", "[1 #?(:clj #?(:clj 2 3) 4)]",
    }) |src| try expectInts(src, .{}, &.{ 1, 2 });
    // A feature that is not active needs no form.
    try expectInts("[1 #?(:cljs) #?(:cljs 5 :cljr) #?@(:cljs) 2]", .{}, &.{ 1, 2 });
    // They are checked all the same.
    try expectError("[#?(:clj 1 2 1x)]", "Invalid number: 1x", "1x");
    try expectError("[#?(:clj 1 :a/)]", "Invalid token: :a/", ":a/");
    try expectError("[#?(:clj 1 {:a 1 :a 2})]", "Duplicate key: :a", ":a");
    try expectError("[#?(:clj 1 ])]", null, "]");
}

test "reader-cond: a feature is a form, read by the ordinary rules" {
    try expectInts("[1 #?(::clj 1 :clj 2)]", .{}, &.{ 1, 2 });
    try expectInts("[1 #?(:a/clj 1 :clj 2)]", .{}, &.{ 1, 2 });
    try expectInts("[1 #?(#?(:clj :clj) 2)]", .{}, &.{ 1, 2 });
    try expectInts("[1 #?(#?(:clj :foo) 2)]", .{ .features = &.{"foo"} }, &.{ 1, 2 });
    for ([_][2][]const u8{
        .{ "#?(:a/ 1 :clj 2)", "Invalid token: :a/" },                   .{ "#?(: 1 :clj 2)", "Invalid token: :" },
        .{ "#?(1x 1)", "Invalid number: 1x" },                           .{ "#?([a 1x] 1)", "Invalid number: 1x" },
        .{ "#?((a) 1)", "Feature should be a keyword: (a)" },            .{ "#?(a 1)", "Feature should be a keyword: a" },
        .{ "#?(nil 1)", "Feature should be a keyword: nil" },            .{ "#?(:cljs 1 'a 2)", "Feature should be a keyword: 'a" },
        .{ "#?(^:a :clj 2)", "Metadata can only be applied to IMetas" },
    }) |c| {
        const colon = std.mem.lastIndexOf(u8, c[1], ": ");
        try expectError(c[0], c[1], if (colon) |i| c[1][i + 2 ..] else ":clj");
    }
}

test "reader-cond: :else and :none are reserved where a feature is read" {
    try expectError("#?(:else 1 :clj 2)", "Feature name :else is reserved.", ":else");
    try expectError("[#?@(:cljs 1 :none [2])]", "Feature name :none is reserved.", ":none");
    try expectError("#?(:else)", "Feature name :else is reserved.", ":else");
    try expectInts("[#?(:cljs :else :clj 1) #?(:clj 2 :none 3)]", .{}, &.{ 1, 2 });
}

test "reader-cond: a caller's feature is active beside the built-in ones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "[#?(:foo 1 :clj 2) #?(:clj 3 :foo 4) #?@(:foo [5 6]) #?(:bar 7)]", .{ .features = &.{"foo"} });
    defer p.deinit();
    const items = p.tree.children(try p.parseFormAst());
    try testing.expectEqual(@as(usize, 4), items.len);
    try testing.expectEqual(@as(i64, 1), p.tree.integerValue(items[0]));
    try testing.expectEqual(@as(i64, 3), p.tree.integerValue(items[1]));
    try testing.expectEqual(@as(i64, 5), p.tree.integerValue(items[2]));
    try testing.expectEqual(@as(i64, 6), p.tree.integerValue(items[3]));
}

test "reader-cond preserve: a conditional stays a tagged node of its whole body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "[1 #?@(:clj [2 3]) #?(:cljs 4 :default [#?(:clj 5)])]", .{ .read_cond = .preserve });
    defer p.deinit();
    const items = p.tree.children(try p.parseFormAst());
    try testing.expectEqual(@as(usize, 3), items.len);

    try testing.expectEqual(ast.NodeTag.tagged_literal, p.tree.node(items[1]).tag);
    const splice = p.tree.children(items[1]);
    try testing.expectEqualStrings("?@", p.tree.symbolName(splice[0]));
    try testing.expectEqual(ast.NodeTag.list, p.tree.node(splice[1]).tag);
    try testing.expectEqual(@as(usize, 2), p.tree.children(splice[1]).len);

    const plain = p.tree.children(items[2]);
    try testing.expectEqualStrings("?", p.tree.symbolName(plain[0]));
    const body = p.tree.children(plain[1]);
    try testing.expectEqual(@as(usize, 4), body.len);
    // The nested conditional is preserved too.
    const nested = p.tree.children(body[3]);
    try testing.expectEqual(@as(usize, 1), nested.len);
    try testing.expectEqual(ast.NodeTag.tagged_literal, p.tree.node(nested[0]).tag);
}

test "reader-cond preserve: a conditional without a list fails as one that is read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "#?[1]", "#? x", "[#?@[1]]", "#?\"(\"", "#?@(:clj", "#?", "#?@" }) |src| {
        errdefer std.debug.print("{s}\n", .{src});
        var diags: [2]reader.parser.Diagnostic = undefined;
        for (&diags, [_]reader.parser.ReadCond{ .allow, .preserve }) |*d, read_cond| {
            var p = try Parser.init(arena.allocator(), src, .{ .read_cond = read_cond });
            try testing.expect(std.meta.isError(p.parseAllAst()));
            d.* = p.diag.?;
        }
        try testing.expectEqualStrings(diags[0].msg orelse "", diags[1].msg orelse "");
        try testing.expectEqual(diags[0].pos, diags[1].pos);
        try testing.expectEqual(diags[0].at_end, diags[1].at_end);
    }
}

test "reader-cond preserve: a splice alone is one top-level form" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#?@(:clj [2 3]) 7", .{ .read_cond = .preserve });
    defer p.deinit();
    var tree = try p.parseAllAst();
    defer tree.deinit();
    try testing.expectEqual(@as(usize, 2), tree.roots().len);
    try testing.expectEqualStrings("?@", tree.symbolName(tree.children(tree.roots()[0])[0]));
    try testing.expectEqual(@as(i64, 7), tree.integerValue(tree.roots()[1]));
}

test "read-eval: rejected unless the caller asks for it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#=(+ 1 2)", .{});
    defer p.deinit();
    try testing.expectError(error.UnexpectedToken, p.parseFormAst());
    try testing.expectEqualStrings("#= not supported", p.diag.?.msg.?);

    var edn = try Parser.init(arena.allocator(), "#=(+ 1 2)", .{ .dialect = .edn, .read_eval = .pass });
    defer edn.deinit();
    try testing.expectError(error.UnexpectedToken, edn.parseFormAst());
}

test "read-eval: passed on as a tagged node of the form that follows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "[#=(+ 1 2) #= (f) #=java.lang.String 9]", .{ .read_eval = .pass });
    defer p.deinit();
    const items = p.tree.children(try p.parseFormAst());
    try testing.expectEqual(@as(usize, 4), items.len);
    for (items[0..3]) |item| {
        try testing.expectEqual(ast.NodeTag.tagged_literal, p.tree.node(item).tag);
        try testing.expectEqualStrings("=", p.tree.symbolName(p.tree.children(item)[0]));
    }
    try testing.expectEqual(@as(usize, 3), p.tree.children(p.tree.children(items[0])[1]).len);
    try testing.expectEqual(@as(usize, 1), p.tree.children(p.tree.children(items[1])[1]).len);
    try testing.expectEqualStrings("java.lang.String", p.tree.symbolName(p.tree.children(items[2])[1]));
    try testing.expectEqual(@as(i64, 9), p.tree.integerValue(items[3]));
}

test "read-eval: the form after #= is read by the ordinary rules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const opts: reader.parser.Options = .{ .read_eval = .pass };
    for ([_]struct { []const u8, ast.NodeTag }{
        .{ "#= 1", .integer },   .{ "#=(f 1)", .list },   .{ "#=1", .integer },    .{ "#=-1.5 ", .float },         .{ "#=:a", .keyword },         .{ "#=::a", .auto_keyword }, .{ "#=nil", .nil },
        .{ "#='a", .quote },     .{ "#=\"s\"", .string }, .{ "#=#_x y", .symbol }, .{ "#=#t 1", .tagged_literal }, .{ "#=#=a", .tagged_literal }, .{ "#=^:a b", .meta },       .{ "#=#?(:clj [1])", .vector },
        .{ "#=a.b/c", .symbol },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        var p = try Parser.init(arena.allocator(), c[0], opts);
        const tree = try p.parseAllAst();
        try testing.expectEqual(1, tree.roots().len);
        const parts = tree.children(tree.roots()[0]);
        try testing.expectEqualStrings("=", tree.symbolName(parts[0]));
        try testing.expectEqual(c[1], tree.node(parts[1]).tag);
    }
    for ([_][2][]const u8{ .{ "#=a/", "Invalid token" }, .{ "#=1x", "Invalid number" }, .{ "#(f #=%x)", reader.parser.BAD_FN_ARG } }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        var p = try Parser.init(arena.allocator(), c[0], opts);
        try testing.expectError(error.UnexpectedToken, p.parseAllAst());
        try testing.expectEqualStrings(c[1], p.diag.?.msg.?);
    }
    // The parameters of a `#()` count in it.
    var p = try Parser.init(arena.allocator(), "#(f #=%2)", opts);
    const tree = try p.parseAllAst();
    try testing.expectEqual(2, tree.children(tree.children(tree.roots()[0])[1]).len);
    var q = try Parser.init(arena.allocator(), "[#=", opts);
    try testing.expect(std.meta.isError(q.parseAllAst()));
    try testing.expect(q.failedAtEnd());
}
