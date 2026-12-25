//! Token tape — stage 1 of the reader (clz#456 part 2). Struct-of-arrays, one
//! entry per token in source order, terminated by exactly one `.eof`. Stage 2
//! (`parser.zig`) reads only the tape and never the lexer. Line/col are not
//! stored: they are derived from byte offsets via `newlines` (spec §2).
//! `build` is the indexed stage 1 (`tape_index.zig`, part 4); `buildScalar` is
//! the reference; neither changes what stage 2 reads. Part 5 adds a
//! bracket-pair table, also without touching stage 2; `par_tape.zig`
//! (clz#478) builds the same tape per byte range in parallel.
//! Immutable after `build`; owns its arrays, freed by `deinit`.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const lexer_mod = @import("lexer.zig");
const ast = @import("ast.zig");
const tape_index = @import("tape_index.zig");
const unpoisoned = @import("unpoisoned.zig");

pub const TokenTag = lexer_mod.TokenTag;
pub const BuildError = error{ OutOfMemory, SourceTooLarge };

/// Bytes of a token's span that precede its lexeme: `:` of a keyword, `::` of
/// an auto-keyword, `#` of a regex. Every lexeme ends at its span end.
/// Does NOT cover `.err`: an `.err` token's prefix depends on how the token
/// was reached (e.g. an unterminated `#"...` regex), not just its tag — see
/// `lexemePrefixLen`, the only place lexeme starts are derived from spans.
fn prefixLen(tag: TokenTag) u32 {
    return switch (tag) {
        .keyword => 1,
        .auto_keyword => 2,
        .regex => 1,
        else => 0,
    };
}

/// The single source of truth for where a token's lexeme starts within its
/// span `source[start..end]`. For every tag but `.err` this is `prefixLen`.
/// An `.err` token has no tag-only rule: an unterminated regex (`#"...`)
/// starts its span at the `#` (spec T1: tape stores the lexer's true token
/// start) but the lexeme itself is the `"...` that follows, exactly like a
/// terminated `.regex` token — so it gets the same 1-byte `#` prefix, but
/// only when that `#` is actually there and the token is more than the bare
/// `#` (a lone unmatched `#` is its own 1-byte `.err` with no prefix).
pub fn lexemePrefixLen(tag: TokenTag, source: []const u8, start: u32, end: u32) u32 {
    if (tag == .err) {
        return if (end - start > 1 and source[start] == '#') 1 else 0;
    }
    return prefixLen(tag);
}

pub const LineCol = struct { line: u32, col: u32 };

/// Forward cursor over `newlines`. Offsets must be queried in non-decreasing
/// order (tokens are; spec T2), making a whole parse O(tokens + lines). The
/// common query (no newline crossed since the last one) is one compare.
pub const LineCursor = struct {
    /// Newlines at offsets < the last query.
    k: u32 = 0,
    /// `newlines[k-1]`, or maxInt when k == 0, so `col = x -% base` either way.
    base: u32 = std.math.maxInt(u32),
    /// Lower bound on `newlines[k]` (maxInt past the last newline); 0 until the
    /// first seek. A query `x` needs a seek only when `next < x`.
    next: u32 = 0,
    /// Last query, for the ordering check in safe builds only.
    last: u32 = 0,

    pub inline fn lineCol(self: *LineCursor, newlines: []const u32, x: u32) LineCol {
        if (std.debug.runtime_safety) {
            std.debug.assert(x >= self.last);
            self.last = x;
        }
        if (self.next < x) self.seek(newlines, x);
        return .{ .line = self.k + 1, .col = x -% self.base };
    }

    /// A cursor as if every offset < `x` had already been queried. O(log lines).
    pub fn at(newlines: []const u32, x: u32) LineCursor {
        const k: u32 = @intCast(std.sort.lowerBound(u32, newlines, x, orderU32));
        return .{
            .k = k,
            .base = if (k > 0) newlines[k - 1] else std.math.maxInt(u32),
            .next = if (k < newlines.len) newlines[k] else std.math.maxInt(u32),
            .last = x,
        };
    }

    fn orderU32(a: u32, b: u32) std.math.Order {
        return std.math.order(a, b);
    }

    fn seek(self: *LineCursor, newlines: []const u32, x: u32) void {
        @branchHint(.unlikely);
        while (self.k < newlines.len and newlines[self.k] < x) {
            self.base = newlines[self.k];
            self.k += 1;
        }
        self.next = if (self.k < newlines.len) newlines[self.k] else std.math.maxInt(u32);
    }
};

pub const Tape = struct {
    tags: []const TokenTag,
    starts: []const u32,
    ends: []const u32,
    newlines: []const u32,
    source: []const u8,

    /// The tape builder used by the reader: the indexed stage 1
    /// (`tape_index.zig`), exactly equal to `buildScalar`. Single-allocator
    /// convenience for `buildScratch`, for callers whose whole allocation
    /// dies with the call. O(n) time; O(tokens + lines) space.
    pub fn build(allocator: Allocator, source: []const u8) BuildError!Tape {
        return buildScratch(allocator, allocator, source);
    }

    /// `build` with the tape in `allocator` and transient state in `scratch`
    /// (ADR 0002). The columns are allocated once, at their final size, so an
    /// arena keeps nothing but the tape (clz#567); `scratch` is used only by
    /// sources past `tape_index.STACK_LARGE` blocks (128 KiB). O(n) time;
    /// O(tokens + lines) space in `allocator`.
    pub fn buildScratch(allocator: Allocator, scratch: Allocator, source: []const u8) BuildError!Tape {
        // Classifier picked once per build (CPUID cached), never per block.
        return switch (tape_index.pick()) {
            inline else => |c| tape_index.buildScratch(tape_index.Picked(c), allocator, scratch, source),
        };
    }

    /// Reference build: `Lexer.next()` per token plus a vector newline scan.
    /// The differential reference for `build` and the bench baseline
    /// (`tape_scalar`). O(n) time; O(tokens + lines) space.
    pub fn buildScalar(allocator: Allocator, source: []const u8) BuildError!Tape {
        // `>=`, not `>`: token count is at most `source.len + 1` (one token
        // per byte, plus the trailing `.eof`), and that sum must itself fit
        // in a u32 (see `Tape.len`). `source.len == maxInt(u32)` would push
        // the count to `maxInt(u32) + 1`, overflowing — so it's rejected too.
        if (source.len >= std.math.maxInt(u32)) return error.SourceTooLarge;
        // One token per two bytes covers real code without a regrow; `finish`
        // shrinks to fit.
        var toks: TokenBuf = try .init(allocator, source.len / 2 + 2);
        errdefer toks.deinit(allocator);

        var lx = lexer_mod.Lexer.init(source);
        while (true) {
            const tok = lx.next();
            if (toks.len == toks.tags.len) try toks.grow(allocator);
            toks.tags[toks.len] = tok.tag;
            toks.starts[toks.len] = lx.tok_start;
            toks.ends[toks.len] = lx.pos;
            toks.len += 1;
            if (tok.tag == .eof) break;
        }

        const newlines = try scanNewlines(allocator, source);
        errdefer allocator.free(newlines);

        return toks.finish(allocator, newlines, source);
    }

    /// Unpoisoned (`unpoisoned.free`): a safe-mode memset here was most of
    /// the reader's free time (clz#489).
    pub fn deinit(self: *Tape, allocator: Allocator) void {
        // Reverse allocation order: an arena reclaims a just-built tape.
        unpoisoned.free(allocator, u32, self.newlines);
        unpoisoned.free(allocator, u32, self.ends);
        unpoisoned.free(allocator, u32, self.starts);
        unpoisoned.free(allocator, TokenTag, self.tags);
        self.* = undefined;
    }

    /// `tags.len` (token count) is always `<= maxInt(u32)`: `build`'s
    /// `SourceTooLarge` guard caps `source.len` so that `len(source) + 1`
    /// (the worst case, one token per byte plus the trailing `.eof`) fits.
    pub fn len(self: Tape) u32 {
        return @intCast(self.tags.len);
    }

    pub fn lexeme(self: Tape, i: u32) []const u8 {
        const start = self.starts[i];
        const end = self.ends[i];
        return self.source[start + lexemePrefixLen(self.tags[i], self.source, start, end) .. end];
    }

    /// Whether token `i` is a `##` before its form: tagged `.float` as a
    /// whole `##Inf` is, but a prefix.
    pub fn isSymbolicPrefix(self: Tape, i: u32) bool {
        return self.tags[i] == .float and lexer_mod.isSymbolicPrefix(self.source[self.starts[i]..self.ends[i]]);
    }

    /// Full AST span of token `i`. Calls must be in non-decreasing `i` order
    /// per cursor (see `LineCursor`).
    pub fn span(self: Tape, i: u32, cur: *LineCursor) ast.Span {
        const s = cur.lineCol(self.newlines, self.starts[i]);
        const e = cur.lineCol(self.newlines, self.ends[i]);
        return .{ .start = self.starts[i], .end = self.ends[i], .start_line = s.line, .start_col = s.col, .end_line = e.line, .end_col = e.col };
    }
};

/// Offsets of every '\n' in `source`, ascending. 64 bytes per step: one
/// vector compare yields a bitmask whose set bits are the newlines.
/// O(n) time; O(lines) space.
fn scanNewlines(allocator: Allocator, source: []const u8) Allocator.Error![]u32 {
    comptime if (builtin.target.cpu.arch.endian() != .little) {
        @compileError("scanNewlines: @bitCast(@Vector(N,bool)) assumes lane 0 = LSB (little-endian)");
    };
    const BLOCK = 64;
    var out: std.ArrayListUnmanaged(u32) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, source.len / 32 + BLOCK);
    var base: usize = 0;
    while (base + BLOCK <= source.len) : (base += BLOCK) {
        const block: @Vector(BLOCK, u8) = source[base..][0..BLOCK].*;
        // lane 0 = LSB (little-endian; asserted above), so bit i == byte i.
        var mask: u64 = @bitCast(block == @as(@Vector(BLOCK, u8), @splat('\n')));
        if (mask == 0) continue;
        try out.ensureUnusedCapacity(allocator, BLOCK);
        while (mask != 0) : (mask &= mask - 1) {
            out.appendAssumeCapacity(@intCast(base + @ctz(mask)));
        }
    }
    try out.ensureUnusedCapacity(allocator, BLOCK);
    for (source[base..], base..) |c, i| {
        if (c == '\n') out.appendAssumeCapacity(@intCast(i));
    }
    return out.toOwnedSlice(allocator);
}

/// Makes room in an arena for a tape of `nt` tokens and `nn` newlines before
/// its columns are allocated. `std.heap.ArenaAllocator` sizes a new node at
/// 1.5x (the node before it + the request), so the four columns asked for
/// one by one from a fresh arena end in three nodes of 2.4x their bytes
/// (clz#567). One request of 2/3 of the tape, freed at once, leaves a node
/// the size of the whole tape instead, and the columns then fill it. Any
/// other allocator sees a paired alloc and free. Not used by `par_tape`:
/// there one node cost `read.tape` 4-6% (workers first-touch its pages
/// together). O(1).
pub fn presize(allocator: Allocator, nt: usize, nn: usize) Allocator.Error!void {
    // Columns as `TokenBuf.init` and the newline alloc lay them out, plus the
    // padding between the byte column and the first u32 one.
    const total = nt * (@sizeOf(TokenTag) + 2 * @sizeOf(u32)) + nn * @sizeOf(u32) + @alignOf(u32);
    const room = try unpoisoned.alloc(allocator, u32, (total / 3 * 2 + @sizeOf(u32) - 1) / @sizeOf(u32) + 1);
    unpoisoned.free(allocator, u32, room);
}

/// Stage-1 token columns written by index (`buildScalar`, `tape_index.build`,
/// `par_tape`). Arrays grow in lockstep; `finish` shrinks them to `len` (an
/// in-place remap on an arena) and hands ownership to the `Tape`.
pub const TokenBuf = struct {
    tags: []TokenTag,
    starts: []u32,
    ends: []u32,
    len: usize = 0,

    /// Columns of `cap` entries, unpoisoned (written before read).
    pub fn init(allocator: Allocator, cap: usize) Allocator.Error!TokenBuf {
        const tags = try unpoisoned.alloc(allocator, TokenTag, cap);
        errdefer unpoisoned.free(allocator, TokenTag, tags);
        const starts = try unpoisoned.alloc(allocator, u32, cap);
        errdefer unpoisoned.free(allocator, u32, starts);
        const ends = try unpoisoned.alloc(allocator, u32, cap);
        return .{ .tags = tags, .starts = starts, .ends = ends };
    }

    pub fn deinit(self: *TokenBuf, allocator: Allocator) void {
        unpoisoned.free(allocator, u32, self.ends);
        unpoisoned.free(allocator, u32, self.starts);
        unpoisoned.free(allocator, TokenTag, self.tags);
    }

    pub fn grow(self: *TokenBuf, allocator: Allocator) Allocator.Error!void {
        const cap = self.tags.len * 2;
        self.tags = try allocator.realloc(self.tags, cap);
        self.starts = try allocator.realloc(self.starts, cap);
        self.ends = try allocator.realloc(self.ends, cap);
    }

    /// Shrinks to `len` and moves ownership into the `Tape`. On error the
    /// buffer stays valid for `deinit`.
    pub fn finish(self: *TokenBuf, allocator: Allocator, newlines: []const u32, source: []const u8) Allocator.Error!Tape {
        const n = self.len;
        self.tags = try allocator.realloc(self.tags, n);
        self.starts = try allocator.realloc(self.starts, n);
        self.ends = try allocator.realloc(self.ends, n);
        return .{ .tags = self.tags, .starts = self.starts, .ends = self.ends, .newlines = newlines, .source = source };
    }
};
