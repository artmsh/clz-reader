//! Duplicate keys in map and set literals, found while parsing (clz#560).
//!
//! The JVM reader builds each literal from the forms it read and throws
//! "Duplicate key" when two of them are equal, before anything is evaluated:
//! `#{a a}` and `{(f) 1 (f) 2}` never reach the compiler, and neither do
//! literals under `#_`, in a macro argument or in a losing `#?` branch. The
//! parser is the one place every such literal passes, so the check is here.
//!
//! Forms are compared as AST subtrees: two keys are duplicates when they are
//! the same form written twice. This is deliberately a subset of the value
//! equality that `datum.lower` and the direct reader apply when they build
//! the collection (`putTracked` / `addTracked`), which also catches `1` and
//! `1N`, `[1]` and `(1)`, or `:a` and `:x/a` in `#:x{}`: the parser must
//! never reject a literal those builders accept, or the direct reader would
//! return a value the AST path refuses (`test/reader_direct_test.zig`).
//! Metadata is ignored, as in `=`.
//!
//! Some forms are equal to nothing, themselves written again included
//! ("identity forms"):
//! - `#(...)`: the JVM gives each one fresh parameter gensyms. clz reads it as
//!   `(fn [%1] ...)`, which must not match a hand-written `(fn [%1] ...)`
//!   either.
//! - a syntax-quote: `x#` is a fresh gensym per read. One without `x#` does
//!   repeat on the JVM (`#{`a `a}`); here that is left to the value check.
//! - a regex (two `Pattern` objects), a NaN (as in `=`) and a tagged literal
//!   (its reader fn decides the value).
//!
//! No hash table. Each key gets a `sketch` (a word read off its first node,
//! O(1)) that equal forms share; `order` compares in full only keys whose
//! sketches tie. Up to `PAIRWISE_MAX` keys are compared pairwise, more are
//! sorted by (sketch, `order`) and compared with their neighbours. Input can
//! make every sketch tie, which only removes the shortcut: the sort is still
//! O(n log n) comparisons (the pairwise loop at most `PAIRWISE_MAX`² / 2),
//! each stopping at the first difference and so at most the size of the
//! smaller key. That is O(S log n) for a literal of S nodes whose keys all
//! share long prefixes (O(`PAIRWISE_MAX` · S) for a small one), and a key
//! nested in other literals is not rewalked once per level. The
//! sort's array is on the stack up to 128 keys and in `scratch` past that,
//! freed before returning.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;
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
/// takes from `scratch`; `par_parse` plans a chunk's slab with it.
pub fn scratchBytes(n: usize) usize {
    return if (n <= PAIRWISE_MAX) 0 else n * @sizeOf(Entry);
}
pub const SCRATCH_ALIGN = @alignOf(Entry);

/// The first key of a literal that repeats an earlier one, or null. `items`
/// are the literal's children: every `stride`-th one is a key (1 for a set,
/// 2 for a map's key/value list). O(n log n) `order` calls for n keys
/// (at most `PAIRWISE_MAX`² / 2 up to `PAIRWISE_MAX` keys), each at most the
/// smaller key's subtree; O(1) memory up to 128 keys, else `scratchBytes(n)`
/// in `scratch`.
pub fn firstDuplicate(tree: *const ast.Ast, items: []const ast.NodeId, stride: usize, scratch: Allocator) Allocator.Error!?ast.NodeId {
    const n = (items.len + stride - 1) / stride;
    if (n < 2) return null;
    if (n <= PAIRWISE_MAX) {
        var buf: [PAIRWISE_MAX]u64 = undefined;
        const sketches = buf[0..n];
        for (sketches, 0..) |*k, i| k.* = sketch(tree, items[i * stride]);
        for (sketches[1..], 1..) |later, j| {
            for (sketches[0..j], 0..) |earlier, i| {
                if (earlier == later and order(tree, items[i * stride], items[j * stride]) == .eq) return items[j * stride];
            }
        }
        return null;
    }
    var stack_buf: [STACK_SORT_BYTES / @sizeOf(Entry)]Entry = undefined;
    var on_stack: std.heap.BufferFirstAllocator = .init(std.mem.asBytes(&stack_buf), scratch);
    const a = on_stack.allocator();
    const keys = try unpoisoned.alloc(a, Entry, n);
    defer unpoisoned.free(a, Entry, keys);
    for (keys, 0..) |*k, i| k.* = @as(Entry, sketch(tree, items[i * stride])) << 32 | (i * stride);
    const Ctx = struct {
        tree: *const ast.Ast,
        items: []const ast.NodeId,

        fn lessThan(c: @This(), x: Entry, y: Entry) bool {
            if (x >> 32 != y >> 32) return x < y;
            return switch (order(c.tree, c.items[@as(u32, @truncate(x))], c.items[@as(u32, @truncate(y))])) {
                .lt => true,
                .gt => false,
                .eq => x < y,
            };
        }
    };
    std.sort.pdq(Entry, keys, Ctx{ .tree = tree, .items = items }, Ctx.lessThan);
    // Equal forms are neighbours, in source order. The later key of each
    // equal pair repeats an earlier one; the first such key in source order
    // is the one reported.
    var first: ?u32 = null;
    for (keys[0 .. n - 1], keys[1..]) |x, y| {
        if (x >> 32 != y >> 32) continue;
        const at: u32 = @truncate(y);
        if (order(tree, items[@as(u32, @truncate(x))], items[at]) != .eq) continue;
        if (first == null or at < first.?) first = at;
    }
    return if (first) |at| items[at] else null;
}

/// The form a `^m x` chain annotates.
fn target(tree: *const ast.Ast, id: ast.NodeId) ast.NodeId {
    var cur = id;
    while (tree.node(cur).tag == .meta) cur = tree.children(cur)[1];
    return cur;
}

/// True for the `(fn* [p1__N# ...] body)` list the parser builds from
/// `#(...)`: its synthesized `fn*` head carries the whole literal's span,
/// which no written list's first element can.
fn isFnLiteral(tree: *const ast.Ast, id: ast.NodeId) bool {
    const kids = tree.children(id);
    if (kids.len != 3 or tree.node(kids[0]).tag != .symbol) return false;
    const whole = tree.node(id).span;
    const head = tree.node(kids[0]).span;
    return head.start == whole.start and head.end == whole.end;
}

/// Sort class of an identity form (file comment): after every node tag.
const IDENTITY: u8 = std.math.maxInt(u8);

/// The class forms are ordered by first: the node tag, or `IDENTITY`.
fn class(tree: *const ast.Ast, id: ast.NodeId) u8 {
    const tag = tree.node(id).tag;
    const identity = switch (tag) {
        .regex, .syntax_quote, .tagged_literal => true,
        .float => std.math.isNan(tree.floatValue(id)),
        .list => isFnLiteral(tree, id),
        // `.meta`: `target` skipped it before any call.
        .nil, .boolean, .integer, .character, .string, .ratio, .big_int, .big_decimal, .symbol, .keyword, .auto_keyword, .vector, .map, .set, .quote, .unquote, .unquote_splicing, .deref, .var_quote, .meta, .namespaced_map => false,
    };
    return if (identity) IDENTITY else @backingInt(tag);
}

/// A word that equal forms share (`order` `.eq` implies equal sketches),
/// read off the form's first node: its class and a few bits of its value.
/// Unequal forms may share it too. O(1).
fn sketch(tree: *const ast.Ast, id: ast.NodeId) u64 {
    const n = target(tree, id);
    const c = class(tree, n);
    const bits: u64 = if (c == IDENTITY) n else switch (tree.node(n).tag) {
        .nil => 0,
        .boolean => @intFromBool(tree.booleanValue(n)),
        .integer => fold(@bitCast(tree.integerValue(n))),
        // 0.0 and -0.0 are the same form.
        .float => fold(@bitCast(if (tree.floatValue(n) == 0) @as(f64, 0) else tree.floatValue(n))),
        .character => tree.characterValue(n),
        .ratio => fold(@truncate(@as(u128, @bitCast(tree.ratioValue(n).numerator)) ^ tree.ratioValue(n).denominator)),
        .string => sketchBytes(tree.stringValue(n)),
        .big_int => sketchBytes(tree.bigIntValue(n)),
        .big_decimal => sketchBytes(tree.bigDecimalValue(n)),
        .symbol => sketchBytes(tree.symbolName(n)),
        .keyword, .auto_keyword => sketchBytes(tree.keywordValue(n)),
        .list, .vector, .map, .set, .quote, .unquote, .unquote_splicing, .deref, .var_quote, .namespaced_map => tree.children(n).len,
        // Identity classes and `.meta` (skipped by `target`): by node.
        .regex, .syntax_quote, .tagged_literal, .meta => n,
    };
    return @as(u64, c) << 56 | (bits & 0x00FF_FFFF_FFFF_FFFF);
}

/// 64 bits into the 56 a sketch keeps, the top byte folded into the low one.
fn fold(v: u64) u64 {
    return v ^ (v >> 56);
}

/// Length and the first and last three bytes.
fn sketchBytes(s: []const u8) u64 {
    var w: u64 = s.len & 0xFF;
    const head = s[0..@min(s.len, 3)];
    const tail = s[s.len - @min(s.len, 3) ..];
    for (head) |b| w = w << 8 | b;
    for (tail) |b| w = w << 8 | b;
    return w;
}

fn orderBytes(x: []const u8, y: []const u8) Order {
    const by_len = std.math.order(x.len, y.len);
    return if (by_len != .eq) by_len else std.mem.order(u8, x, y);
}

/// A total order on forms in which `.eq` means the same form, so that the
/// two read as equal values (file comment). Identity forms are ordered by
/// node, so each is `.eq` only to itself. O(common prefix of the subtrees).
pub fn order(tree: *const ast.Ast, a_id: ast.NodeId, b_id: ast.NodeId) Order {
    if (builtin.is_test) test_node_pairs += 1;
    const a = target(tree, a_id);
    const b = target(tree, b_id);
    const ca = class(tree, a);
    const cb = class(tree, b);
    if (ca != cb) return std.math.order(ca, cb);
    if (ca == IDENTITY) return std.math.order(a, b);
    return switch (tree.node(a).tag) {
        .nil => .eq,
        .boolean => std.math.order(@intFromBool(tree.booleanValue(a)), @intFromBool(tree.booleanValue(b))),
        .integer => std.math.order(tree.integerValue(a), tree.integerValue(b)),
        // No NaN here (an identity form); IEEE order, so 0.0 is -0.0 as in `=`.
        .float => std.math.order(tree.floatValue(a), tree.floatValue(b)),
        .character => std.math.order(tree.characterValue(a), tree.characterValue(b)),
        .ratio => blk: {
            const x = tree.ratioValue(a);
            const y = tree.ratioValue(b);
            const by_num = std.math.order(x.numerator, y.numerator);
            break :blk if (by_num != .eq) by_num else std.math.order(x.denominator, y.denominator);
        },
        .string => orderBytes(tree.stringValue(a), tree.stringValue(b)),
        .big_int => orderBytes(tree.bigIntValue(a), tree.bigIntValue(b)),
        .big_decimal => orderBytes(tree.bigDecimalValue(a), tree.bigDecimalValue(b)),
        .symbol => orderBytes(tree.symbolName(a), tree.symbolName(b)),
        .keyword, .auto_keyword => orderBytes(tree.keywordValue(a), tree.keywordValue(b)),
        .list, .vector, .map, .set, .quote, .unquote, .unquote_splicing, .deref, .var_quote, .namespaced_map => blk: {
            const xs = tree.children(a);
            const ys = tree.children(b);
            const by_len = std.math.order(xs.len, ys.len);
            if (by_len != .eq) break :blk by_len;
            for (xs, ys) |x, y| {
                const o = order(tree, x, y);
                if (o != .eq) break :blk o;
            }
            break :blk .eq;
        },
        // Identity classes and `.meta` (skipped by `target`) returned above.
        .regex, .syntax_quote, .tagged_literal, .meta => std.math.order(a, b),
    };
}
