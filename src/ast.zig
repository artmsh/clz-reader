const std = @import("std");
const Allocator = std.mem.Allocator;
const unpoisoned = @import("unpoisoned.zig");

pub const NodeId = u32;
pub const no_payload: u32 = std.math.maxInt(u32);

pub const Span = struct {
    start: u32,
    end: u32,
    start_line: u32,
    start_col: u32,
    end_line: u32,
    end_col: u32,
};

pub const NodeTag = enum {
    nil,
    boolean,
    integer,
    float,
    character,
    string,
    regex,
    ratio,
    big_int,
    big_decimal,
    symbol,
    keyword,
    auto_keyword,
    list,
    vector,
    map,
    set,
    quote,
    syntax_quote,
    unquote,
    unquote_splicing,
    deref,
    var_quote,
    meta,
    // Tagged literal `#<tag> <form>`: two children [tag_symbol, value] via
    // appendChildren (reuses the symbols side-table; no new payload table).
    tagged_literal,
    // Namespaced map `#:ns{...}`/`#::{...}`/`#::alias{...}`: two children
    // [spec_symbol, map] where spec_symbol holds the lexeme minus '#' (":ns",
    // "::", "::alias") and map is a normal .map node. Keys are qualified at
    // lowering (`datum.lower`'s resolver, or the compiler), which has ns context.
    namespaced_map,
};

/// Which side table a node's `payload` indexes into (`none`: no payload).
pub const PayloadTable = enum(u8) {
    integers,
    floats,
    characters,
    booleans,
    strings,
    regexes,
    ratios,
    big_ints,
    big_decimals,
    symbols,
    keywords,
    ranges,
    none,
};

const payload_table_lut: [std.enums.values(NodeTag).len]PayloadTable = blk: {
    var lut: [std.enums.values(NodeTag).len]PayloadTable = undefined;
    for (std.enums.values(NodeTag)) |tag| {
        // No `else`: a new NodeTag must fail to compile until classified.
        lut[@backingInt(tag)] = switch (tag) {
            .nil => .none,
            .boolean => .booleans,
            .integer => .integers,
            .float => .floats,
            .character => .characters,
            .string => .strings,
            .regex => .regexes,
            .ratio => .ratios,
            .big_int => .big_ints,
            .big_decimal => .big_decimals,
            .symbol => .symbols,
            .keyword, .auto_keyword => .keywords,
            .list, .vector, .map, .set, .quote, .syntax_quote, .unquote, .unquote_splicing, .deref, .var_quote, .meta, .tagged_literal, .namespaced_map => .ranges,
        };
    }
    break :blk lut;
};

/// The payload table a node of `tag` indexes with its `payload` field
/// (`.none` for tags without one). O(1) comptime lookup.
pub fn payloadTable(tag: NodeTag) PayloadTable {
    return payload_table_lut[@backingInt(tag)];
}

pub const Node = struct {
    tag: NodeTag,
    span: Span,
    payload: u32 = no_payload,
};

/// An exact `n/d`. The reader produces it reduced, with `denominator` > 1
/// (a literal that reduces to an integer reads as one).
pub const Ratio = struct {
    numerator: i128,
    denominator: u128,
};

const ChildRange = struct {
    start: u32,
    len: u32,
};

pub const Ast = struct {
    allocator: Allocator,
    nodes: std.ArrayListUnmanaged(Node) = .empty,
    root_ids: std.ArrayListUnmanaged(NodeId) = .empty,
    integers: std.ArrayListUnmanaged(i64) = .empty,
    floats: std.ArrayListUnmanaged(f64) = .empty,
    characters: std.ArrayListUnmanaged(u21) = .empty,
    booleans: std.ArrayListUnmanaged(bool) = .empty,
    strings: std.ArrayListUnmanaged([]const u8) = .empty,
    regexes: std.ArrayListUnmanaged([]const u8) = .empty,
    ratios: std.ArrayListUnmanaged(Ratio) = .empty,
    big_ints: std.ArrayListUnmanaged([]const u8) = .empty,
    big_decimals: std.ArrayListUnmanaged([]const u8) = .empty,
    symbols: std.ArrayListUnmanaged([]const u8) = .empty,
    keywords: std.ArrayListUnmanaged([]const u8) = .empty,
    ranges: std.ArrayListUnmanaged(ChildRange) = .empty,
    child_ids: std.ArrayListUnmanaged(NodeId) = .empty,
    /// Slices this AST allocated and frees on `deinit`. The atom tables above
    /// are views: an entry may instead alias the parser's source or a static
    /// string (see `parser.Options.borrow_source`).
    owned: std.ArrayListUnmanaged([]const u8) = .empty,

    pub fn init(allocator: Allocator) Ast {
        return .{ .allocator = allocator };
    }

    /// Frees the side tables and every `owned` slice, unpoisoned: `owned`
    /// holds a parallel parse's whole slab, and a safe-mode memset on free
    /// faulted in every page of it (clz#489).
    pub fn deinit(self: *Ast) void {
        const a = self.allocator;
        for (self.owned.items) |value| unpoisoned.free(a, u8, value);
        unpoisoned.deinitList(a, []const u8, &self.owned);
        unpoisoned.deinitList(a, Node, &self.nodes);
        unpoisoned.deinitList(a, NodeId, &self.root_ids);
        unpoisoned.deinitList(a, i64, &self.integers);
        unpoisoned.deinitList(a, f64, &self.floats);
        unpoisoned.deinitList(a, u21, &self.characters);
        unpoisoned.deinitList(a, bool, &self.booleans);
        unpoisoned.deinitList(a, []const u8, &self.strings);
        unpoisoned.deinitList(a, []const u8, &self.regexes);
        unpoisoned.deinitList(a, Ratio, &self.ratios);
        unpoisoned.deinitList(a, []const u8, &self.big_ints);
        unpoisoned.deinitList(a, []const u8, &self.big_decimals);
        unpoisoned.deinitList(a, []const u8, &self.symbols);
        unpoisoned.deinitList(a, []const u8, &self.keywords);
        unpoisoned.deinitList(a, ChildRange, &self.ranges);
        unpoisoned.deinitList(a, NodeId, &self.child_ids);
        self.* = init(a);
    }

    /// Takes ownership of `slice` (allocated with this AST's allocator); on
    /// error the caller still owns it.
    pub fn own(self: *Ast, slice: []const u8) Allocator.Error!void {
        try self.owned.append(self.allocator, slice);
    }

    pub fn roots(self: *const Ast) []const NodeId {
        return self.root_ids.items;
    }

    pub fn appendRoot(self: *Ast, id: NodeId) Allocator.Error!void {
        try self.root_ids.append(self.allocator, id);
    }

    pub fn node(self: *const Ast, id: NodeId) Node {
        return self.nodes.items[@intCast(id)];
    }

    pub fn integerValue(self: *const Ast, id: NodeId) i64 {
        const n = self.node(id);
        std.debug.assert(n.tag == .integer);
        return self.integers.items[n.payload];
    }

    pub fn floatValue(self: *const Ast, id: NodeId) f64 {
        const n = self.node(id);
        std.debug.assert(n.tag == .float);
        return self.floats.items[n.payload];
    }

    pub fn characterValue(self: *const Ast, id: NodeId) u21 {
        const n = self.node(id);
        std.debug.assert(n.tag == .character);
        return self.characters.items[n.payload];
    }

    pub fn booleanValue(self: *const Ast, id: NodeId) bool {
        const n = self.node(id);
        std.debug.assert(n.tag == .boolean);
        return self.booleans.items[n.payload];
    }

    pub fn stringValue(self: *const Ast, id: NodeId) []const u8 {
        const n = self.node(id);
        std.debug.assert(n.tag == .string);
        return self.strings.items[n.payload];
    }

    pub fn regexValue(self: *const Ast, id: NodeId) []const u8 {
        const n = self.node(id);
        std.debug.assert(n.tag == .regex);
        return self.regexes.items[n.payload];
    }

    pub fn ratioValue(self: *const Ast, id: NodeId) Ratio {
        const n = self.node(id);
        std.debug.assert(n.tag == .ratio);
        return self.ratios.items[n.payload];
    }

    pub fn bigIntValue(self: *const Ast, id: NodeId) []const u8 {
        const n = self.node(id);
        std.debug.assert(n.tag == .big_int);
        return self.big_ints.items[n.payload];
    }

    pub fn bigDecimalValue(self: *const Ast, id: NodeId) []const u8 {
        const n = self.node(id);
        std.debug.assert(n.tag == .big_decimal);
        return self.big_decimals.items[n.payload];
    }

    pub fn symbolName(self: *const Ast, id: NodeId) []const u8 {
        const n = self.node(id);
        std.debug.assert(n.tag == .symbol);
        return self.symbols.items[n.payload];
    }

    pub fn keywordValue(self: *const Ast, id: NodeId) []const u8 {
        const n = self.node(id);
        std.debug.assert(n.tag == .keyword or n.tag == .auto_keyword);
        return self.keywords.items[n.payload];
    }

    pub fn children(self: *const Ast, id: NodeId) []const NodeId {
        const n = self.node(id);
        const range = self.ranges.items[n.payload];
        const start: usize = @intCast(range.start);
        const end = start + @as(usize, @intCast(range.len));
        return self.child_ids.items[start..end];
    }

    /// A node with the node it is a child of and that node's parent.
    pub const Place = struct { id: NodeId, parent: ?NodeId = null, grand: ?NodeId = null };

    /// The outermost node at or under `root` whose span starts at source
    /// byte `start`; null when none does (the byte is in a form the parser
    /// dropped, or inside a token). O(depth × children per node).
    pub fn nodeStartingAt(self: *const Ast, root: NodeId, start: u32) ?Place {
        var at: Place = .{ .id = root };
        while (true) {
            const n = self.node(at.id);
            if (n.span.start == start) return at;
            if (payloadTable(n.tag) != .ranges) return null;
            // From the last child: `fn*` and the parameters of a `#()` have
            // the span of the literal, as the body after them does, and only
            // the body has forms of the source. No other siblings overlap.
            var kids = std.mem.reverseIterator(self.children(at.id));
            const inside = while (kids.next()) |kid| {
                const span = self.node(kid).span;
                if (span.start <= start and start < span.end) break kid;
            } else return null;
            // Through a copy: the literal is written to `at` field by field.
            const outer = at;
            at = .{ .id = inside, .parent = outer.id, .grand = outer.parent };
        }
    }

    pub fn appendNil(self: *Ast, span: Span) Allocator.Error!NodeId {
        return self.appendNode(.{ .tag = .nil, .span = span });
    }

    pub fn appendBoolean(self: *Ast, value: bool, span: Span) Allocator.Error!NodeId {
        const payload: u32 = @intCast(self.booleans.items.len);
        try self.booleans.append(self.allocator, value);
        return self.appendNode(.{ .tag = .boolean, .span = span, .payload = payload });
    }

    pub fn appendInteger(self: *Ast, value: i64, span: Span) Allocator.Error!NodeId {
        const payload: u32 = @intCast(self.integers.items.len);
        try self.integers.append(self.allocator, value);
        return self.appendNode(.{ .tag = .integer, .span = span, .payload = payload });
    }

    pub fn appendFloat(self: *Ast, value: f64, span: Span) Allocator.Error!NodeId {
        const payload: u32 = @intCast(self.floats.items.len);
        try self.floats.append(self.allocator, value);
        return self.appendNode(.{ .tag = .float, .span = span, .payload = payload });
    }

    pub fn appendCharacter(self: *Ast, value: u21, span: Span) Allocator.Error!NodeId {
        const payload: u32 = @intCast(self.characters.items.len);
        try self.characters.append(self.allocator, value);
        return self.appendNode(.{ .tag = .character, .span = span, .payload = payload });
    }

    pub fn appendString(self: *Ast, value: []const u8, span: Span) Allocator.Error!NodeId {
        const payload: u32 = @intCast(self.strings.items.len);
        try self.strings.append(self.allocator, value);
        return self.appendNode(.{ .tag = .string, .span = span, .payload = payload });
    }

    pub fn appendRegex(self: *Ast, value: []const u8, span: Span) Allocator.Error!NodeId {
        const payload: u32 = @intCast(self.regexes.items.len);
        try self.regexes.append(self.allocator, value);
        return self.appendNode(.{ .tag = .regex, .span = span, .payload = payload });
    }

    pub fn appendRatio(self: *Ast, value: Ratio, span: Span) Allocator.Error!NodeId {
        const payload: u32 = @intCast(self.ratios.items.len);
        try self.ratios.append(self.allocator, value);
        return self.appendNode(.{ .tag = .ratio, .span = span, .payload = payload });
    }

    pub fn appendBigInt(self: *Ast, value: []const u8, span: Span) Allocator.Error!NodeId {
        const payload: u32 = @intCast(self.big_ints.items.len);
        try self.big_ints.append(self.allocator, value);
        return self.appendNode(.{ .tag = .big_int, .span = span, .payload = payload });
    }

    pub fn appendBigDecimal(self: *Ast, value: []const u8, span: Span) Allocator.Error!NodeId {
        const payload: u32 = @intCast(self.big_decimals.items.len);
        try self.big_decimals.append(self.allocator, value);
        return self.appendNode(.{ .tag = .big_decimal, .span = span, .payload = payload });
    }

    pub fn appendSymbol(self: *Ast, name: []const u8, span: Span) Allocator.Error!NodeId {
        const payload: u32 = @intCast(self.symbols.items.len);
        try self.symbols.append(self.allocator, name);
        return self.appendNode(.{ .tag = .symbol, .span = span, .payload = payload });
    }

    pub fn appendKeyword(self: *Ast, value: []const u8, span: Span) Allocator.Error!NodeId {
        const payload: u32 = @intCast(self.keywords.items.len);
        try self.keywords.append(self.allocator, value);
        return self.appendNode(.{ .tag = .keyword, .span = span, .payload = payload });
    }

    pub fn appendAutoKeyword(self: *Ast, value: []const u8, span: Span) Allocator.Error!NodeId {
        const payload: u32 = @intCast(self.keywords.items.len);
        try self.keywords.append(self.allocator, value);
        return self.appendNode(.{ .tag = .auto_keyword, .span = span, .payload = payload });
    }

    pub fn appendChildren(self: *Ast, tag: NodeTag, child_ids_slice: []const NodeId, span: Span) Allocator.Error!NodeId {
        try self.child_ids.ensureUnusedCapacity(self.allocator, child_ids_slice.len);
        try self.ranges.ensureUnusedCapacity(self.allocator, 1);
        try self.nodes.ensureUnusedCapacity(self.allocator, 1);

        const child_start: u32 = @intCast(self.child_ids.items.len);
        self.child_ids.appendSliceAssumeCapacity(child_ids_slice);
        const payload: u32 = @intCast(self.ranges.items.len);
        self.ranges.appendAssumeCapacity(.{
            .start = child_start,
            .len = @intCast(self.child_ids.items.len - @as(usize, @intCast(child_start))),
        });
        return self.appendNodeAssumeCapacity(.{ .tag = tag, .span = span, .payload = payload });
    }

    fn appendNode(self: *Ast, n: Node) Allocator.Error!NodeId {
        const id: NodeId = @intCast(self.nodes.items.len);
        try self.nodes.append(self.allocator, n);
        return id;
    }

    fn appendNodeAssumeCapacity(self: *Ast, n: Node) NodeId {
        const id: NodeId = @intCast(self.nodes.items.len);
        self.nodes.appendAssumeCapacity(n);
        return id;
    }
};

pub const NodePool = Ast;
