//! Top-level chunker (clz#456 part 5, spec §1): cuts a token tape into ranges
//! of whole top-level forms so each can be parsed independently.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tape_mod = @import("tape.zig");
const Tape = tape_mod.Tape;

/// Half-open token range [lo, hi) of whole top-level forms.
pub const Range = struct {
    lo: u32,
    hi: u32,
    /// Top-level items the chunker counted (roots reservation hint).
    items: u32,
};

const PrefixKind = enum(u8) { form, discard, cond };
const Prefix = struct { rem: u8, kind: PrefixKind };

/// Cut points are depth-0 tape indices with no pending prefix. Cuts at the
/// first such point at or after each `target`-token stride. `#?` completing as
/// a prefix's child is assumed to produce nothing (conservative: the parent
/// keeps waiting), so a mis-modelled case can only suppress a split; a wrong
/// split would still be caught by `parseRangeAst`'s `pos == hi` check.
///
/// `pairs` must be a balanced pair table for `t`. Ranges tile [0, eof)
/// contiguously; at most `n_chunks` (>= 1) are returned, each at least
/// `min_chunk` tokens except possibly the last. Caller frees the slice.
/// O(depth-0 items) time (pairs skip whole forms); O(n_chunks + prefix depth) space.
pub fn split(allocator: Allocator, t: Tape, pairs: []const u32, n_chunks_req: u32, min_chunk: u32) Allocator.Error![]Range {
    const eof: u32 = t.len() - 1;
    const n_chunks = @max(1, @min(n_chunks_req, eof));
    const target = @max(min_chunk, eof / n_chunks);
    var out: std.ArrayListUnmanaged(Range) = .empty;
    errdefer out.deinit(allocator);
    // n_chunks <= eof already; the +1 covers the final range.
    try out.ensureTotalCapacity(allocator, @as(usize, n_chunks) + 1);
    var stack: std.ArrayListUnmanaged(Prefix) = .empty;
    defer stack.deinit(allocator);
    const tags = t.tags;
    var i: u32 = 0;
    var lo: u32 = 0;
    var items: u32 = 0;
    while (i < eof) {
        const tag = tags[i];
        var completes = false;
        switch (tag) {
            .lparen, .hash_fn, .lbracket, .lbrace, .hash_set => {
                i = pairs[i] + 1;
                completes = true;
            },
            .meta => {
                try stack.append(allocator, .{ .rem = 2, .kind = .form });
                i += 1;
            },
            .quote, .backtick, .unquote, .splice_unquote, .deref, .var_quote, .tagged_literal, .namespaced_map => {
                try stack.append(allocator, .{ .rem = 1, .kind = .form });
                i += 1;
            },
            .hash_cond, .hash_cond_splice => {
                try stack.append(allocator, .{ .rem = 1, .kind = .cond });
                i += 1;
            },
            .hash_discard => {
                try stack.append(allocator, .{ .rem = 1, .kind = .discard });
                i += 1;
            },
            .float => {
                completes = !t.isSymbolicPrefix(i);
                if (!completes) try stack.append(allocator, .{ .rem = 1, .kind = .form });
                i += 1;
            },
            else => {
                i += 1;
                completes = true;
            },
        }
        if (completes) {
            while (stack.items.len > 0) {
                const top = &stack.items[stack.items.len - 1];
                top.rem -= 1;
                if (top.rem > 0) break;
                const kind = top.kind;
                stack.items.len -= 1;
                if (kind != .form) break; // discard: nothing; cond: assume nothing
            }
            if (stack.items.len == 0) items += 1;
        }
        if (stack.items.len == 0 and i - lo >= target and i < eof and out.items.len + 1 < n_chunks) {
            try out.append(allocator, .{ .lo = lo, .hi = i, .items = items });
            lo = i;
            items = 0;
        }
    }
    try out.append(allocator, .{ .lo = lo, .hi = eof, .items = items });
    return out.toOwnedSlice(allocator);
}
