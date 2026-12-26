//! The reader against the JVM's: every line of `jvm/expected.txt` holds a
//! source and what `LispReader` and `clojure.edn` made of it
//! (`jvm/generate.clj` writes it). `DIFFERS` lists where this reader goes
//! its own way.
const std = @import("std");
const testing = std.testing;
const reader = @import("clz_reader");
const ast = reader.ast;
const Parser = reader.parser.Parser;
const Dialect = reader.parser.Dialect;

const EXPECTED = @embedFile("jvm/expected.txt");

/// Sources one dialect reads otherwise than the JVM.
const DIFFERS = [_]struct { dialect: Dialect, src: []const u8 }{
    // `'` is an ordinary character to `clojure.edn`, so `'a` is a symbol
    // there. This reader rejects it: quoting is not EDN.
    .{ .dialect = .edn, .src = "'a'" },
    .{ .dialect = .edn, .src = "'## Inf" },
    .{ .dialect = .edn, .src = "^:a 'b" },
    .{ .dialect = .edn, .src = "#:'a{:b 1}" },
    .{ .dialect = .edn, .src = "#{'x (quote x)}" },
    .{ .dialect = .edn, .src = "#{'x [quote x]}" },
    .{ .dialect = .edn, .src = "#{'x x}" },
    .{ .dialect = .edn, .src = "#{'x 'y}" },
    // No `#!` comments: it is an error like any other character no macro has.
    .{ .dialect = .source, .src = "#!" },
    .{ .dialect = .source, .src = "#!a<U+A>1" },
    .{ .dialect = .source, .src = "[1 #!a<U+A>]" },
    // The JVM's own message says `%20` is the last one.
    .{ .dialect = .source, .src = "#(%21)" },
    // Only a list or a vector is spliced, not what a prefix makes a list.
    .{ .dialect = .source, .src = "[#?@(:clj '(1))]" },
    // An integer in a radix other than ten has at most 128 bits.
    .{ .dialect = .source, .src = "0x100000000000000000000000000000000" },
    .{ .dialect = .edn, .src = "0x100000000000000000000000000000000" },
    .{ .dialect = .source, .src = "2r1" ++ @as([128]u8, @splat('0')) },
    .{ .dialect = .edn, .src = "2r1" ++ @as([128]u8, @splat('0')) },
};

const Out = std.ArrayListUnmanaged(u8);
const DumpError = error{ OutOfMemory, Overflow, InvalidCharacter, InvalidUtf8 };

/// Prints forms as `dump` in `jvm/generate.clj` does.
const Dump = struct {
    a: std.mem.Allocator,
    tree: *const ast.Ast,

    fn escaped(self: Dump, out: *Out, s: []const u8) DumpError!void {
        var it = (try std.unicode.Utf8View.init(s)).iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp >= 32 and cp <= 126) try out.append(self.a, @intCast(cp)) else try out.print(self.a, "<U+{X}>", .{cp});
        }
    }

    /// A name, with the number of a `#()` parameter's gensym dropped and
    /// the namespace of a `#:ns{}` map applied.
    fn name(self: Dump, out: *Out, text: []const u8, ns: ?[]const u8) DumpError!void {
        if (std.mem.indexOf(u8, text, "__")) |i| {
            if (std.mem.endsWith(u8, text, "#")) return out.print(self.a, "{s}#", .{text[0..i]});
        }
        if (ns) |given| {
            if (std.mem.startsWith(u8, text, "_/")) return self.escaped(out, text[2..]);
            if (std.mem.indexOfScalar(u8, text, '/') == null) {
                try self.escaped(out, given);
                try out.append(self.a, '/');
            }
        }
        try self.escaped(out, text);
    }

    fn less(_: void, x: []const u8, y: []const u8) bool {
        return std.mem.order(u8, x, y) == .lt;
    }

    /// The elements of a set (`stride` 1) or map (2), sorted as text.
    fn unordered(self: Dump, out: *Out, open: []const u8, kids: []const ast.NodeId, stride: usize, ns: ?[]const u8) DumpError!void {
        const parts = try self.a.alloc([]const u8, kids.len / stride);
        for (parts, 0..) |*part, i| {
            var one: Out = .empty;
            try self.form(&one, kids[i * stride], ns);
            if (stride == 2) {
                try one.append(self.a, ' ');
                try self.form(&one, kids[i * stride + 1], null);
            }
            part.* = one.items;
        }
        std.mem.sort([]const u8, parts, {}, less);
        try out.print(self.a, "{s}{s}}}", .{ open, try std.mem.join(self.a, " ", parts) });
    }

    fn sequence(self: Dump, out: *Out, open: []const u8, kids: []const ast.NodeId, close: u8) DumpError!void {
        try out.appendSlice(self.a, open);
        for (kids, 0..) |kid, i| {
            if (i > 0) try out.append(self.a, ' ');
            try self.form(out, kid, null);
        }
        try out.append(self.a, close);
    }

    /// Unscaled value and exponent, trailing zeros dropped.
    fn decimal(self: Dump, out: *Out, text: []const u8) DumpError!void {
        const e = std.mem.indexOfAny(u8, text, "eE") orelse text.len;
        const dot = std.mem.indexOfScalar(u8, text[0..e], '.') orelse e;
        const digits = try std.mem.concat(self.a, u8, &.{ text[0..dot], text[@min(dot + 1, e)..e] });
        var exponent: i64 = if (e < text.len) try std.fmt.parseInt(i64, text[e + 1 ..], 10) else 0;
        exponent -= @intCast(e - @min(dot + 1, e));
        var unscaled = try std.fmt.parseInt(i64, digits, 10);
        if (unscaled == 0) return out.appendSlice(self.a, "0M");
        while (@rem(unscaled, 10) == 0) : (exponent += 1) unscaled = @divExact(unscaled, 10);
        try out.print(self.a, "{d}e{d}M", .{ unscaled, exponent });
    }

    fn form(self: Dump, out: *Out, id: ast.NodeId, ns: ?[]const u8) DumpError!void {
        const t = self.tree;
        const tag = t.node(id).tag;
        const kids: []const ast.NodeId = switch (tag) {
            .nil, .boolean, .integer, .big_int, .ratio, .float, .big_decimal, .character, .string, .regex, .symbol, .keyword, .auto_keyword => &.{},
            else => t.children(id),
        };
        switch (tag) {
            .nil => try out.appendSlice(self.a, "nil"),
            .boolean => try out.print(self.a, "{}", .{t.booleanValue(id)}),
            .integer => try out.print(self.a, "{d}", .{t.integerValue(id)}),
            .big_int => try out.appendSlice(self.a, t.bigIntValue(id)),
            .ratio => try out.print(self.a, "{d}/{d}", .{ t.ratioValue(id).numerator, t.ratioValue(id).denominator }),
            .float => if (std.math.isNan(t.floatValue(id)))
                try out.appendSlice(self.a, "NaN")
            else
                try out.print(self.a, "f{x:0>16}", .{@as(u64, @bitCast(t.floatValue(id)))}),
            .big_decimal => try self.decimal(out, t.bigDecimalValue(id)),
            .character => try out.print(self.a, "c{x}", .{t.characterValue(id)}),
            .string => {
                try out.append(self.a, '"');
                try self.escaped(out, t.stringValue(id));
                try out.append(self.a, '"');
            },
            .regex => {
                try out.appendSlice(self.a, "re");
                try self.escaped(out, t.regexValue(id));
            },
            .symbol => try self.name(out, t.symbolName(id), ns),
            .keyword => {
                try out.append(self.a, ':');
                try self.name(out, t.keywordValue(id), ns);
            },
            .auto_keyword => {
                try out.appendSlice(self.a, ":user/");
                try self.escaped(out, t.keywordValue(id));
            },
            .list => try self.sequence(out, "(", kids, ')'),
            .vector => try self.sequence(out, "[", kids, ']'),
            .quote => try self.sequence(out, "(quote ", kids, ')'),
            .var_quote => try self.sequence(out, "(var ", kids, ')'),
            .deref => try self.sequence(out, "(clojure.core/deref ", kids, ')'),
            .unquote => try self.sequence(out, "(clojure.core/unquote ", kids, ')'),
            .unquote_splicing => try self.sequence(out, "(clojure.core/unquote-splicing ", kids, ')'),
            .set => try self.unordered(out, "#{", kids, 1, null),
            .map => try self.unordered(out, "{", kids, 2, null),
            .namespaced_map => {
                const spec = t.symbolName(kids[0]);
                try self.unordered(out, "{", t.children(kids[1]), 2, if (std.mem.eql(u8, spec, "::")) "user" else spec[1..]);
            },
            .tagged_literal => {
                try out.append(self.a, '#');
                try self.escaped(out, t.symbolName(kids[0]));
                try out.append(self.a, ' ');
                try self.form(out, kids[1], null);
            },
            .meta => try self.form(out, kids[1], ns),
            .syntax_quote => unreachable, // the JVM expands it: no case has one
        }
    }
};

/// `src` read whole as the generator prints it, `ERR` if it is an error.
fn read(a: std.mem.Allocator, src: []const u8, dialect: Dialect) ![]const u8 {
    var p = try Parser.init(a, src, .{ .dialect = dialect, .tagged_data = true });
    const tree = p.parseAllAst() catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.UnexpectedToken, error.UnterminatedCollection => return "ERR",
    };
    var out: Out = .empty;
    const d: Dump = .{ .a = a, .tree = &tree };
    try d.sequence(&out, "", tree.root_ids.items, ' ');
    return out.items[0 .. out.items.len - 1];
}

/// `<U+HEX>` in `s` replaced by that code point.
fn unescape(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: Out = .empty;
    var rest = s;
    while (std.mem.indexOf(u8, rest, "<U+")) |i| {
        const end = std.mem.indexOfScalarPos(u8, rest, i, '>').?;
        try out.appendSlice(a, rest[0..i]);
        var buf: [4]u8 = undefined;
        const cp = try std.fmt.parseInt(u21, rest[i + 3 .. end], 16);
        try out.appendSlice(a, buf[0..try std.unicode.utf8Encode(cp, &buf)]);
        rest = rest[end + 1 ..];
    }
    try out.appendSlice(a, rest);
    return out.items;
}

fn differs(src: []const u8, dialect: Dialect) bool {
    for (DIFFERS) |d| if (d.dialect == dialect and std.mem.eql(u8, d.src, src)) return true;
    return false;
}

test "reads what the JVM's readers read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var failed: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, EXPECTED, '\n');
    while (lines.next()) |line| {
        var columns = std.mem.splitScalar(u8, line, '\t');
        const written = columns.next().?;
        const src = try unescape(a, written);
        for ([_]Dialect{ .source, .edn }) |dialect| {
            const want = columns.next().?;
            const got = try read(a, src, dialect);
            // A case listed as different must differ, or the list is stale.
            if (std.mem.eql(u8, want, got) != differs(written, dialect)) continue;
            std.debug.print("{t} {s}\n  want {s}\n  got  {s}\n", .{ dialect, written, want, got });
            failed += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

test "the table holds the generator's cases in order, and each difference is of one of them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The strings of `(def cases '[…])`.
    var p = try Parser.init(a, @embedFile("jvm/generate.clj"), .{});
    const tree = try p.parseAllAst();
    const cases = for (tree.root_ids.items) |id| {
        const kids = tree.children(id);
        // `'[…]`: the vector is the quote's only child.
        if (kids.len == 3 and tree.node(kids[1]).tag == .symbol and std.mem.eql(u8, tree.symbolName(kids[1]), "cases")) break tree.children(tree.children(kids[2])[0]);
    } else return error.NoCases;

    var used: [DIFFERS.len]bool = @splat(false);
    var lines = std.mem.tokenizeScalar(u8, EXPECTED, '\n');
    for (cases) |id| {
        var want: Out = .empty;
        const d: Dump = .{ .a = a, .tree = &tree };
        try d.escaped(&want, try unescape(a, tree.stringValue(id)));
        const line = lines.next() orelse "";
        var columns = std.mem.splitScalar(u8, line, '\t');
        try testing.expectEqualStrings(want.items, columns.next().?);
        for (DIFFERS, &used) |entry, *u| u.* = u.* or std.mem.eql(u8, entry.src, want.items);
    }
    try testing.expectEqual(null, lines.next());
    for (DIFFERS, used) |entry, u| if (!u) {
        std.debug.print("no line of the table is for {s}\n", .{entry.src});
        return error.NoSuchCase;
    };
}
