//! Bounded range parse (clz#456 part 5): parsing tape[lo..hi] between
//! top-level boundaries equals the sequential parse, `LineCursor.at` equals a
//! walked cursor, and `payloadTable` classifies every node tag.
const std = @import("std");
const testing = std.testing;
const reader = @import("clz_reader");
const ast = reader.ast;
const Tape = reader.tape.Tape;
const LineCursor = reader.tape.LineCursor;
const Parser = reader.parser.Parser;
const corpus_lib = @import("corpus_lib.zig");

/// Range-parse every consecutive boundary pair and compare each root's span
/// with the sequential tree. Sources the sequential parser rejects are skipped.
/// Returns false (nothing checked) when the sequential parse fails.
fn checkRanges(a: std.mem.Allocator, src: []const u8) !bool {
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var seq = try Parser.initFromTape(a, a, t, .{});
    defer seq.deinit();
    var tree = seq.parseAllAst() catch return false;
    defer tree.deinit();
    var bp = try Parser.initFromTape(a, a, t, .{});
    defer bp.deinit();
    var bounds: std.ArrayListUnmanaged(u32) = .empty;
    defer bounds.deinit(a);
    try bp.topLevelBoundaries(&bounds);
    var root_i: usize = 0;
    for (bounds.items[0 .. bounds.items.len - 1], bounds.items[1..]) |lo, hi| {
        var p = try Parser.initRange(a, t, .{}, lo, hi - lo + 1);
        defer p.deinit();
        var sub = try p.parseRangeAst(hi);
        defer sub.deinit();
        for (sub.roots()) |r| {
            try testing.expectEqual(tree.node(tree.roots()[root_i]).span, sub.node(r).span);
            root_i += 1;
        }
    }
    try testing.expectEqual(tree.roots().len, root_i);
    return true;
}

test "LineCursor.at equals a walked cursor at every token start (core.clj)" {
    const a = testing.allocator;
    const src = try corpus_lib.readFile(a, corpus_lib.CORE);
    defer a.free(src);
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var walked: LineCursor = .{};
    for (t.starts) |x| {
        var seeded = LineCursor.at(t.newlines, x);
        const want = walked.lineCol(t.newlines, x);
        try testing.expectEqual(want, seeded.lineCol(t.newlines, x));
    }
}

test "topLevelBoundaries: ascending, starts at 0, ends at eof (core.clj)" {
    const a = testing.allocator;
    const src = try corpus_lib.readFile(a, corpus_lib.CORE);
    defer a.free(src);
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var bp = try Parser.initFromTape(a, a, t, .{});
    defer bp.deinit();
    var bounds: std.ArrayListUnmanaged(u32) = .empty;
    defer bounds.deinit(a);
    try bp.topLevelBoundaries(&bounds);
    try testing.expect(bounds.items.len >= 2);
    try testing.expectEqual(@as(u32, 0), bounds.items[0]);
    try testing.expectEqual(t.len() - 1, bounds.items[bounds.items.len - 1]);
    for (bounds.items[1..], bounds.items[0 .. bounds.items.len - 1]) |hi, lo| try testing.expect(hi > lo);
}

test "range parse equals sequential between top-level boundaries (core.clj)" {
    const a = testing.allocator;
    const src = try corpus_lib.readFile(a, corpus_lib.CORE);
    defer a.free(src);
    try testing.expect(try checkRanges(a, src));
}

fn rangeCb(checked: *usize, a: std.mem.Allocator, _: []const u8, src: []const u8) anyerror!void {
    if (try checkRanges(a, src)) checked.* += 1;
}

test "range parse equals sequential for every corpus file" {
    // walkCorpusWith leaks its path/source buffers into `a`: give it an arena.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var checked: usize = 0;
    _ = try corpus_lib.walkCorpusWith(a, corpus_lib.SRC, &checked, rangeCb);
    _ = try corpus_lib.walkCorpusWith(a, corpus_lib.TESTS, &checked, rangeCb);
    try testing.expect(checked > 0);
}

test "range parse: a form overshooting hi is UnexpectedToken" {
    const a = testing.allocator;
    const src = "(a) (b c)";
    var t = try Tape.build(a, src);
    defer t.deinit(a);
    var idx: u32 = 0;
    for (t.starts, 0..) |s, i| {
        if (s == 4) idx = @intCast(i);
    }
    try testing.expect(idx != 0);
    var p = try Parser.initRange(a, t, .{}, 0, t.len());
    defer p.deinit();
    try testing.expectError(error.UnexpectedToken, p.parseRangeAst(idx + 1));
}

test "payloadTable classification" {
    try testing.expectEqual(ast.PayloadTable.symbols, ast.payloadTable(.symbol));
    try testing.expectEqual(ast.PayloadTable.keywords, ast.payloadTable(.auto_keyword));
    try testing.expectEqual(ast.PayloadTable.ranges, ast.payloadTable(.list));
    try testing.expectEqual(ast.PayloadTable.none, ast.payloadTable(.nil));
    for (std.enums.values(ast.NodeTag)) |tag| {
        try testing.expectEqual(tag == .nil, ast.payloadTable(tag) == .none);
    }
}
