//! Who owns the memory of a tree, and what a failed allocation leaves (docs/qa/running.md, F-19, F-23, F-24).
const std = @import("std");
const testing = std.testing;
const reader = @import("clz_reader");
const alloc_lib = @import("alloc_lib.zig");
const dump_lib = @import("dump_lib.zig");
const strTimes = @import("corpus_lib.zig").strTimes;
const Ast = reader.ast.Ast;
const parser = reader.parser;
const Parser = parser.Parser;
const Options = parser.Options;
const A = std.mem.Allocator;

/// Every node of the tree in a: kinds, values and spans.
fn textOf(a: A, tree: *const Ast) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (tree.roots()) |id| {
        try dump_lib.dump(a, &out, tree, id, null);
        try out.append(a, '\n');
    }
    for (tree.nodes.items) |n| try out.print(a, "{t} {any}\n", .{ n.tag, n.span });
    return out.items;
}

fn read(a: A, long: A, scratch: A, src: []const u8, opts: Options) ![]const u8 {
    var tape = try reader.tape.Tape.buildScratch(long, scratch, src);
    defer tape.deinit(long);
    var p = try Parser.initFromTape(long, scratch, tape, opts);
    defer p.deinit();
    var tree = try p.parseAllAst();
    defer tree.deinit();
    return textOf(a, &tree);
}

/// Sets and maps as keys, more of them than are compared pair by pair, and last.
fn manyKeys(a: A, last: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendSlice(a, " #{");
    for (0..140) |i| try out.print(a, "[k{d} {{:a #{{{d} 1.5}}}}] ", .{ i, i + 2 });
    try out.appendSlice(a, "} {");
    for (0..140) |i| try out.print(a, "#{{{d} a}} {d} ", .{ i, i });
    try out.print(a, "{s}}}", .{last});
    return out.items;
}

test "ownership: whichever allocation fails, a parse of every kind of node is right or OutOfMemory, and nothing leaks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, Options }{
        .{ dump_lib.EVERY_KIND, .{ .tagged_data = true } },
        .{ dump_lib.EVERY_KIND_EDN, .{ .dialect = .edn, .tagged_data = true } },
        // Borrowed names, or the sweep fails one copy of a name after another.
        .{ try manyKeys(a, ""), .{ .borrow_source = true } },
        // A comparison without memory must not pass for one that finds nothing.
        .{ try manyKeys(a, "#{a 7} 0"), .{ .borrow_source = true } },
    }) |case| {
        const want: ?[]const u8 = read(a, a, a, case[0], case[1]) catch |e| blk: {
            try testing.expectEqual(error.UnexpectedToken, e);
            break :blk null;
        };
        for ([_]bool{ true, false }) |fail_long| for ([_]bool{ false, true }) |all_after| {
            var i: usize = 0;
            while (true) : (i += 1) {
                var fail: alloc_lib.FailAt = .{ .at = i, .all_after = all_after };
                // The allocator that does not fail finds leaks as well, and
                // both a block freed to the other.
                var long: alloc_lib.LifoCheck = .{ .child = if (fail_long) fail.allocator() else testing.allocator };
                defer long.deinit();
                var scratch: alloc_lib.LifoCheck = .{ .child = if (fail_long) testing.allocator else fail.allocator() };
                defer scratch.deinit();
                if (read(a, long.allocator(), scratch.allocator(), case[0], case[1])) |got| {
                    try testing.expectEqualStrings(want orelse return error.TestUnexpectedResult, got);
                } else |e| if (e != error.UnexpectedToken or want != null) {
                    try testing.expectEqual(error.OutOfMemory, e);
                    try testing.expect(fail.induced);
                }
                try testing.expectEqual(@as(usize, 0), long.blocks.items.len);
                try testing.expectEqual(@as(usize, 0), scratch.blocks.items.len);
                if (!fail.induced) break;
            }
            try testing.expect(i >= 1);
        };
    }
}

test "ownership: a tree outlives its parser, its tape and its source" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]parser.ReadCond{ .allow, .preserve }) |mode| {
        const src = try testing.allocator.dupe(u8, dump_lib.EVERY_KIND);
        defer testing.allocator.free(src);
        var p = try Parser.init(testing.allocator, src, .{ .read_cond = mode });
        var tree = p.parseAllAst() catch |e| {
            p.deinit();
            return e;
        };
        defer tree.deinit();
        const want = try textOf(a, &tree);
        // The testing allocator overwrites the tape as it is freed.
        p.deinit();
        @memset(src, 0xaa);
        try testing.expectEqualStrings(want, try textOf(a, &tree));
    }
}

test "ownership: borrowed texts point into the source, and the others are the tree's" {
    const Table = enum { symbols, keywords, strings, regexes, big_ints, big_decimals };
    const Case = struct { []const u8, Table, []const u8, bool };
    for ([_]Case{
        .{ "abc/def", .symbols, "abc/def", true },
        .{ "#tag x", .symbols, "tag", true },
        .{ ":k/w", .keywords, "k/w", true },
        .{ "::z", .keywords, "z", true },
        .{ "\"plain\"", .strings, "plain", true },
        .{ "\"esc\\n\"", .strings, "esc\n", false },
        .{ "#\"re\\d\"", .regexes, "re\\d", true },
        .{ "123456789012345678901", .big_ints, "123456789012345678901", true },
        .{ "-123456789012345678901", .big_ints, "-123456789012345678901", true },
        .{ "+5N", .big_ints, "5", true },
        // Its decimal text is nowhere in the source.
        .{ "0xFFFFFFFFFFFFFFFF", .big_ints, "18446744073709551615", false },
        .{ "+1.5M", .big_decimals, "1.5", true },
    }) |c| for ([_]bool{ true, false }) |borrow| {
        errdefer std.debug.print("{s}, borrow_source {}\n", .{ c[0], borrow });
        var p = try Parser.init(testing.allocator, c[0], .{ .borrow_source = borrow });
        defer p.deinit();
        var tree = try p.parseAllAst();
        defer tree.deinit();
        const text = switch (c[1]) {
            inline else => |t| @field(tree, @tagName(t)).items[0],
        };
        try testing.expectEqualStrings(c[2], text);
        const at = @intFromPtr(text.ptr) -% @intFromPtr(c[0].ptr);
        try testing.expectEqual(borrow and c[3], at < c[0].len);
        const owned = for (tree.owned.items) |o| {
            if (o.ptr == text.ptr) break true;
        } else false;
        try testing.expectEqual(!(borrow and c[3]), owned);
    };
}
