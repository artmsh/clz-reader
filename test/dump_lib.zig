//! A tree as text, by value: integers in decimal, floats by bits, sets and maps sorted, a name of a `#()` parameter
//! without its number. Two trees with the same text read as the same Clojure value. Metadata is left out.
const std = @import("std");
const reader = @import("clz_reader");
const ast = reader.ast;
const A = std.mem.Allocator;
const Out = std.ArrayListUnmanaged(u8);

/// Every kind of node that both dialects read.
pub const EVERY_KIND_EDN = "nil true 1 -2 1.5 \\a \\newline \"s\" \"e\\n\" 1/2 123456789012345678901 0xFFFFFFFFFFFFFFFF 1.5M foo/bar :k (a [b {c d}] #{e}) ^{:m 1} x ^:a ^b y #inst \"x\" #:n{:a 1 _/b 2} #_z ##Inf ##NaN {[1 2] 1 #{1 2} 2 #{2 3} 3 {1 2} 4 (1 2 3) 6 \"s\" 7 1.5M 8}";
/// And every kind that `.source` reads besides.
pub const EVERY_KIND = EVERY_KIND_EDN ++ " #\"r\" ::k #::{:a 1} 'q `(s ~u ~@v ~w#) @d #'v #(+ % %2 %&) #(%) (Object.) #?(:clj [1 2] :cljs 3) [#?@(:clj [4 5])] #?@(:clj [6 7]) #?(:bb 8 :clj 9) #?(:cljs #(x))";

fn dec(a: A, o: *Out, raw: []const u8) !void {
    const neg = raw[0] == '-';
    const body = if (neg or raw[0] == '+') raw[1..] else raw;
    const e = std.mem.indexOfAny(u8, body, "eE") orelse body.len;
    var digits: Out = .empty;
    var point: i64 = 0;
    var seen = false;
    for (body[0..e]) |c| {
        if (c == '.') {
            seen = true;
            continue;
        }
        try digits.append(a, c);
        if (!seen) point += 1;
    }
    if (e < body.len) point += try std.fmt.parseInt(i64, body[e + 1 ..], 10);
    var d = digits.items;
    while (d.len > 0 and d[0] == '0') {
        d = d[1..];
        point -= 1;
    }
    while (d.len > 0 and d[d.len - 1] == '0') d = d[0 .. d.len - 1];
    if (d.len == 0) return o.appendSlice(a, "M0");
    try o.print(a, "M{s}{s}e{d}", .{ if (neg) "-" else "", d, point - @as(i64, @intCast(d.len)) });
}
fn name(a: A, o: *Out, p: u8, s: []const u8, ns: ?[]const u8) !void {
    try o.append(a, p);
    // p1__12# -> p1#
    if (std.mem.indexOf(u8, s, "__")) |i| if (std.mem.endsWith(u8, s, "#") and s.len > 2 and (s[0] == 'p' or s[0] == 'r')) {
        try o.print(a, "{s}#", .{s[0..i]});
        return;
    };
    const slash = if (s.len == 1) null else std.mem.indexOfScalar(u8, s, '/');
    if (ns) |n| {
        if (slash) |i| {
            if (std.mem.eql(u8, s[0..i], "_")) return o.appendSlice(a, s[i + 1 ..]);
        } else {
            return o.print(a, "{s}/{s}", .{ n, s });
        }
    }
    try o.appendSlice(a, s);
}
fn less(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}
fn target(t: *const ast.Ast, id0: ast.NodeId) ast.NodeId {
    var id = id0;
    while (t.node(id).tag == .meta) id = t.children(id)[1];
    return id;
}
fn mapOut(a: A, o: *Out, t: *const ast.Ast, id: ast.NodeId, ns: ?[]const u8) !void {
    const kids = t.children(id);
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    var i: usize = 0;
    while (i < kids.len) : (i += 2) {
        var x: Out = .empty;
        try dump(a, &x, t, kids[i], ns);
        try x.append(a, ' ');
        try dump(a, &x, t, kids[i + 1], null);
        try parts.append(a, x.items);
    }
    std.mem.sort([]const u8, parts.items, {}, less);
    try o.append(a, '{');
    for (parts.items) |x| try o.print(a, "{s},", .{x});
    try o.append(a, '}');
}
pub fn dump(a: A, o: *Out, t: *const ast.Ast, id0: ast.NodeId, ns: ?[]const u8) error{ OutOfMemory, Overflow, InvalidCharacter }!void {
    const id = target(t, id0);
    switch (t.node(id).tag) {
        .nil => try o.appendSlice(a, "nil"),
        .boolean => try o.print(a, "{}", .{t.booleanValue(id)}),
        .integer => try o.print(a, "I{d}", .{t.integerValue(id)}),
        .big_int => try o.print(a, "I{s}", .{t.bigIntValue(id)}),
        .ratio => try o.print(a, "R{d}/{d}", .{ t.ratioValue(id).numerator, t.ratioValue(id).denominator }),
        .float => if (std.math.isNan(t.floatValue(id))) try o.appendSlice(a, "FNaN") else try o.print(a, "F{x:0>16}", .{@as(u64, @bitCast(t.floatValue(id)))}),
        .big_decimal => try dec(a, o, t.bigDecimalValue(id)),
        .character => try o.print(a, "C{d}", .{t.characterValue(id)}),
        .string => try o.print(a, "T{x}", .{t.stringValue(id)}),
        .regex => try o.print(a, "X{s}", .{t.regexValue(id)}),
        .symbol => try name(a, o, 'S', t.symbolName(id), ns),
        .keyword => try name(a, o, 'K', t.keywordValue(id), ns),
        .auto_keyword => if (std.mem.indexOfScalar(u8, t.keywordValue(id), '/') != null) try o.appendSlice(a, "ALIAS") else try o.print(a, "Kuser/{s}", .{t.keywordValue(id)}),
        .list, .vector => {
            const l = t.node(id).tag == .list;
            try o.append(a, if (l) '(' else '[');
            for (t.children(id)) |k| {
                try dump(a, o, t, k, null);
                try o.append(a, ' ');
            }
            try o.append(a, if (l) ')' else ']');
        },
        .quote, .deref, .var_quote, .unquote, .unquote_splicing => {
            try o.print(a, "(S{s} ", .{switch (t.node(id).tag) {
                .quote => "quote",
                .deref => "clojure.core/deref",
                .var_quote => "var",
                .unquote => "clojure.core/unquote",
                else => "clojure.core/unquote-splicing",
            }});
            try dump(a, o, t, t.children(id)[0], null);
            try o.appendSlice(a, " )");
        },
        .syntax_quote => try o.appendSlice(a, "SQ"),
        .set => {
            var parts: std.ArrayListUnmanaged([]const u8) = .empty;
            for (t.children(id)) |k| {
                var x: Out = .empty;
                try dump(a, &x, t, k, null);
                try parts.append(a, x.items);
            }
            std.mem.sort([]const u8, parts.items, {}, less);
            try o.appendSlice(a, "#{");
            for (parts.items) |x| try o.print(a, "{s},", .{x});
            try o.append(a, '}');
        },
        .map => try mapOut(a, o, t, id, null),
        .namespaced_map => {
            const spec = t.symbolName(t.children(id)[0]);
            if (spec.len > 2 and std.mem.startsWith(u8, spec, "::")) return o.appendSlice(a, "ALIAS");
            try mapOut(a, o, t, t.children(id)[1], if (std.mem.eql(u8, spec, "::")) "user" else spec[1..]);
        },
        .tagged_literal => {
            try o.print(a, "#{s} ", .{t.symbolName(t.children(id)[0])});
            try dump(a, o, t, t.children(id)[1], null);
        },
        .meta => unreachable,
    }
}
