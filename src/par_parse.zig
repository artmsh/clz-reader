//! Parallel stage 2 (clz#456 part 5, spec §2): parse the token tape in chunks
//! of top-level forms on a `WorkPool`, then merge the per-chunk ASTs into one
//! `ast.Ast` element-wise equal to sequential `Parser.parseAllAst`.
//!
//! Pipeline (the pool is held across all three parallel phases):
//!   1. pairs   — bracket-pair table (`pairs.buildRanges` on the pool, or
//!                `pairs.build`); an `.err` token or unbalanced brackets fall
//!                back to the sequential parse.
//!   2. chunks  — `chunker.split` cuts the tape at top-level boundaries.
//!   3. slabs   — one caller-thread allocation, carved into a slab per chunk.
//!   4. parse   — per chunk (parallel): tag histogram → exact reservations →
//!                a bounded `Parser` (`initRange` / `parseRangeAst`) whose
//!                allocator is a `FixedBufferAllocator` over the chunk's slab.
//!   5. prefix  — per-table bases per chunk (prefix sums); one exact-size
//!                final array per table from the caller's allocator.
//!   6. merge   — per chunk (parallel or serial): relocate into the finals.
//! Any parse error, slab exhaustion, nesting past `MAX_CHUNK_DEPTH` or `hi`
//! overshoot in a chunk frees the parallel state and reruns the whole tape
//! sequentially, so the result and the diagnostic are the sequential ones.
//! Caller-thread OOM on the parallel path (pair table, slabs, final arrays)
//! also falls back; only the sequential parse's own OOM is returned.
//!
//! Relocation invariant (spec §2.6): within a chunk every append (nodes,
//! payloads, child ids — including the `#()` synthetics and the `(Object.)`
//! shim) is monotone in parse order, so a chunk's numbering is exactly the
//! sequential numbering minus its per-table bases. Merge adds the node base to
//! `root_ids`/`child_ids`, each node's payload-table base to its `payload`, and
//! the child-id base to `ChildRange.start`. Atom slices are never re-copied:
//! they point into the slab block (appended once to `Ast.owned`) or, under
//! `borrow_source`, into the source.
//!
//! Complexity: O(tokens) work, O(tokens / P + P) span, plus the serial pair
//! stitch and the chunker walk (O(depth-0 items)).
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const tape_mod = @import("tape.zig");
const parser_mod = @import("parser.zig");
const pairs_mod = @import("pairs.zig");
const chunker = @import("chunker.zig");
const wp = @import("work_pool.zig");
const Tape = tape_mod.Tape;
const TokenTag = tape_mod.TokenTag;
const Parser = parser_mod.Parser;
const ParseError = parser_mod.ParseError;
const PayloadTable = ast.PayloadTable;
const WorkPool = wp.WorkPool;

/// Below this many tokens `parseAllAstPar` always parses sequentially; callers
/// that create a pool lazily check it first so small inputs never spawn one.
pub const MIN_TOKENS: u32 = 4096;

/// Most nested forms a chunk parser reads (`Options.max_depth`); deeper input
/// falls back to the sequential parse on the caller's stack. Real code nests
/// <= 15 (src/clj + test/clojure). Measured worst Debug stack per level:
/// ~5.6 KiB (`#?@(:clj [` chains; ~2.5 KiB in ReleaseSafe).
pub const MAX_CHUNK_DEPTH: u32 = 128;
comptime {
    // 8 KiB/level bounds the measured worst; 512 KiB for everything else.
    std.debug.assert(MAX_CHUNK_DEPTH * (8 << 10) + (512 << 10) <= wp.STACK_SIZE);
}

/// Knobs for tests; production uses the defaults.
pub const Tuning = struct {
    min_tokens: u32 = MIN_TOKENS,
    min_chunk: u32 = 256,
    chunks: u32 = 0, // 0 = 4 * pool.parallelism()
    parallel_merge: bool = true,
    parallel_pairs: bool = true,
};

/// Why the parse ran sequentially (`.none`: it ran in parallel).
pub const Fallback = enum { none, no_pool, below_threshold, busy, err_token, unbalanced, one_chunk, chunk_failed, oom };

/// Largest chunk count one `WorkPool.run` can dispatch.
const MAX_CHUNKS: u32 = 0xFFFF;

/// Parallel `Parser.parseAllAst` over a caller-built tape; result element-wise
/// equal to sequential. On a parse error, `diag.*` is the sequential diagnostic.
/// `allocator` is used only from the calling thread.
pub fn parseAllAstPar(allocator: Allocator, t: Tape, opts: parser_mod.Options, pool: ?*WorkPool, diag: *?parser_mod.Diagnostic) ParseError!ast.Ast {
    var fallback: Fallback = undefined;
    return parseAllAstParTuned(allocator, t, opts, pool, .{}, diag, &fallback);
}

/// Same, with tuning and the fallback reason (tests/bench).
pub fn parseAllAstParTuned(allocator: Allocator, t: Tape, opts: parser_mod.Options, pool_opt: ?*WorkPool, tuning: Tuning, diag: *?parser_mod.Diagnostic, fallback: *Fallback) ParseError!ast.Ast {
    diag.* = null;
    fallback.* = .none;
    const par = if (comptime wp.SUPPORTED)
        parallel(allocator, t, opts, pool_opt, tuning, fallback) catch oom: {
            fallback.* = .oom;
            break :oom null;
        }
    else no_pool: {
        fallback.* = .no_pool;
        break :no_pool null;
    };
    if (par) |tree| {
        _ = parser_mod.whole_parses.fetchAdd(1, .monotonic);
        return tree;
    }
    return sequential(allocator, t, opts, diag);
}

/// The parallel parse, or null (with `fallback.*` set) when the input must be
/// parsed sequentially. Every allocation it makes is freed on its error.
fn parallel(allocator: Allocator, t: Tape, opts: parser_mod.Options, pool_opt: ?*WorkPool, tuning: Tuning, fallback: *Fallback) Allocator.Error!?ast.Ast {
    const pool = pool_opt orelse {
        fallback.* = .no_pool;
        return null;
    };
    const n = t.len();
    if (n < tuning.min_tokens) {
        fallback.* = .below_threshold;
        return null;
    }
    if (!pool.tryAcquire()) {
        fallback.* = .busy;
        return null;
    }
    defer pool.release();
    const par = pool.parallelism();

    // 1. pair table
    var pt = if (tuning.parallel_pairs)
        try pairs_mod.buildRanges(allocator, t, @max(1, @min(par * 2, n / 1024)), pool)
    else
        try pairs_mod.build(allocator, t);
    defer pt.deinit(allocator);
    if (pt.has_err) {
        fallback.* = .err_token;
        return null;
    }
    if (!pt.balanced) {
        fallback.* = .unbalanced;
        return null;
    }

    // 2. chunks (split's precondition — balanced, no `.err` — holds here)
    const want = @min(if (tuning.chunks != 0) tuning.chunks else 4 * par, MAX_CHUNKS);
    const chunks = try chunker.split(allocator, t, pt.pairs, want, tuning.min_chunk);
    defer allocator.free(chunks);
    const nc: u32 = @intCast(chunks.len);
    if (nc < 2) {
        fallback.* = .one_chunk;
        return null;
    }

    // 3. slabs: one allocation, carved per chunk (sub-slab sizes are multiples
    // of 16; the FBA aligns each allocation inside its slab).
    var total: usize = 0;
    for (chunks) |c| total += std.mem.alignForward(usize, slabBytes(c, t), 16);
    // Plain u8 alignment: `Ast.deinit` frees it as `[]const u8`; the FBA
    // aligns each allocation inside the slab itself. Unpoisoned: mostly
    // unused, and poisoning it (a memset in safe builds) cost more than the
    // parallel parse (clz#478).
    const big = try tape_mod.allocUnpoisoned(allocator, u8, total);
    var big_owned = true;
    defer if (big_owned) allocator.free(big);
    const slabs = try allocator.alloc([]u8, nc);
    defer allocator.free(slabs);
    var off: usize = 0;
    for (chunks, slabs) |c, *sl| {
        const sz = std.mem.alignForward(usize, slabBytes(c, t), 16);
        sl.* = big[off..][0..sz];
        off += sz;
    }
    // Never `deinit` an `outs[i]`: its storage is slab-owned, and its allocator
    // points at a dead worker-stack FBA.
    const outs = try allocator.alloc(ast.Ast, nc);
    defer allocator.free(outs);
    const oks = try allocator.alloc(bool, nc);
    defer allocator.free(oks);
    const bases = try allocator.alloc(Sizes, nc);
    defer allocator.free(bases);

    // 4. parse
    var cj: ChunkJob = .{ .t = t, .opts = opts, .chunks = chunks, .slabs = slabs, .out = outs, .ok = oks };
    var parse_work: wp.Work = .{ .run = wp.typed(ChunkJob, parseChunk), .ctx = &cj, .n = nc };
    pool.run(&parse_work);
    for (oks) |ok| if (!ok) {
        // Every chunk's state lives in the slab block: freeing it frees all.
        fallback.* = .chunk_failed;
        big_owned = false;
        // As allocated: unpoisoned (`free` would memset every slab page).
        allocator.rawFree(big, .of(u8), @returnAddress());
        return null;
    };

    // 5. prefix sums + exact final arrays.
    var acc: Sizes = .{};
    for (outs, bases) |*out, *b| {
        b.* = acc;
        const sz = sizesOf(out);
        acc.nodes += sz.nodes;
        acc.roots += sz.roots;
        acc.child_ids += sz.child_ids;
        for (&acc.tables, sz.tables) |*x, y| x.* += y;
    }
    var result = ast.Ast.init(allocator);
    errdefer result.deinit();
    try allocExact(allocator, &result, "nodes", acc.nodes);
    try allocExact(allocator, &result, "root_ids", acc.roots);
    try allocExact(allocator, &result, "child_ids", acc.child_ids);
    inline for (TABLE_FIELDS) |name| {
        try allocExact(allocator, &result, name, acc.tables[@intFromEnum(@field(PayloadTable, name))]);
    }
    // The slab block holds every chunk's owned atoms; the merged AST owns it.
    try result.owned.append(allocator, big);
    big_owned = false;

    // 6. merge
    var mj: MergeJob = .{ .src = outs, .base = bases, .dst = &result };
    if (tuning.parallel_merge) {
        var merge_work: wp.Work = .{ .run = wp.typed(MergeJob, mergeChunk), .ctx = &mj, .n = nc };
        pool.run(&merge_work);
    } else {
        for (0..nc) |ci| mergeChunk(&mj, @intCast(ci));
    }
    return result;
}

/// Full sequential parse. On a parse error, copies the parser's diagnostic
/// into `diag.*` (its lexeme aliases the source; its msg is static).
fn sequential(allocator: Allocator, t: Tape, opts: parser_mod.Options, diag: *?parser_mod.Diagnostic) ParseError!ast.Ast {
    var p = try Parser.initFromTape(allocator, t, opts);
    defer p.deinit(); // parseAllAst moved the tree out; frees child_stack / partial tree
    return p.parseAllAst() catch |e| {
        // Outlives `p`: parse-reachable `msg` is static (`Diagnostic.msg` contract).
        diag.* = p.diag;
        return e;
    };
}

// ---------------------------------------------------------------------------
// Per-chunk parse

/// Payload tables by `Ast` field name (every `PayloadTable` but `.none`; the
/// names match the `Ast` fields).
const TABLE_FIELDS = blk: {
    const fields = @typeInfo(PayloadTable).@"enum".fields;
    var names: [fields.len - 1][]const u8 = undefined;
    var k: usize = 0;
    for (fields) |f| {
        if (std.mem.eql(u8, f.name, "none")) continue;
        names[k] = f.name;
        k += 1;
    }
    break :blk names;
};
const N_TABLES = TABLE_FIELDS.len;
comptime {
    // `Sizes.tables` is indexed by `@intFromEnum(PayloadTable)`: `.none` must be last.
    std.debug.assert(@intFromEnum(PayloadTable.none) == N_TABLES);
}

const Sizes = struct {
    nodes: u32 = 0,
    roots: u32 = 0,
    child_ids: u32 = 0,
    /// Indexed by `@intFromEnum(PayloadTable)`.
    tables: [N_TABLES]u32 = @splat(0),
};

fn sizesOf(tree: *const ast.Ast) Sizes {
    var s: Sizes = .{
        .nodes = @intCast(tree.nodes.items.len),
        .roots = @intCast(tree.root_ids.items.len),
        .child_ids = @intCast(tree.child_ids.items.len),
    };
    inline for (TABLE_FIELDS) |name| {
        s.tables[@intFromEnum(@field(PayloadTable, name))] = @intCast(@field(tree, name).items.len);
    }
    return s;
}

/// Bytes of slab for a chunk: an upper bound on everything `parseChunk`
/// reserves (per token: node 32 + child 4 + stack 4 + worst table entry 32 +
/// owned 16 + root 4, rounded up to 100) plus dupes (<= chunk source bytes)
/// plus slack for `#(` synthetics.
fn slabBytes(c: chunker.Range, t: Tape) usize {
    const toks: usize = c.hi - c.lo + 1;
    const src: usize = t.starts[c.hi] - t.starts[c.lo];
    return toks * 100 + src + 1024;
}

const ChunkJob = struct {
    t: Tape,
    opts: parser_mod.Options,
    chunks: []const chunker.Range,
    slabs: [][]u8,
    out: []ast.Ast,
    ok: []bool,
};

fn tagCount(counts: []const u32, comptime tags: []const TokenTag) u32 {
    var s: u32 = 0;
    inline for (tags) |tg| s += counts[@intFromEnum(tg)];
    return s;
}

/// Exact capacity for `tree.<name>`; false when the slab is exhausted.
fn reserve(a: Allocator, tree: *ast.Ast, comptime name: []const u8, n: u32) bool {
    @field(tree, name).ensureTotalCapacityPrecise(a, n) catch return false;
    return true;
}

/// Runs on a worker thread (or the caller). Touches only its own slab and
/// `out[ci]` / `ok[ci]`; reads the shared tape. On failure (slab exhausted,
/// parse error, overshoot) leaves `ok[ci] = false`; the slab needs no cleanup.
fn parseChunk(job: *ChunkJob, ci: u32) void {
    job.ok[ci] = false;
    const c = job.chunks[ci];
    var fba = std.heap.FixedBufferAllocator.init(job.slabs[ci]);
    const a = fba.allocator();

    var counts: [std.enums.values(TokenTag).len]u32 = @splat(0);
    for (job.t.tags[c.lo..c.hi]) |tag| counts[@intFromEnum(tag)] += 1;
    const fns = counts[@intFromEnum(TokenTag.hash_fn)];
    const toks = c.hi - c.lo + 1;

    var opts = job.opts;
    opts.max_depth = @min(opts.max_depth, MAX_CHUNK_DEPTH);
    var p = Parser.initRange(a, job.t, opts, c.lo, toks + 8 * fns) catch return;
    const tr = &p.tree;
    if (!reserve(a, tr, "integers", tagCount(&counts, &.{.integer}))) return;
    if (!reserve(a, tr, "floats", tagCount(&counts, &.{.float}))) return;
    if (!reserve(a, tr, "characters", tagCount(&counts, &.{.character}))) return;
    if (!reserve(a, tr, "booleans", tagCount(&counts, &.{ .kw_true, .kw_false }))) return;
    if (!reserve(a, tr, "strings", tagCount(&counts, &.{.string}))) return;
    if (!reserve(a, tr, "regexes", tagCount(&counts, &.{.regex}))) return;
    if (!reserve(a, tr, "symbols", tagCount(&counts, &.{ .symbol, .tagged_literal, .namespaced_map }) + 6 * fns)) return;
    if (!reserve(a, tr, "keywords", tagCount(&counts, &.{ .keyword, .auto_keyword }))) return;
    if (!reserve(a, tr, "ranges", tagCount(&counts, &.{ .lparen, .lbracket, .lbrace, .hash_set, .quote, .backtick, .unquote, .splice_unquote, .deref, .var_quote, .meta, .tagged_literal, .namespaced_map }) + 3 * fns)) return;
    if (!reserve(a, tr, "owned", tagCount(&counts, &.{ .symbol, .keyword, .auto_keyword, .string, .regex, .tagged_literal, .namespaced_map, .integer, .float }) + 8 * fns)) return;
    if (!reserve(a, tr, "root_ids", c.items + 16)) return;

    job.out[ci] = p.parseRangeAst(c.hi) catch return;
    job.ok[ci] = true;
}

// ---------------------------------------------------------------------------
// Merge

const MergeJob = struct {
    src: []const ast.Ast,
    base: []const Sizes,
    dst: *ast.Ast,
};

/// Runs on a worker thread (or the caller). Reads chunk `ci`'s tree and
/// writes only chunk `ci`'s disjoint slice [base, base + len) of each final
/// array; the final arrays are pre-sized, so nothing reallocates.
fn mergeChunk(job: *MergeJob, ci: u32) void {
    const s = &job.src[ci];
    const b = job.base[ci];
    const d = job.dst;

    const nb = b.nodes;
    for (s.nodes.items, d.nodes.items[nb..][0..s.nodes.items.len]) |nd, *out| {
        out.* = nd;
        const pt = ast.payloadTable(nd.tag);
        if (pt != .none) out.payload = nd.payload + b.tables[@intFromEnum(pt)];
    }
    for (s.root_ids.items, d.root_ids.items[b.roots..][0..s.root_ids.items.len]) |r, *out| out.* = r + nb;
    for (s.child_ids.items, d.child_ids.items[b.child_ids..][0..s.child_ids.items.len]) |r, *out| out.* = r + nb;
    const rb = b.tables[@intFromEnum(PayloadTable.ranges)];
    for (s.ranges.items, d.ranges.items[rb..][0..s.ranges.items.len]) |r, *out| out.* = .{ .start = r.start + b.child_ids, .len = r.len };
    inline for (TABLE_FIELDS) |name| {
        if (comptime std.mem.eql(u8, name, "ranges")) continue;
        const src_items = @field(s, name).items;
        const tb = b.tables[@intFromEnum(@field(PayloadTable, name))];
        @memcpy(@field(d, name).items[tb..][0..src_items.len], src_items);
    }
}

/// `tree.<name>` (empty) sized to exactly `n`, unpoisoned: the merge writes
/// every element.
fn allocExact(allocator: Allocator, tree: *ast.Ast, comptime name: []const u8, n: u32) Allocator.Error!void {
    const List = @TypeOf(@field(tree, name));
    std.debug.assert(@field(tree, name).capacity == 0);
    const buf = try tape_mod.allocUnpoisoned(allocator, @typeInfo(List.Slice).pointer.child, n);
    @field(tree, name) = .{ .items = buf, .capacity = n };
}
