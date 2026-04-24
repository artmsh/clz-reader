const std = @import("std");
const testing = std.testing;
const clz = @import("clz");
const Parser = clz.parser.Parser;
const ast = clz.ast;

test "reader-cond: clj branch wins" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = Parser.init(arena.allocator(), "#?(:clj 1)");
    defer p.deinit();
    const id = try p.parseFormAstOpt();
    try testing.expect(id != null);
    try testing.expectEqual(@as(i64, 1), p.tree.integerValue(id.?));
}

test "reader-cond: clz beats clj (first-match)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = Parser.init(arena.allocator(), "#?(:clz 1 :clj 2)");
    defer p.deinit();
    const id = try p.parseFormAstOpt();
    try testing.expect(id != null);
    try testing.expectEqual(@as(i64, 1), p.tree.integerValue(id.?));
}

test "reader-cond: cljs skipped, clj wins" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = Parser.init(arena.allocator(), "#?(:cljs 1 :clj 2)");
    defer p.deinit();
    const id = try p.parseFormAstOpt();
    try testing.expect(id != null);
    try testing.expectEqual(@as(i64, 2), p.tree.integerValue(id.?));
}

test "reader-cond: default branch fallback" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = Parser.init(arena.allocator(), "#?(:cljs 1 :default 99)");
    defer p.deinit();
    const id = try p.parseFormAstOpt();
    try testing.expect(id != null);
    try testing.expectEqual(@as(i64, 99), p.tree.integerValue(id.?));
}

test "reader-cond: no match returns null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = Parser.init(arena.allocator(), "#?(:cljs 1)");
    defer p.deinit();
    const id = try p.parseFormAstOpt();
    try testing.expect(id == null);
}

test "reader-cond: top-level no-match produces zero roots" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = Parser.init(arena.allocator(), "#?(:cljs x)");
    var tree = try p.parseAllAst();
    defer tree.deinit();
    try testing.expectEqual(@as(usize, 0), tree.roots().len);
}

test "reader-cond: nested resolution" {
    // (a #?(:clj (b #?(:clz c))) d) => (a (b c) d)
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = Parser.init(arena.allocator(), "(a #?(:clj (b #?(:clz c))) d)");
    defer p.deinit();
    const list_id = try p.parseFormAst();
    const children = p.tree.children(list_id);
    try testing.expectEqual(@as(usize, 3), children.len);
    try testing.expectEqual(ast.NodeTag.list, p.tree.node(children[1]).tag);
    const inner = p.tree.children(children[1]);
    try testing.expectEqual(@as(usize, 2), inner.len);
}
