//! Parallel stage 1 (clz#478): the token tape built per byte range on a
//! `WorkPool`, equal to `Tape.build` (and so to `Tape.buildScalar`).
//!
//! Splits fall right after a `\n` whose previous byte is not `\` (a `\` would
//! make the newline part of a character literal or a string escape),
//! preferring `\n(`: a top-level form start, rarely inside a string. Each
//! range lexes speculatively from a fresh state — the sequential index build
//! resumed at its start (`tape_index.indexRange`: same block alignment, fresh
//! region state) — which is exact iff the sequential build is at a token
//! boundary outside every string there. Pipeline (pool held throughout):
//!   1. ranges — per range (parallel): count its newlines; lex its tokens
//!               into a `FixedBufferAllocator` slab, recording the exit state.
//!   2. stitch — in order (caller): a range whose predecessor exited clean
//!               keeps its speculative tokens. Otherwise (a docstring or
//!               `#"…"` spans the split, or the slab overflowed) the caller
//!               relexes the range from the predecessor's exit cursor — the
//!               exact sequential state — which resumes rather than restarts,
//!               so a string spanning k splits costs k ranges, not k².
//!   3. copy   — per range (parallel): tokens into exact-size final arrays at
//!               prefix-sum offsets; its newlines scanned straight into place
//!               (a newline's offset does not depend on lexer state).
//!   4. EOF    — the fixups of `Tape.build` on the final token (caller).
//! OOM on the parallel path falls back to `Tape.build`.
//!
//! Two caller-supplied allocators (ADR 0002): `allocator` for the tape's
//! arrays, `scratch` for the split points, slabs and relexed ranges, freed
//! before return. Neither is used off the calling thread.
//!
//! Complexity: O(n) work, O(n / P + ranges) span plus relexed ranges.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tape = @import("tape.zig");
const ti = @import("tape_index.zig");
const wp = @import("work_pool.zig");
const unpoisoned = @import("unpoisoned.zig");
const Tape = tape.Tape;
const TokenTag = tape.TokenTag;
const WorkPool = wp.WorkPool;

/// Below this many source bytes `build` is always sequential; callers that
/// create a pool lazily check it first. At ~5.4 bytes/token it is above
/// `par_parse.MIN_TOKENS`, so a tape-sized input also warrants the parse pool.
pub const MIN_BYTES: u32 = 64 << 10;

/// Knobs for tests; production uses the defaults.
pub const Tuning = struct {
    min_bytes: u32 = MIN_BYTES,
    /// Target range count; 0 = 2 * pool.parallelism().
    ranges: u32 = 0,
    /// Smallest range, in bytes.
    min_range: u32 = 16 << 10,
    /// Prefer splits at `\n(`. Tests turn it off to split inside strings.
    prefer_paren: bool = true,
};

/// Why the build ran sequentially (`.none`: it ran in parallel).
pub const Fallback = enum { none, no_pool, below_threshold, too_large, busy, one_range, oom };

pub const Stats = struct {
    fallback: Fallback = .none,
    ranges: u32 = 0,
    /// Ranges relexed from a dirty predecessor's exit cursor.
    resumed: u32 = 0,
    /// Ranges relexed from a clean start after their slab overflowed.
    redone: u32 = 0,
    /// Ranges a dirty predecessor's string or hard zone covers whole: they
    /// add no tokens and are not lexed.
    passed: u32 = 0,
};

/// Bytes scanned past an ideal split for a `\n` (and a `\n(`).
const WINDOW: usize = 4096;
/// Largest range count one `WorkPool.run` can dispatch.
const MAX_RANGES: u32 = 0xFFFF;

/// The tape of `Tape.build`, built in parallel on `pool` when worthwhile.
/// The tape lives in `allocator`; transient state in `scratch` (ADR 0002).
pub fn build(allocator: Allocator, scratch: Allocator, source: []const u8, pool: ?*WorkPool) tape.BuildError!Tape {
    var stats: Stats = undefined;
    return buildTuned(allocator, scratch, source, pool, .{}, &stats);
}

/// Same, with tuning and statistics (tests/bench).
pub fn buildTuned(allocator: Allocator, scratch: Allocator, source: []const u8, pool: ?*WorkPool, tuning: Tuning, stats: *Stats) tape.BuildError!Tape {
    stats.* = .{};
    const par = if (comptime wp.SUPPORTED)
        parallel(allocator, scratch, source, pool, tuning, stats) catch oom: {
            stats.fallback = .oom;
            break :oom null;
        }
    else no_pool: {
        stats.fallback = .no_pool;
        break :no_pool null;
    };
    return par orelse Tape.buildScratch(allocator, scratch, source);
}

/// The parallel build, or null (with `stats.fallback` set) when the source
/// must be built sequentially. Every allocation it makes is freed on its error.
fn parallel(allocator: Allocator, scratch: Allocator, source: []const u8, pool_opt: ?*WorkPool, tuning: Tuning, stats: *Stats) Allocator.Error!?Tape {
    const pool = pool_opt orelse {
        stats.fallback = .no_pool;
        return null;
    };
    if (source.len < tuning.min_bytes) {
        stats.fallback = .below_threshold;
        return null;
    }
    // `Tape.build` reports `SourceTooLarge`.
    if (source.len >= std.math.maxInt(u32)) {
        stats.fallback = .too_large;
        return null;
    }
    if (!pool.tryAcquire()) {
        stats.fallback = .busy;
        return null;
    }
    defer pool.release();

    // 1. split points: bounds[0] = 0 < bounds[1] < … < bounds[nr] = len.
    const want = @min(if (tuning.ranges != 0) tuning.ranges else 2 * pool.parallelism(), MAX_RANGES);
    const bounds = try splitPoints(scratch, source, want, tuning);
    defer scratch.free(bounds);
    const nr: u32 = @intCast(bounds.len - 1);
    if (nr < 2) {
        stats.fallback = .one_range;
        return null;
    }
    stats.ranges = nr;

    // 2. slabs (one allocation) and the per-range lex, in parallel.
    var total: usize = 0;
    for (0..nr) |i| total += slabBytes(bounds[i + 1] - bounds[i]);
    // Mostly left unused: no poisoning on alloc or free outside Debug (a
    // full-size memset each in safe builds).
    const big = try unpoisoned.alloc(scratch, u8, total);
    defer unpoisoned.free(scratch, u8, big);
    const jobs = try scratch.alloc(RangeJob, nr);
    defer scratch.free(jobs);
    var off: usize = 0;
    for (jobs, 0..) |*j, i| {
        const sz = slabBytes(bounds[i + 1] - bounds[i]);
        j.* = .{ .lo = bounds[i], .hi = bounds[i + 1], .slab = big[off..][0..sz] };
        off += sz;
    }
    var lex: LexJob = .{ .source = source, .jobs = jobs };
    var lex_work: wp.Work = .{ .run = wp.typed(LexJob, lexRange), .ctx = &lex, .n = nr };
    pool.run(&lex_work);

    // 3. stitch: each range's tokens from its slab, or relexed by the caller.
    const conts = try scratch.alloc(?ti.Out, nr);
    defer {
        for (conts) |*c| if (c.*) |*o| o.deinit(scratch);
        scratch.free(conts);
    }
    @memset(conts, null);
    const blocks: ti.Blocks = .init(source);
    var exit: ti.Exit = .{ .cursor = .{}, .clean = true };
    for (jobs, conts) |*j, *cont| {
        if (exit.clean and j.ok) {
            exit = j.exit;
            continue;
        }
        if (!exit.clean and exit.cursor.pos >= j.hi) {
            // Passed through: no tokens start here, and `exit` carries over.
            stats.passed += 1;
            cont.* = ti.Out.empty;
            continue;
        }
        const from: ti.Cursor = if (exit.clean) .{ .pos = j.lo } else exit.cursor;
        if (exit.clean) stats.redone += 1 else stats.resumed += 1;
        cont.* = try ti.Out.initTokens(scratch, tokenCap(j.hi - j.lo));
        exit = switch (ti.pick()) {
            inline else => |c| try ti.indexRange(ti.Picked(c), false, scratch, &cont.*.?, &blocks, source, from, j.hi),
        };
    }

    // 4. exact final arrays (+1 token for `.eof`), then the parallel copy.
    const offs = try scratch.alloc(Offsets, nr);
    defer scratch.free(offs);
    var acc: Offsets = .{};
    for (jobs, conts, offs) |*j, *cont, *o| {
        o.* = acc;
        const seg = segment(j, cont);
        acc.toks += @intCast(seg.toks.len);
        acc.ends += @intCast(seg.ne);
        acc.nls += j.nl;
    }
    const n = acc.toks + 1;
    var toks: tape.TokenBuf = try .init(allocator, n);
    errdefer toks.deinit(allocator);
    const nls = try unpoisoned.alloc(allocator, u32, acc.nls);
    errdefer unpoisoned.free(allocator, u32, nls);
    var cp: CopyJob = .{ .source = source, .jobs = jobs, .conts = conts, .offs = offs, .toks = &toks, .nls = nls };
    var copy_work: wp.Work = .{ .run = wp.typed(CopyJob, copyRange), .ctx = &cp, .n = nr };
    pool.run(&copy_work);

    // 5. EOF fixups on the last token, as in `Tape.build`.
    toks.len = acc.toks;
    var ne: usize = acc.ends;
    ti.finishEof(&toks, &ne, exit.cursor.st.mode == .string, @intCast(source.len));
    std.debug.assert(toks.len == n and ne == n);
    return .{ .tags = toks.tags, .starts = toks.starts, .ends = toks.ends, .newlines = nls, .source = source };
}

// ---------------------------------------------------------------------------
// Split points

/// Range bounds: 0, then the chosen split after each ideal point (`step =
/// max(len / want, min_range)` bytes past the previous split's `\n`), then
/// `len`; at most `want` ranges.
/// O(ranges * WINDOW) worst case.
fn splitPoints(allocator: Allocator, source: []const u8, want: u32, tuning: Tuning) Allocator.Error![]u32 {
    var out: std.ArrayListUnmanaged(u32) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, 0);
    const step = @max(source.len / @max(want, 1), tuning.min_range, 1);
    var pos: usize = step;
    while (pos < source.len and out.items.len < want) {
        if (findSplit(source, pos, @min(pos + WINDOW, source.len), tuning.prefer_paren)) |s| {
            try out.append(allocator, @intCast(s));
            // `s - 1` is the split's `\n`: the next may follow at once.
            pos = s - 1 + step;
        } else pos += step;
    }
    try out.append(allocator, @intCast(source.len));
    return out.toOwnedSlice(allocator);
}

/// A split `x + 1` for the first `\n` at `x` in [from, to) whose previous byte
/// is not `\` — the first followed by `(` if `prefer_paren` finds one — and
/// below `source.len`; null if none.
fn findSplit(source: []const u8, from: usize, to: usize, prefer_paren: bool) ?usize {
    var first: ?usize = null;
    var i = from;
    while (std.mem.indexOfScalarPos(u8, source[0..to], i, '\n')) |x| : (i = x + 1) {
        if (x == 0 or source[x - 1] == '\\' or x + 1 >= source.len) continue;
        if (!prefer_paren or source[x + 1] == '(') return x + 1;
        if (first == null) first = x + 1;
    }
    return first;
}

// ---------------------------------------------------------------------------
// Per-range lex

/// Speculative token capacity of a range: 3 tokens per 4 bytes (real code
/// has ~0.19, dense EDN ~0.5); denser ranges overflow the slab and are
/// relexed by the caller.
fn tokenCap(bytes: u32) usize {
    return @as(usize, bytes) * 3 / 4 + 2;
}

/// Slab for a range's `Out.initTokens` (which adds `SLACK`): tags (1 B) +
/// starts/ends (4 B each) per token, plus alignment slack.
fn slabBytes(bytes: u32) usize {
    return std.mem.alignForward(usize, (tokenCap(bytes) + ti.SLACK) * 9 + 64, 16);
}

const RangeJob = struct {
    lo: u32,
    hi: u32,
    slab: []u8,
    /// Newlines in [lo, hi).
    nl: u32 = 0,
    /// `out` and `exit` are valid; false when the slab overflowed.
    ok: bool = false,
    out: ti.Out = undefined,
    exit: ti.Exit = undefined,
};

const LexJob = struct {
    source: []const u8,
    jobs: []RangeJob,
};

/// Runs on a worker thread (or the caller). Touches only `jobs[i]` and its
/// slab; reads the shared source.
fn lexRange(ctx: *LexJob, i: u32) void {
    const j = &ctx.jobs[i];
    j.nl = countNewlines(ctx.source[j.lo..j.hi]);
    var fba = std.heap.FixedBufferAllocator.init(j.slab);
    const a = fba.allocator();
    // Slab overflow (a range denser than `tokenCap`): `ok` stays false and
    // the caller relexes the range.
    var out = ti.Out.initTokens(a, tokenCap(j.hi - j.lo)) catch return;
    const blocks: ti.Blocks = .init(ctx.source);
    j.exit = switch (ti.pick()) {
        inline else => |c| ti.indexRange(ti.Picked(c), false, a, &out, &blocks, ctx.source, .{ .pos = j.lo }, j.hi),
    } catch return;
    j.out = out;
    j.ok = true;
}

// ---------------------------------------------------------------------------
// Copy

const Offsets = struct { toks: u32 = 0, ends: u32 = 0, nls: u32 = 0 };

fn segment(j: *const RangeJob, cont: *const ?ti.Out) *const ti.Out {
    if (cont.*) |*o| return o;
    std.debug.assert(j.ok);
    return &j.out;
}

const CopyJob = struct {
    source: []const u8,
    jobs: []const RangeJob,
    conts: []const ?ti.Out,
    offs: []const Offsets,
    toks: *const tape.TokenBuf,
    nls: []u32,
};

/// Runs on a worker thread (or the caller). Writes only range `i`'s disjoint
/// slice of each final array.
fn copyRange(ctx: *CopyJob, i: u32) void {
    const j = &ctx.jobs[i];
    const seg = segment(j, &ctx.conts[i]);
    const o = ctx.offs[i];
    const nt = seg.toks.len;
    @memcpy(ctx.toks.tags[o.toks..][0..nt], seg.toks.tags[0..nt]);
    @memcpy(ctx.toks.starts[o.toks..][0..nt], seg.toks.starts[0..nt]);
    @memcpy(ctx.toks.ends[o.ends..][0..seg.ne], seg.toks.ends[0..seg.ne]);
    scanNewlines(ctx.source, j.lo, j.hi, ctx.nls[o.nls..][0..j.nl]);
}

const V = @Vector(64, u8);

fn newlineMask(block: *const [64]u8) u64 {
    // lane 0 = LSB: `tape_index` asserts a little-endian target.
    return @bitCast(@as(V, block.*) == @as(V, @splat('\n')));
}

/// Newlines in `bytes`. O(n).
fn countNewlines(bytes: []const u8) u32 {
    var c: u32 = 0;
    var i: usize = 0;
    while (i + 64 <= bytes.len) : (i += 64) c += @popCount(newlineMask(bytes[i..][0..64]));
    for (bytes[i..]) |b| c += @intFromBool(b == '\n');
    return c;
}

/// Offsets of the newlines in `source[lo..hi]` into `out` (exactly their
/// count). O(n).
fn scanNewlines(source: []const u8, lo: u32, hi: u32, out: []u32) void {
    var k: usize = 0;
    var i: usize = lo;
    while (i + 64 <= hi) : (i += 64) {
        var m = newlineMask(source[i..][0..64]);
        while (m != 0) : (m &= m - 1) {
            out[k] = @intCast(i + @ctz(m));
            k += 1;
        }
    }
    while (i < hi) : (i += 1) if (source[i] == '\n') {
        out[k] = @intCast(i);
        k += 1;
    };
    std.debug.assert(k == out.len);
}
