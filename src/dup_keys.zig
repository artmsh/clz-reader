//! Duplicate keys of a `{}` or `#{}` literal, found while parsing: the JVM
//! reader rejects them in every literal it reads, quoted, discarded or in a
//! branch not taken included, and the parser is the one place every such
//! literal passes, so the check is here.
//!
//! Two keys are duplicates when the values they read as are equal, as the
//! JVM's `=` has it: `1` and `1N`, `1.0M` and `1.00M`, `[1]` and `(1)`, `'x`
//! and `(quote x)`, sets and maps in any order, `:b` and `:a/b` in `#:a{}`.
//! Metadata is ignored, as in `=`.
//!
//! What the parser cannot know the value of is compared as written (`::a`,
//! `#::{}` and `#::alias{}` maps, whose namespace the caller resolves) or is
//! equal to nothing, itself written again included ("identity forms"):
//! - a `#(...)` with parameters: each gets fresh names. (One without is the
//!   list `(fn* [] (...))`.)
//! - a syntax-quote: `x#` is a fresh gensym per read. One without `x#` does
//!   repeat on the JVM (`#{`a `a}`); here that is left to the caller.
//! - a regex (two `Pattern` objects), a NaN (as in `=`), `#=form` and, unless
//!   `Options.tagged_data`, a tagged literal (its reader fn decides the value).
//! So the check never rejects a literal whose keys may differ; a caller that
//! builds the values (clz's `datum.lower`) still checks what is left.
//!
//! Each key gets a `sketch` (a word read off its first node) that equal keys
//! share; `order` compares in full only keys whose sketches tie. Up to
//! `PAIRWISE_MAX` keys are compared pairwise, more are sorted by (sketch,
//! `order`) and compared with their neighbours. Input can make every sketch
//! tie, which only removes the shortcut: the sort is still O(n log n)
//! comparisons (the pairwise loop at most `PAIRWISE_MAX`² / 2), each stopping
//! at the first difference and so at most the size of the smaller key. That
//! is O(S log n) for a literal of S nodes whose keys all share long prefixes
//! (O(`PAIRWISE_MAX` · S) for a small one), and a key nested in other literals
//! is not rewalked once per level.
//!
//! Sets and maps have no first difference to stop at, so `order` compares
//! their hashes first (of the whole value; kept in `Memo`, so each literal is
//! hashed once per parse, O(S) in all) and sorts their elements to compare
//! them in full only when the hashes tie: they are equal then, short of a
//! 64-bit collision.
//!
//! The sort's array is on the stack up to 128 keys and in `scratch` past
//! that, freed before returning.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;
const Wyhash = std.hash.Wyhash;
const ast = @import("ast.zig");
const unpoisoned = @import("unpoisoned.zig");

/// `Diagnostic.msg` of a duplicate key. Static, as every parse-reachable
/// message; the diagnostic's lexeme is the repeated key's source text.
pub const MESSAGE = "Duplicate key";

/// Most keys compared pairwise, by `sketch` (at most 496 word compares, no
/// sort) and by `order` where sketches tie.
pub const PAIRWISE_MAX: usize = 32;

/// Sort-array bytes `firstDuplicate` keeps on its own stack before using
/// `scratch`: the scratch of a sequential source parse maps pages per
/// allocation.
const STACK_SORT_BYTES = 2048;

/// One key in the sort: its `sketch` in the high 64 bits, its index in the
/// literal's children in the low 32. Integer order is sketch order, then
/// source order.
const Entry = u128;

/// Node pairs `order` has compared on this thread; counted in test builds
/// only, where tests bound the work on adversarial input by it.
pub threadlocal var test_node_pairs: usize = 0;

/// Bytes of `firstDuplicate`'s sort array for `n` keys (0 up to
/// `PAIRWISE_MAX`), aligned as `SCRATCH_ALIGN`. An upper bound on what it
/// takes from `scratch` unless two sets or maps are compared; `par_parse`
/// plans a chunk's slab with it (a chunk that needs more is parsed again
/// sequentially).
pub fn scratchBytes(n: usize) usize {
    return if (n <= PAIRWISE_MAX) 0 else n * @sizeOf(Entry);
}
pub const SCRATCH_ALIGN = @alignOf(Entry);

pub const Options = struct {
    /// Compare tagged literals as data, equal when tag and value are (the
    /// JVM with `tagged-literal` as the reader fn), instead of as identity
    /// forms.
    tagged_data: bool = false,
    /// The keys are in the body of a `#()`: `%` and `%1` are one parameter.
    fn_args: bool = false,
};

/// Hashes of the set and map nodes compared so far. Belongs to one tree:
/// clear it with the tree. In `scratch`.
pub const Memo = std.AutoHashMapUnmanaged(ast.NodeId, u64);

/// The first key of a literal that repeats an earlier one, or null. `items`
/// are the literal's children: every `stride`-th one is a key (1 for a set,
/// 2 for a map's key/value list). `ns` is the namespace a `#:ns{}` map gives
/// its keys. O(n log n) `order` calls for n keys (at most `PAIRWISE_MAX`² / 2
/// up to `PAIRWISE_MAX` keys); O(1) memory up to 128 keys, else
/// `scratchBytes(n)` in `scratch`, plus `memo` and, for two equal sets or
/// maps, their sorted elements.
pub fn firstDuplicate(
    tree: *const ast.Ast,
    items: []const ast.NodeId,
    stride: usize,
    ns: ?[]const u8,
    opts: Options,
    memo: *Memo,
    scratch: Allocator,
) Allocator.Error!?ast.NodeId {
    const n = (items.len + stride - 1) / stride;
    if (n < 2) return null;
    var cmp: Compare = .{ .tree = tree, .opts = opts, .memo = memo, .scratch = scratch };
    if (n <= PAIRWISE_MAX) {
        var buf: [PAIRWISE_MAX]u64 = undefined;
        const sketches = buf[0..n];
        for (sketches, 0..) |*k, i| k.* = cmp.sketch(.{ .id = items[i * stride], .ns = ns });
        for (sketches[1..], 1..) |later, j| {
            for (sketches[0..j], 0..) |earlier, i| {
                if (earlier != later) continue;
                const o = cmp.order(.{ .id = items[i * stride], .ns = ns }, .{ .id = items[j * stride], .ns = ns });
                if (cmp.oom) return error.OutOfMemory;
                if (o == .eq) return items[j * stride];
            }
        }
        return null;
    }
    var stack_buf: [STACK_SORT_BYTES / @sizeOf(Entry)]Entry = undefined;
    var on_stack: std.heap.BufferFirstAllocator = .init(std.mem.asBytes(&stack_buf), scratch);
    const a = on_stack.allocator();
    const keys = try unpoisoned.alloc(a, Entry, n);
    defer unpoisoned.free(a, Entry, keys);
    for (keys, 0..) |*k, i| k.* = @as(Entry, cmp.sketch(.{ .id = items[i * stride], .ns = ns })) << 32 | (i * stride);
    const Ctx = struct {
        cmp: *Compare,
        items: []const ast.NodeId,
        ns: ?[]const u8,

        fn of(c: @This(), x: Entry, y: Entry) Order {
            return c.cmp.order(.{ .id = c.items[@as(u32, @truncate(x))], .ns = c.ns }, .{ .id = c.items[@as(u32, @truncate(y))], .ns = c.ns });
        }

        fn lessThan(c: @This(), x: Entry, y: Entry) bool {
            if (x >> 32 != y >> 32) return x < y;
            return switch (c.of(x, y)) {
                .lt => true,
                .gt => false,
                .eq => x < y,
            };
        }
    };
    const ctx: Ctx = .{ .cmp = &cmp, .items = items, .ns = ns };
    std.sort.pdq(Entry, keys, ctx, Ctx.lessThan);
    // Equal keys are neighbours, in source order. The later key of each
    // equal pair repeats an earlier one; the first such key in source order
    // is the one reported.
    var first: ?u32 = null;
    for (keys[0 .. n - 1], keys[1..]) |x, y| {
        if (x >> 32 != y >> 32) continue;
        const at: u32 = @truncate(y);
        if (ctx.of(x, y) != .eq) continue;
        if (first == null or at < first.?) first = at;
    }
    if (cmp.oom) return error.OutOfMemory;
    return if (first) |at| items[at] else null;
}

/// The form a `^m x` chain annotates.
pub fn target(tree: *const ast.Ast, id: ast.NodeId) ast.NodeId {
    var cur = id;
    while (tree.node(cur).tag == .meta) cur = tree.children(cur)[1];
    return cur;
}

/// True for the `(fn* [p1__N# ...] body)` list the parser builds from a
/// `#(...)` with parameters: its synthesized `fn*` head carries the whole
/// literal's span, which no written list's first element can.
fn isFnLiteral(tree: *const ast.Ast, id: ast.NodeId) bool {
    const kids = tree.children(id);
    if (kids.len != 3 or tree.node(kids[0]).tag != .symbol) return false;
    if (tree.node(kids[1]).tag != .vector or tree.children(kids[1]).len == 0) return false;
    const whole = tree.node(id).span;
    const head = tree.node(kids[0]).span;
    return head.start == whole.start and head.end == whole.end;
}

/// What a form is compared as; forms of two classes are never equal.
const Class = enum(u8) { nil, boolean, integer, ratio, float, decimal, character, string, symbol, keyword, auto_keyword, seq, set, map, auto_map, tagged, identity };

/// A form, and the namespace its literal gives it if it is a key of a
/// `#:ns{}` map.
const Key = struct { id: ast.NodeId, ns: ?[]const u8 = null };

/// A symbol's or keyword's name as the JVM splits it, at the first slash.
const Name = struct {
    ns: ?[]const u8,
    name: []const u8,

    /// `given` qualifies a name without a namespace; `_` as one takes a name
    /// out of it.
    fn of(text: []const u8, given: ?[]const u8) Name {
        const slash = std.mem.indexOfScalar(u8, text, '/');
        if (slash == null or text.len == 1) return .{ .ns = given, .name = text };
        const ns = text[0..slash.?];
        const name = text[slash.? + 1 ..];
        return .{ .ns = if (given != null and std.mem.eql(u8, ns, "_")) null else ns, .name = name };
    }

    fn order(a: Name, b: Name) Order {
        const by_name = orderBytes(a.name, b.name);
        if (by_name != .eq) return by_name;
        if (a.ns == null or b.ns == null) return std.math.order(@intFromBool(a.ns != null), @intFromBool(b.ns != null));
        return orderBytes(a.ns.?, b.ns.?);
    }

    fn hash(self: Name, h: *Wyhash) void {
        if (self.ns) |ns| {
            h.update(ns);
            h.update("/");
        }
        h.update(self.name);
    }

    /// `sketchBytes` of the name written out.
    fn sketch(self: Name) u64 {
        const ns = self.ns orelse return sketchBytes(self.name);
        var ends: [6]u8 = undefined;
        const len = ns.len + 1 + self.name.len;
        const k = @min(len, 3);
        for (0..k) |i| {
            ends[i] = self.at(ns, i);
            ends[k + i] = self.at(ns, len - k + i);
        }
        return sketchEnds(len, ends[0..k], ends[k..][0..k]);
    }

    fn at(self: Name, ns: []const u8, i: usize) u8 {
        if (i < ns.len) return ns[i];
        return if (i == ns.len) '/' else self.name[i - ns.len - 1];
    }
};

/// An integer's value: an `i64` whatever it was written as, or the decimal
/// text (no leading `+` or zeros) of one that is none.
const Int = union(enum) {
    small: i64,
    big: []const u8,

    fn of(tree: *const ast.Ast, id: ast.NodeId) Int {
        if (tree.node(id).tag == .integer) return .{ .small = tree.integerValue(id) };
        const text = tree.bigIntValue(id);
        return if (std.fmt.parseInt(i64, text, 10)) |v| .{ .small = v } else |_| .{ .big = text };
    }

    fn order(a: Int, b: Int) Order {
        return switch (a) {
            .small => |x| if (b == .small) std.math.order(x, b.small) else .lt,
            .big => |x| if (b == .big) orderBytes(x, b.big) else .gt,
        };
    }
};

/// A decimal's value, `0.DIGITS` times ten to the `point`: the scale it was
/// written with is no part of it (`1.0M` is `1.00M`), as in `=`.
const Decimal = struct {
    /// Digits before and after the `.`, taken together.
    whole: []const u8,
    frac: []const u8,
    /// The digits left when leading and trailing zeros go: [lo, hi).
    lo: usize,
    hi: usize,
    negative: bool,
    point: i128,
    /// The whole text, set when the exponent is out of all range (the JVM
    /// has no such decimal): compared as written.
    huge: ?[]const u8 = null,

    /// `text` has the shape the parser checked. O(text).
    fn of(text: []const u8) Decimal {
        const signed = text.len > 0 and (text[0] == '-' or text[0] == '+');
        const body = text[@intFromBool(signed)..];
        const e = std.mem.indexOfAny(u8, body, "eE") orelse body.len;
        const dot = std.mem.indexOfScalar(u8, body[0..e], '.') orelse e;
        var d: Decimal = .{
            .whole = body[0..dot],
            .frac = body[@min(dot + 1, e)..e],
            .lo = 0,
            .hi = 0,
            .negative = signed and text[0] == '-',
            .point = 0,
        };
        d.hi = d.whole.len + d.frac.len;
        while (d.lo < d.hi and d.digit(d.lo) == '0') d.lo += 1;
        while (d.hi > d.lo and d.digit(d.hi - 1) == '0') d.hi -= 1;
        if (d.lo == d.hi) {
            // Zero, whatever its sign and exponent.
            d.negative = false;
            return d;
        }
        d.point = @as(i128, @intCast(d.whole.len)) - @as(i128, @intCast(d.lo));
        if (e < body.len) {
            if (std.fmt.parseInt(i64, body[e + 1 ..], 10)) |x| d.point += x else |_| d.huge = text;
        }
        return d;
    }

    fn digit(self: *const Decimal, i: usize) u8 {
        return if (i < self.whole.len) self.whole[i] else self.frac[i - self.whole.len];
    }

    fn order(a: *const Decimal, b: *const Decimal) Order {
        if (a.huge != null or b.huge != null) {
            if (a.huge == null or b.huge == null) return std.math.order(@intFromBool(a.huge != null), @intFromBool(b.huge != null));
            return orderBytes(a.huge.?, b.huge.?);
        }
        if (a.negative != b.negative) return std.math.order(@intFromBool(a.negative), @intFromBool(b.negative));
        if (a.point != b.point) return std.math.order(a.point, b.point);
        const n = a.hi - a.lo;
        if (n != b.hi - b.lo) return std.math.order(n, b.hi - b.lo);
        for (0..n) |i| {
            const x = a.digit(a.lo + i);
            const y = b.digit(b.lo + i);
            if (x != y) return std.math.order(x, y);
        }
        return .eq;
    }

    fn hash(self: *const Decimal, h: *Wyhash) void {
        if (self.huge) |text| return h.update(text);
        h.update(&.{@intFromBool(self.negative)});
        h.update(std.mem.asBytes(&self.point));
        for (self.lo..self.hi) |i| h.update(&.{self.digit(i)});
    }
};

/// An element of a sequence: a form, or the symbol a `'x`-like prefix stands
/// for.
const Item = union(enum) { form: ast.NodeId, symbol: []const u8 };

/// The symbol at the head of the list a prefix form reads as.
fn prefixSymbol(tag: ast.NodeTag) ?[]const u8 {
    return switch (tag) {
        .quote => "quote",
        .var_quote => "var",
        .deref => "clojure.core/deref",
        .unquote => "clojure.core/unquote",
        .unquote_splicing => "clojure.core/unquote-splicing",
        else => null,
    };
}

/// A list, vector or prefix form: all are equal when their elements are.
const Seq = struct {
    head: ?[]const u8,
    kids: []const ast.NodeId,

    fn of(tree: *const ast.Ast, id: ast.NodeId) Seq {
        return .{ .head = prefixSymbol(tree.node(id).tag), .kids = tree.children(id) };
    }

    fn len(self: Seq) usize {
        return self.kids.len + @intFromBool(self.head != null);
    }

    fn item(self: Seq, i: usize) Item {
        const head = self.head orelse return .{ .form = self.kids[i] };
        return if (i == 0) .{ .symbol = head } else .{ .form = self.kids[i - 1] };
    }
};

/// A set (`stride` 1) or map (2): elements in any order, all distinct (their
/// own literal was checked before one around it is).
const Unordered = struct {
    kids: []const ast.NodeId,
    stride: usize,
    ns: ?[]const u8 = null,

    fn of(tree: *const ast.Ast, id: ast.NodeId) Unordered {
        return switch (tree.node(id).tag) {
            .set => .{ .kids = tree.children(id), .stride = 1 },
            .map => .{ .kids = tree.children(id), .stride = 2 },
            .namespaced_map => .{ .kids = tree.children(tree.children(id)[1]), .stride = 2, .ns = givenNs(tree, id) },
            else => unreachable,
        };
    }

    fn key(self: Unordered, i: usize) Key {
        return .{ .id = self.kids[i], .ns = self.ns };
    }
};

/// The namespace `#:ns{}` names; null for `#::{}` and `#::alias{}`.
fn givenNs(tree: *const ast.Ast, id: ast.NodeId) ?[]const u8 {
    return specNs(tree.symbolName(tree.children(id)[0]));
}

/// The namespace the `:ns` of a `#:ns{}` map gives its keys; null for `::`
/// and `::alias`.
pub fn specNs(spec: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, spec, "::")) null else spec[1..];
}

const Compare = struct {
    tree: *const ast.Ast,
    opts: Options,
    memo: *Memo,
    scratch: Allocator,
    /// An allocation failed: every result since is void.
    oom: bool = false,

    /// The text of the symbol `id`.
    fn symbol(self: *const Compare, id: ast.NodeId) []const u8 {
        const text = self.tree.symbolName(id);
        return if (self.opts.fn_args and std.mem.eql(u8, text, "%")) "%1" else text;
    }

    /// `id` is no `.meta` (`target`).
    fn class(self: *const Compare, id: ast.NodeId) Class {
        const tree = self.tree;
        return switch (tree.node(id).tag) {
            .nil => .nil,
            .boolean => .boolean,
            .integer, .big_int => .integer,
            .ratio => .ratio,
            .float => if (std.math.isNan(tree.floatValue(id))) .identity else .float,
            .big_decimal => .decimal,
            .character => .character,
            .string => .string,
            .symbol => .symbol,
            .keyword => .keyword,
            .auto_keyword => .auto_keyword,
            .list => if (isFnLiteral(tree, id)) .identity else .seq,
            .vector, .quote, .var_quote, .deref, .unquote, .unquote_splicing => .seq,
            .set => .set,
            .map => .map,
            .namespaced_map => if (givenNs(tree, id) != null or tree.children(tree.children(id)[1]).len == 0) .map else .auto_map,
            .tagged_literal => if (self.opts.tagged_data and !std.mem.eql(u8, tree.symbolName(tree.children(id)[0]), "=")) .tagged else .identity,
            .regex, .syntax_quote => .identity,
            .meta => unreachable,
        };
    }

    /// A word that equal keys share (`order` `.eq` implies equal sketches),
    /// read off the key's first node: its class and a few bits of its value.
    /// Unequal keys may share it too. O(1); O(digits) for a big number.
    fn sketch(self: *const Compare, k: Key) u64 {
        const tree = self.tree;
        const n = target(tree, k.id);
        const c = self.class(n);
        const bits: u64 = switch (c) {
            .nil => 0,
            .boolean => @intFromBool(tree.booleanValue(n)),
            .integer => switch (Int.of(tree, n)) {
                .small => |v| fold(@bitCast(v)),
                .big => |text| sketchBytes(text),
            },
            // 0.0 and -0.0 are equal.
            .float => fold(@bitCast(if (tree.floatValue(n) == 0) @as(f64, 0) else tree.floatValue(n))),
            .ratio => fold(@truncate(@as(u128, @bitCast(tree.ratioValue(n).numerator)) ^ tree.ratioValue(n).denominator)),
            .decimal, .tagged => fold(self.hashAtom(c, .{ .id = n })),
            .character => tree.characterValue(n),
            .string => sketchBytes(tree.stringValue(n)),
            .symbol => Name.of(self.symbol(n), k.ns).sketch(),
            .keyword => Name.of(tree.keywordValue(n), k.ns).sketch(),
            .auto_keyword => sketchBytes(tree.keywordValue(n)),
            .seq => Seq.of(tree, n).len(),
            .set, .map, .auto_map => Unordered.of(tree, n).kids.len,
            .identity => n,
        };
        return @as(u64, @backingInt(c)) << 56 | (bits & 0x00FF_FFFF_FFFF_FFFF);
    }

    /// A total order on forms in which `.eq` means that they read as equal
    /// values (file comment). Identity forms are ordered by node, so each is
    /// `.eq` only to itself. O(common prefix of the subtrees), but for sets
    /// and maps (file comment).
    fn order(self: *Compare, x: Key, y: Key) Order {
        if (builtin.is_test) test_node_pairs += 1;
        const tree = self.tree;
        const a = target(tree, x.id);
        const b = target(tree, y.id);
        const c = self.class(a);
        const cb = self.class(b);
        if (c != cb) return std.math.order(@backingInt(c), @backingInt(cb));
        return switch (c) {
            .nil => .eq,
            .boolean => std.math.order(@intFromBool(tree.booleanValue(a)), @intFromBool(tree.booleanValue(b))),
            .integer => Int.order(.of(tree, a), .of(tree, b)),
            // No NaN here (an identity form); IEEE order, so 0.0 is -0.0 as in `=`.
            .float => std.math.order(tree.floatValue(a), tree.floatValue(b)),
            .ratio => blk: {
                const p = tree.ratioValue(a);
                const q = tree.ratioValue(b);
                const by_num = std.math.order(p.numerator, q.numerator);
                break :blk if (by_num != .eq) by_num else std.math.order(p.denominator, q.denominator);
            },
            .decimal => blk: {
                const p: Decimal = .of(tree.bigDecimalValue(a));
                const q: Decimal = .of(tree.bigDecimalValue(b));
                break :blk p.order(&q);
            },
            .character => std.math.order(tree.characterValue(a), tree.characterValue(b)),
            .string => orderBytes(tree.stringValue(a), tree.stringValue(b)),
            .symbol => Name.order(.of(self.symbol(a), x.ns), .of(self.symbol(b), y.ns)),
            .keyword => Name.order(.of(tree.keywordValue(a), x.ns), .of(tree.keywordValue(b), y.ns)),
            .auto_keyword => orderBytes(tree.keywordValue(a), tree.keywordValue(b)),
            .seq => self.orderSeqs(.of(tree, a), .of(tree, b)),
            .set, .map => self.orderUnordered(a, b),
            .auto_map => blk: {
                const by_spec = orderBytes(tree.symbolName(tree.children(a)[0]), tree.symbolName(tree.children(b)[0]));
                break :blk if (by_spec != .eq) by_spec else self.orderUnordered(a, b);
            },
            .tagged => blk: {
                const p = tree.children(a);
                const q = tree.children(b);
                const by_tag = orderBytes(tree.symbolName(p[0]), tree.symbolName(q[0]));
                break :blk if (by_tag != .eq) by_tag else self.order(.{ .id = p[1] }, .{ .id = q[1] });
            },
            .identity => std.math.order(a, b),
        };
    }

    fn orderSeqs(self: *Compare, a: Seq, b: Seq) Order {
        if (a.len() != b.len()) return std.math.order(a.len(), b.len());
        for (0..a.len()) |i| {
            const o = self.orderItems(a.item(i), b.item(i));
            if (o != .eq) return o;
        }
        return .eq;
    }

    fn orderItems(self: *Compare, a: Item, b: Item) Order {
        switch (a) {
            .form => |x| switch (b) {
                .form => |y| return self.order(.{ .id = x }, .{ .id = y }),
                .symbol => return self.orderItems(b, a).invert(),
            },
            .symbol => |name| switch (b) {
                .symbol => |other| return Name.order(.of(name, null), .of(other, null)),
                .form => |id| {
                    const n = target(self.tree, id);
                    const c = self.class(n);
                    if (c != .symbol) return std.math.order(@backingInt(Class.symbol), @backingInt(c));
                    return Name.order(.of(name, null), .of(self.tree.symbolName(n), null));
                },
            },
        }
    }

    /// Two sets or two maps: by size, hash, then element by element in
    /// `order` of their keys.
    fn orderUnordered(self: *Compare, a_id: ast.NodeId, b_id: ast.NodeId) Order {
        const a: Unordered = .of(self.tree, a_id);
        const b: Unordered = .of(self.tree, b_id);
        if (a.kids.len != b.kids.len) return std.math.order(a.kids.len, b.kids.len);
        if (a.kids.len == 0) return .eq;
        const ha = self.hash(.{ .id = a_id });
        const hb = self.hash(.{ .id = b_id });
        if (ha != hb) return std.math.order(ha, hb);
        const xs = self.sorted(a) orelse return .eq;
        defer self.scratch.free(xs);
        const ys = self.sorted(b) orelse return .eq;
        defer self.scratch.free(ys);
        for (xs, ys) |i, j| {
            const by_key = self.order(a.key(i), b.key(j));
            if (by_key != .eq) return by_key;
            if (a.stride == 1) continue;
            const by_value = self.order(.{ .id = a.kids[i + 1] }, .{ .id = b.kids[j + 1] });
            if (by_value != .eq) return by_value;
        }
        return .eq;
    }

    /// Positions of the keys of `u` in its children, in `order`; null (and
    /// `oom`) without memory for them. Caller frees.
    fn sorted(self: *Compare, u: Unordered) ?[]u32 {
        const at = self.scratch.alloc(u32, u.kids.len / u.stride) catch {
            self.oom = true;
            return null;
        };
        for (at, 0..) |*p, i| p.* = @intCast(i * u.stride);
        const Ctx = struct {
            cmp: *Compare,
            u: Unordered,

            fn lessThan(c: @This(), i: u32, j: u32) bool {
                return c.cmp.order(c.u.key(i), c.u.key(j)) == .lt;
            }
        };
        std.sort.pdq(u32, at, Ctx{ .cmp = self, .u = u }, Ctx.lessThan);
        return at;
    }

    /// A hash of all of the form's value: equal forms have equal ones.
    /// O(subtree) the first time, O(1) again for a set or map (`memo`).
    fn hash(self: *Compare, k: Key) u64 {
        const tree = self.tree;
        const n = target(tree, k.id);
        const c = self.class(n);
        switch (c) {
            .seq => {
                const s: Seq = .of(tree, n);
                var h: u64 = @backingInt(c);
                for (0..s.len()) |i| h = mix(h, switch (s.item(i)) {
                    .form => |id| self.hash(.{ .id = id }),
                    .symbol => |name| hashName(.symbol, .of(name, null)),
                });
                return mix(h, s.len());
            },
            .set, .map, .auto_map => {
                if (self.memo.get(n)) |h| return h;
                const u: Unordered = .of(tree, n);
                // A sum: the elements come in any order.
                var sum: u64 = 0;
                var i: usize = 0;
                while (i < u.kids.len) : (i += u.stride) {
                    const key = self.hash(u.key(i));
                    sum +%= mix(key, if (u.stride == 1) 0 else self.hash(.{ .id = u.kids[i + 1] }));
                }
                const h = mix(@backingInt(c), sum);
                self.memo.put(self.scratch, n, h) catch {
                    self.oom = true;
                };
                return h;
            },
            .tagged => {
                const kids = tree.children(n);
                return mix(self.hashAtom(c, .{ .id = n }), self.hash(.{ .id = kids[1] }));
            },
            else => return self.hashAtom(c, .{ .id = n, .ns = k.ns }),
        }
    }

    /// Hash of a form without elements, of class `c`; of a tagged literal's
    /// tag alone. O(its text).
    fn hashAtom(self: *const Compare, c: Class, k: Key) u64 {
        const tree = self.tree;
        const n = k.id;
        var h: Wyhash = .init(@backingInt(c));
        switch (c) {
            .nil => {},
            .boolean => h.update(&.{@intFromBool(tree.booleanValue(n))}),
            .integer => switch (Int.of(tree, n)) {
                .small => |v| h.update(std.mem.asBytes(&v)),
                .big => |text| h.update(text),
            },
            .float => {
                const v: f64 = if (tree.floatValue(n) == 0) 0 else tree.floatValue(n);
                h.update(std.mem.asBytes(&v));
            },
            .ratio => {
                h.update(std.mem.asBytes(&tree.ratioValue(n).numerator));
                h.update(std.mem.asBytes(&tree.ratioValue(n).denominator));
            },
            .decimal => {
                const d: Decimal = .of(tree.bigDecimalValue(n));
                d.hash(&h);
            },
            .character => h.update(std.mem.asBytes(&@as(u32, tree.characterValue(n)))),
            .string => h.update(tree.stringValue(n)),
            .symbol => return hashName(c, .of(self.symbol(n), k.ns)),
            .keyword => return hashName(c, .of(tree.keywordValue(n), k.ns)),
            .auto_keyword => h.update(tree.keywordValue(n)),
            .tagged => h.update(tree.symbolName(tree.children(n)[0])),
            .identity => h.update(std.mem.asBytes(&n)),
            .seq, .set, .map, .auto_map => unreachable, // `hash`
        }
        return h.final();
    }
};

fn hashName(c: Class, name: Name) u64 {
    var h: Wyhash = .init(@backingInt(c));
    name.hash(&h);
    return h.final();
}

/// Two words into one; not symmetric.
fn mix(a: u64, b: u64) u64 {
    return Wyhash.hash(a, std.mem.asBytes(&b));
}

/// 64 bits into the 56 a sketch keeps, the top byte folded into the low one.
fn fold(v: u64) u64 {
    return v ^ (v >> 56);
}

/// Length and the first and last three bytes.
fn sketchBytes(s: []const u8) u64 {
    return sketchEnds(s.len, s[0..@min(s.len, 3)], s[s.len - @min(s.len, 3) ..]);
}

fn sketchEnds(len: usize, head: []const u8, tail: []const u8) u64 {
    var w: u64 = len & 0xFF;
    for (head) |b| w = w << 8 | b;
    for (tail) |b| w = w << 8 | b;
    return w;
}

fn orderBytes(x: []const u8, y: []const u8) Order {
    const by_len = std.math.order(x.len, y.len);
    return if (by_len != .eq) by_len else std.mem.order(u8, x, y);
}
