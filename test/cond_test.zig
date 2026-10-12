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
