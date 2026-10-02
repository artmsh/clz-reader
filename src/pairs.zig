//! Bracket-pair table over a token tape (clz#456 part 5, spec §1). `pairs[i]`
//! is the tape index of the closer matching opener token i. Built either by
//! one sequential stack pass (`build`) or by local matching over equal token
//! ranges plus a serial stitch of the per-range leftovers (`buildRanges`).
//! The chunker (`chunker.zig`) uses the table to skip over whole forms.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tape_mod = @import("tape.zig");
const wp = @import("work_pool.zig");
const unpoisoned = @import("unpoisoned.zig");
const Tape = tape_mod.Tape;
const TokenTag = tape_mod.TokenTag;
const WorkPool = wp.WorkPool;

/// Bracket-pair table over a token tape. `pairs[i]` = tape index of the closer
/// matching opener token i (`(` `[` `{` `#{` `#(`); unspecified for non-openers
/// and for every opener when `balanced` is false. Owns `pairs`.
pub const PairTable = struct {
    pairs: []u32,
    balanced: bool,
    has_err: bool, // tape contains an `.err` token

    /// O(1).
    pub fn deinit(self: *PairTable, allocator: Allocator) void {
        unpoisoned.free(allocator, u32, self.pairs);
        self.* = undefined;
    }
};

/// The closer tag matching opener `tag`; null for a non-opener.
pub inline fn closerFor(tag: TokenTag) ?TokenTag {
    return switch (tag) {
        .lparen, .hash_fn => .rparen,
        .lbracket => .rbracket,
        .lbrace, .hash_set => .rbrace,
        else => null,
    };
}

/// Sequential stack. O(tokens) time and space.
pub fn build(allocator: Allocator, t: Tape) Allocator.Error!PairTable {
    const n = t.len();
    const pairs = try unpoisoned.alloc(allocator, u32, n);
    errdefer unpoisoned.free(allocator, u32, pairs);
    const stack = try unpoisoned.alloc(allocator, u32, n);
    defer unpoisoned.free(allocator, u32, stack);
    var sp: u32 = 0;
    var has_err = false;
    var balanced = true;
    const tags = t.tags;
    for (tags, 0..) |tag, idx| {
        const i: u32 = @intCast(idx);
        switch (tag) {
            .lparen, .hash_fn, .lbracket, .lbrace, .hash_set => {
                stack[sp] = i;
                sp += 1;
            },
            .rparen, .rbracket, .rbrace => {
                if (balanced) {
                    if (sp == 0 or closerFor(tags[stack[sp - 1]]).? != tag) {
                        balanced = false;
                    } else {
                        sp -= 1;
                        pairs[stack[sp]] = i;
                    }
                }
            },
            .err => has_err = true,
            else => {},
        }
    }
    if (sp != 0) balanced = false;
    return .{ .pairs = pairs, .balanced = balanced, .has_err = has_err };
}

const PairRange = struct {
    lo: u32,
    hi: u32,
    /// Local unmatched openers (bottom..top) and closers (in order); both
    /// slices into per-range scratch.
    open: []u32 = &.{},
    unc: []u32 = &.{},
    bad: bool = false,
    has_err: bool = false,
};

const PairJob = struct {
    tags: []const TokenTag,
    pairs: []u32,
    ranges: []PairRange,
    scratch: []u32, // 2 * tokens, ranges carve [2*lo, 2*hi)
};

const N_TAGS = std.enums.values(TokenTag).len;

const tag_class: [N_TAGS]u8 = blk: {
    var lut: [N_TAGS]u8 = @splat(0);
    for (std.enums.values(TokenTag)) |tg| lut[@intFromEnum(tg)] = switch (tg) {
        .lparen, .hash_fn, .lbracket, .lbrace, .hash_set => 1,
        .rparen, .rbracket, .rbrace => 2,
        .err => 4,
        else => 0,
    };
    break :blk lut;
};

/// Expected closer tag for an opener (as u8), 0xFF otherwise.
const expect_closer: [N_TAGS]u8 = blk: {
    var lut: [N_TAGS]u8 = @splat(0xFF);
    for (std.enums.values(TokenTag)) |tg| {
        if (closerFor(tg)) |c| lut[@intFromEnum(tg)] = @intFromEnum(c);
    }
    break :blk lut;
};

/// Local matching of one range; writes `pairs[opener]` for locally matched
/// pairs only. O(range tokens).
fn pairRange(job: *PairJob, ri: u32) void {
    const r = &job.ranges[ri];
    const stack = job.scratch[2 * r.lo ..][0 .. r.hi - r.lo];
    const unc = job.scratch[2 * r.lo + (r.hi - r.lo) ..][0 .. r.hi - r.lo];
    const tags = job.tags;
    const pairs = job.pairs;
    var sp: u32 = 0;
    var nu: u32 = 0;
    var bad = false;
    var cls_or: u8 = 0;
    var i = r.lo;
    while (i < r.hi) : (i += 1) {
        const tag = tags[i];
        const cl = tag_class[@intFromEnum(tag)];
        cls_or |= cl;
        if (cl == 1) {
            stack[sp] = i;
            sp += 1;
        } else if (cl == 2) {
            if (sp == 0) {
                unc[nu] = i;
                nu += 1;
            } else {
                sp -= 1;
                const top = stack[sp];
                bad = bad or expect_closer[@intFromEnum(tags[top])] != @intFromEnum(tag);
                pairs[top] = i;
            }
        }
    }
    r.open = stack[0..sp];
    r.unc = unc[0..nu];
    r.bad = bad;
    r.has_err = cls_or & 4 != 0;
}

/// Serial stitch of the per-range leftovers. Returns balanced.
/// O(tokens) worst case, O(ranges + leftovers) typically.
fn stitch(allocator: Allocator, tags: []const TokenTag, pairs: []u32, ranges: []const PairRange) Allocator.Error!bool {
    var st: std.ArrayListUnmanaged(u32) = .empty;
    defer st.deinit(allocator);
    for (ranges) |r| {
        if (r.bad) return false;
        for (r.unc) |c| {
            const top = st.pop() orelse return false;
            if (expect_closer[@intFromEnum(tags[top])] != @intFromEnum(tags[c])) return false;
            pairs[top] = c;
        }
        try st.appendSlice(allocator, r.open);
    }
    return st.items.len == 0;
}

/// Local match over `n_ranges` equal ranges (on `pool`, if non-null and held
/// by the caller) + serial stitch. Same result as `build`.
/// O(tokens / P + leftovers) time with P pool threads, O(tokens) space
/// (pairs + 2 x tokens scratch). `n_ranges` is clamped to
/// [1, min(tokens, 0xFFFF)] (0xFFFF: the pool's per-run item limit).
pub fn buildRanges(allocator: Allocator, t: Tape, n_ranges: u32, pool: ?*WorkPool) Allocator.Error!PairTable {
    const n = t.len();
    const nr: u32 = @max(1, @min(n_ranges, n, 0xFFFF));
    const pairs = try unpoisoned.alloc(allocator, u32, n);
    errdefer unpoisoned.free(allocator, u32, pairs);
    const ranges = try allocator.alloc(PairRange, nr);
    defer allocator.free(ranges);
    const scratch = try unpoisoned.alloc(allocator, u32, 2 * @as(usize, n));
    defer unpoisoned.free(allocator, u32, scratch);
    for (ranges, 0..) |*r, ri| r.* = .{
        .lo = @intCast(ri * @as(u64, n) / nr),
        .hi = @intCast((ri + 1) * @as(u64, n) / nr),
    };
    var job: PairJob = .{ .tags = t.tags, .pairs = pairs, .ranges = ranges, .scratch = scratch };
    if (pool) |p| {
        var work: wp.Work = .{ .run = wp.typed(PairJob, pairRange), .ctx = &job, .n = nr };
        p.run(&work);
    } else {
        for (0..nr) |ri| pairRange(&job, @intCast(ri));
    }
    var has_err = false;
    for (ranges) |r| has_err = has_err or r.has_err;
    const balanced = try stitch(allocator, t.tags, pairs, ranges);
    return .{ .pairs = pairs, .balanced = balanced, .has_err = has_err };
}
