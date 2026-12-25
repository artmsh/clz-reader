//! Parallel stage 2 (clz#456 part 5, spec §2): parse the token tape in chunks
//! of top-level forms on a `WorkPool`, then merge the per-chunk ASTs into one
//! `ast.Ast` element-wise equal to sequential `Parser.parseAllAst`.
//!
//! Two caller-supplied allocators (ADR 0002): `allocator` for what the
//! returned AST keeps (the slab block, the final tables), `scratch` for the
//! rest, freed before return. Neither is used off the calling thread.
//!
//! Pipeline (the pool is held across all four parallel phases):
//!   1. pairs   — bracket-pair table (`pairs.buildRanges` on the pool, or
//!                `pairs.build`); an `.err` token or unbalanced brackets fall
//!                back to the sequential parse.
//!   2. chunks  — `chunker.split` cuts the tape at top-level boundaries.
//!   3. plans   — per chunk (parallel): tag histogram, each `#(`'s largest
//!                `%N` → exact reservations and the slab bytes they need
//!                (clz#481). A `%N` past `MAX_FN_PARAM` or `#(` nested past
//!                `MAX_FN_NEST` declines the plan: sequential parse.
//!   4. slabs   — one caller-thread allocation, carved into a slab per chunk;
//!                the last `allocator` allocation before the parse, so a
//!                fallback frees it LIFO from an arena.
//!   5. parse   — per chunk (parallel): a bounded `Parser` (`initRange` /
//!                `parseRangeAst`) whose allocator is a
//!                `FixedBufferAllocator` over the chunk's slab.
//!   6. prefix  — per-table bases per chunk (prefix sums); one exact-size
//!                final array per table from `allocator`.
//!   7. merge   — per chunk (parallel or serial): relocate into the finals.
//! Any parse error, slab exhaustion, nesting past `MAX_CHUNK_DEPTH` or `hi`
//! overshoot in a chunk frees the parallel state and reruns the whole tape
//! sequentially, so the result and the diagnostic are the sequential ones.
//! Caller-thread OOM on the parallel path (pair table, plans, slabs, final
//! arrays) also falls back; only the sequential parse's own OOM is returned.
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
const dup_keys = @import("dup_keys.zig");
const wp = @import("work_pool.zig");
const unpoisoned = @import("unpoisoned.zig");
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
/// The AST lives in `allocator`; transient state in `scratch` (ADR 0002).
/// Both are used only from the calling thread.
pub fn parseAllAstPar(allocator: Allocator, scratch: Allocator, t: Tape, opts: parser_mod.Options, pool: ?*WorkPool, diag: *?parser_mod.Diagnostic) ParseError!ast.Ast {
    var fallback: Fallback = undefined;
    return parseAllAstParTuned(allocator, scratch, t, opts, pool, .{}, diag, &fallback);
}

/// Same, with tuning and the fallback reason (tests/bench).
pub fn parseAllAstParTuned(allocator: Allocator, scratch: Allocator, t: Tape, opts: parser_mod.Options, pool_opt: ?*WorkPool, tuning: Tuning, diag: *?parser_mod.Diagnostic, fallback: *Fallback) ParseError!ast.Ast {
    diag.* = null;
    fallback.* = .none;
    const par = if (comptime wp.SUPPORTED)
        parallel(allocator, scratch, t, opts, pool_opt, tuning, fallback) catch oom: {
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
    return sequential(allocator, scratch, t, opts, diag);
}

/// The parallel parse, or null (with `fallback.*` set) when the input must be
/// parsed sequentially. Every allocation it makes is freed on its error, and
/// `allocator`'s in reverse order (an arena reclaims them).
fn parallel(allocator: Allocator, scratch: Allocator, t: Tape, opts: parser_mod.Options, pool_opt: ?*WorkPool, tuning: Tuning, fallback: *Fallback) Allocator.Error!?ast.Ast {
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
        try pairs_mod.buildRanges(scratch, t, @max(1, @min(par * 2, n / 1024)), pool)
    else
        try pairs_mod.build(scratch, t);
    defer pt.deinit(scratch);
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
    const chunks = try chunker.split(scratch, t, pt.pairs, want, tuning.min_chunk);
    defer scratch.free(chunks);
    const nc: u32 = @intCast(chunks.len);
    if (nc < 2) {
        fallback.* = .one_chunk;
        return null;
    }

    // 3. plans: every chunk's reservations, sized from its tokens.
    const states = try scratch.alloc(ChunkState, nc);
    defer scratch.free(states);
    var cj: ChunkJob = .{ .t = t, .pairs = pt.pairs, .opts = opts, .chunks = chunks, .states = states };
    var plan_work: wp.Work = .{ .run = wp.typed(ChunkJob, planChunk), .ctx = &cj, .n = nc };
    pool.run(&plan_work);
    for (states) |*st| if (!st.plan.fits) {
        fallback.* = .chunk_failed;
        return null;
    };

    // 4. slabs: one allocation, carved per chunk; the FBA aligns each
    // reservation inside its slab (`Plan.slab` counts the padding). Plain u8
    // alignment: `Ast.deinit` frees it as `[]const u8`. Unpoisoned: a
    // safe-mode memset of it cost more than the parallel parse (clz#478).
    var total: usize = 0;
    for (states) |*st| total += st.plan.slab;
    const big = try unpoisoned.alloc(allocator, u8, total);
    var big_owned = true;
    defer if (big_owned) unpoisoned.free(allocator, u8, big);
    var off: usize = 0;
    for (states) |*st| {
        st.slab = big[off..][0..st.plan.slab];
        off += st.plan.slab;
    }

    // 5. parse
    var parse_work: wp.Work = .{ .run = wp.typed(ChunkJob, parseChunk), .ctx = &cj, .n = nc };
    pool.run(&parse_work);
    for (states) |*st| if (!st.ok) {
        // Every chunk's state lives in the slab block, the last allocation
        // from `allocator`: freeing it frees all (on an arena, in place).
        fallback.* = .chunk_failed;
        return null;
    };

    // 6. prefix sums + exact final arrays.
    var acc: Sizes = .{};
    for (states) |*st| {
        st.base = acc;
        const sz = sizesOf(&st.out);
        acc.nodes += sz.nodes;
        acc.roots += sz.roots;
        acc.child_ids += sz.child_ids;
        for (&acc.tables, sz.tables) |*x, y| x.* += y;
    }
    var result = ast.Ast.init(allocator);
    try allocFinals(allocator, &result, acc);
    // The slab block holds every chunk's owned atoms; the merged AST owns it.
    result.owned.appendAssumeCapacity(big);
    big_owned = false;

    // 7. merge
    var mj: MergeJob = .{ .states = states, .dst = &result };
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
fn sequential(allocator: Allocator, scratch: Allocator, t: Tape, opts: parser_mod.Options, diag: *?parser_mod.Diagnostic) ParseError!ast.Ast {
    var p = try Parser.initFromTape(allocator, scratch, t, opts);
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
    const fields = @typeInfo(PayloadTable).@"enum".field_names;
    var names: [fields.len - 1][]const u8 = undefined;
    var k: usize = 0;
    for (fields) |name| {
        if (std.mem.eql(u8, name, "none")) continue;
        names[k] = name;
        k += 1;
    }
    break :blk names;
};
const N_TABLES = TABLE_FIELDS.len;
comptime {
    // `Sizes.tables` is indexed by `@backingInt(PayloadTable)`: `.none` must be last.
    std.debug.assert(@backingInt(PayloadTable.none) == N_TABLES);
}

const Sizes = struct {
    nodes: u32 = 0,
    roots: u32 = 0,
    child_ids: u32 = 0,
    /// Indexed by `@backingInt(PayloadTable)`.
    tables: [N_TABLES]u32 = @splat(0),
};

fn sizesOf(tree: *const ast.Ast) Sizes {
    var s: Sizes = .{
        .nodes = @intCast(tree.nodes.items.len),
        .roots = @intCast(tree.root_ids.items.len),
        .child_ids = @intCast(tree.child_ids.items.len),
    };
    inline for (TABLE_FIELDS) |name| {
        s.tables[@backingInt(@field(PayloadTable, name))] = @intCast(@field(tree, name).items.len);
    }
    return s;
}

/// One chunk's reservations, from its tokens (`planChunk`). Each is an upper
/// bound on what `parseRangeAst` appends, so the parse never regrows a list
/// inside the slab: a regrow needs the old size again, more than the plan
/// leaves, and fails the chunk (the whole parse then runs sequentially).
const Plan = struct {
    /// Nodes, child ids and stack slots (`Parser.initRange`'s `cap`).
    cap: u32 = 0,
    /// Indexed by `@backingInt(PayloadTable)`.
    tables: [N_TABLES]u32 = @splat(0),
    owned: u32 = 0,
    roots: u32 = 0,
    /// `{}` and `#{}` literals inside others: the duplicate check's memo has
    /// room for each.
    nested: u32 = 0,
    /// Slab bytes: the reservations with their alignment padding, the atom
    /// copies, and slack. A multiple of 16.
    slab: usize = 0,
    /// False when no plan is made (a `%N` past `MAX_FN_PARAM`, `#(` nested
    /// past `MAX_FN_NEST`, or a count past u32): the parse runs sequentially.
    fits: bool = true,
};

/// Per-chunk state; a worker touches only its own entry.
const ChunkState = struct {
    plan: Plan,
    slab: []u8,
    /// Valid iff `ok`. Never `deinit` it: its storage is slab-owned, and its
    /// allocator points at a dead worker-stack FBA.
    out: ast.Ast,
    ok: bool,
    /// Per-table bases in the merged AST (prefix sums).
    base: Sizes,
};

const ChunkJob = struct {
    t: Tape,
    /// The bracket-pair table: the closer of each `#(` for `planChunk`.
    pairs: []const u32,
    opts: parser_mod.Options,
    chunks: []const chunker.Range,
    states: []ChunkState,
};

fn tagCount(counts: []const u32, comptime tags: []const TokenTag) u32 {
    var s: u32 = 0;
    inline for (tags) |tg| s += counts[@backingInt(tg)];
    return s;
}

/// Tags whose lexeme the parser may copy into the tree (`Parser.atom`,
/// `unescape`, a big int's digits): each copy is at most its token's span,
/// but for a big int's (`BIG_INT_BYTES`).
const ATOM_TAGS = [_]TokenTag{ .symbol, .keyword, .auto_keyword, .string, .regex, .tagged_literal, .namespaced_map, .integer, .float };
const IS_ATOM = blk: {
    var lut: [std.enums.values(TokenTag).len]bool = @splat(false);
    for (ATOM_TAGS) |tg| lut[@backingInt(tg)] = true;
    break :blk lut;
};

/// Largest `%N` a plan covers in one `#(`: the reader's bound. A chunk with
/// a larger one runs sequentially, where the parser rejects it (clz#583).
/// Bounds the plan's arithmetic and its reservations.
const MAX_FN_PARAM: u32 = parser_mod.MAX_FN_ARG;
/// Slab bytes per synthesized parameter name (`p3__120#`, `rest__120#`).
const PARAM_BYTES: usize = parser_mod.FN_ARG_NAME_MAX;
/// Slab bytes per chunk past the planned ones: transient growth, such as a
/// ratio's reduced digits growing in `allocPrint` before it shrinks them.
const CHUNK_SLACK: usize = 1024;

/// Bytes of the shortest integer without an `N` that may overflow an i64:
/// `36r` and 13 digits, since 36^12 < 2^63.
const MIN_BIG_INT: usize = 16;
/// Slab bytes per possible big int past its token's: the decimal text of a
/// 128-bit magnitude has up to 39 digits and a sign, more than a hexadecimal
/// or radix token.
const BIG_INT_BYTES: usize = 40;

/// `n` as a u32, or 0 with `fits` cleared.
fn narrow(n: u64, fits: *bool) u32 {
    return std.math.cast(u32, n) orelse {
        fits.* = false;
        return 0;
    };
}

/// The parameter count `Parser.parseFnLiteralAst` derives from symbol `lx`
/// inside a `#(`: `%` is 1, `%N` is N (`MAX_FN_PARAM + 1` for any N past the
/// bound), anything else (`%&` included) 0.
fn fnParam(lx: []const u8) u32 {
    if (lx.len == 1 and lx[0] == '%') return 1;
    return parser_mod.fnArgIndex(lx) orelse 0;
}

/// Bytes an FBA needs for `n` `T`s, alignment padding included.
fn reservation(comptime T: type, n: u32) usize {
    return @as(usize, n) * @sizeOf(T) + @alignOf(T) - 1;
}

/// The element type of `ast.Ast` field `name`.
fn Elem(comptime name: []const u8) type {
    return @typeInfo(@FieldType(ast.Ast, name).Slice).pointer.child;
}

fn setTable(pl: *Plan, comptime name: []const u8, n: u32) void {
    pl.tables[@backingInt(@field(PayloadTable, name))] = n;
}

/// Runs on a worker thread (or the caller). Writes only `states[ci]`; reads
/// the shared tape and pair table. O(chunk tokens); reads lexemes only of
/// integers, floats and symbols, whose AST cost depends on them.
fn planChunk(job: *ChunkJob, ci: u32) void {
    const c = job.chunks[ci];
    const t = job.t;
    var counts: [std.enums.values(TokenTag).len]u32 = @splat(0);
    var ratios: u32 = 0; // integers with a `/`: a ratio, or a big int if it reduces
    var bigs: u32 = 0; // other `N`-suffixed or >= MIN_BIG_INT-byte integers: may overflow i64
    var big_decimals: u32 = 0; // `M`-suffixed floats
    var shims: u32 = 0; // `Object.` symbols: `(Object.)` adds a `clz/sentinel` symbol
    var atom_bytes: usize = 0;
    // The open `#(` literal: its closer and largest `%N` so far. A `#(`
    // inside one is an error, which the sequential parse reports.
    var open: ?struct { close: u32, max: u32 } = null;
    var params: u64 = 0; // Σ over `#(` of its synthesized `%N` count
    var fits = true;
    // Most tokens inside one `{}` / `#{}`: at least its key count, which
    // sizes the duplicate check's sort array (`dup_keys`). One literal's array is
    // live at a time and is the slab's last allocation, so the largest covers all.
    var max_keys: usize = 0;
    var nested: u32 = 0;
    var outermost_end: usize = c.lo; // of the last `{}` / `#{}` in no other
    for (c.lo..c.hi) |i| {
        const tag = t.tags[i];
        counts[@backingInt(tag)] += 1;
        if (tag == .lbrace or tag == .hash_set) {
            max_keys = @max(max_keys, job.pairs[i] - i - 1);
            if (i < outermost_end) nested += 1 else outermost_end = job.pairs[i];
        } else if (tag == .hash_fn) {
            if (open != null) fits = false else open = .{ .close = job.pairs[i], .max = 0 };
        } else if (open) |literal| {
            if (tag == .rparen and literal.close == i) {
                if (literal.max > MAX_FN_PARAM) fits = false;
                params += literal.max;
                open = null;
            }
        }
        if (!IS_ATOM[@backingInt(tag)]) continue;
        const lx = t.source[t.starts[i]..t.ends[i]];
        atom_bytes += lx.len;
        switch (tag) {
            .integer => if (std.mem.indexOfScalar(u8, lx, '/') != null) {
                ratios += 1;
            } else if (lx.len >= MIN_BIG_INT or lx[lx.len - 1] == 'N') {
                bigs += 1;
            },
            .float => big_decimals += @intFromBool(lx[lx.len - 1] == 'M'),
            .symbol => {
                shims += @intFromBool(std.mem.eql(u8, lx, "Object."));
                if (open) |*literal| literal.max = @max(literal.max, @min(fnParam(lx), MAX_FN_PARAM + 1));
            },
            else => {},
        }
    }
    const fns: u64 = counts[@backingInt(TokenTag.hash_fn)];
    const toks: u64 = c.hi - c.lo;

    // Nodes: one per token, plus what has no token of its own. A `#(` adds
    // its parameter symbols, `&` and the rest parameter, `fn*`, and the body,
    // parameter and `(fn* …)` collections, while its `#(` and `)` carry no
    // node: at most `%N + 4` past its two tokens. A tagged literal's token yields its tag
    // symbol and the literal. `(Object.)`'s extra symbol takes the node its
    // `)` leaves unused.
    var pl: Plan = .{
        .cap = narrow(toks + 1 + params + 4 * fns + counts[@backingInt(TokenTag.tagged_literal)], &fits),
        // A `#(` owns a name per parameter and one for its rest parameter.
        .owned = narrow(@as(u64, tagCount(&counts, &ATOM_TAGS)) + params + fns, &fits),
        // A top-level `#?@` splices any number of roots, at most one per token.
        .roots = narrow(@as(u64, c.items) + 16 + if (counts[@backingInt(TokenTag.hash_cond_splice)] > 0) toks else 0, &fits),
    };
    // `#()` adds `fn*`, `&`, the rest parameter and its `%N` parameters.
    const symbols = narrow(@as(u64, tagCount(&counts, &.{ .symbol, .tagged_literal, .namespaced_map })) + params + 3 * fns + shims, &fits);
    const ranges = narrow(@as(u64, tagCount(&counts, &.{ .lparen, .lbracket, .lbrace, .hash_set, .quote, .backtick, .unquote, .splice_unquote, .deref, .var_quote, .meta, .tagged_literal, .namespaced_map })) + 3 * fns, &fits);
    if (!fits) {
        job.states[ci] = .{ .plan = .{ .fits = false }, .slab = &.{}, .out = undefined, .ok = false, .base = .{} };
        return;
    }
    setTable(&pl, "integers", counts[@backingInt(TokenTag.integer)]);
    setTable(&pl, "floats", counts[@backingInt(TokenTag.float)]);
    setTable(&pl, "characters", counts[@backingInt(TokenTag.character)]);
    setTable(&pl, "booleans", tagCount(&counts, &.{ .kw_true, .kw_false }));
    setTable(&pl, "strings", counts[@backingInt(TokenTag.string)]);
    setTable(&pl, "regexes", counts[@backingInt(TokenTag.regex)]);
    setTable(&pl, "ratios", ratios);
    setTable(&pl, "big_ints", ratios + bigs);
    setTable(&pl, "big_decimals", big_decimals);
    setTable(&pl, "symbols", symbols);
    setTable(&pl, "keywords", tagCount(&counts, &.{ .keyword, .auto_keyword }));
    setTable(&pl, "ranges", ranges);

    // `params` <= `pl.cap`, a u32 here.
    var bytes: usize = CHUNK_SLACK + atom_bytes + BIG_INT_BYTES * @as(usize, bigs) + PARAM_BYTES * @as(usize, @intCast(params + fns));
    bytes += reservation(ast.Node, pl.cap) + 2 * reservation(ast.NodeId, pl.cap);
    inline for (TABLE_FIELDS) |name| bytes += reservation(Elem(name), pl.tables[@backingInt(@field(PayloadTable, name))]);
    bytes += reservation([]const u8, pl.owned) + reservation(ast.NodeId, pl.roots);
    pl.nested = dup_keys.memoEntries(nested, .{ .tagged_data = job.opts.tagged_data });
    bytes += dup_keys.scratchBytes(max_keys) + dup_keys.SCRATCH_ALIGN - 1;
    bytes += dup_keys.nestedBytes(nested, max_keys, .{ .tagged_data = job.opts.tagged_data });
    pl.slab = std.mem.alignForward(usize, bytes, 16);
    job.states[ci] = .{ .plan = pl, .slab = &.{}, .out = undefined, .ok = false, .base = .{} };
}

/// Exact capacity for `tree.<name>`, unpoisoned; false when the slab is exhausted.
fn reserve(a: Allocator, tree: *ast.Ast, comptime name: []const u8, n: u32) bool {
    unpoisoned.reserve(a, Elem(name), &@field(tree, name), n) catch return false;
    return true;
}

/// Runs on a worker thread (or the caller). Touches only its own slab and
/// `states[ci]`; reads the shared tape. On failure (slab exhausted, parse
/// error, overshoot) leaves `ok = false`; the slab needs no cleanup.
fn parseChunk(job: *ChunkJob, ci: u32) void {
    const st = &job.states[ci];
    const c = job.chunks[ci];
    const pl = st.plan;
    var fba = std.heap.FixedBufferAllocator.init(st.slab);
    const a = fba.allocator();

    var opts = job.opts;
    opts.max_depth = @min(opts.max_depth, MAX_CHUNK_DEPTH);
    var p = Parser.initRange(a, job.t, opts, c.lo, pl.cap) catch return;
    const tr = &p.tree;
    inline for (TABLE_FIELDS) |name| {
        if (!reserve(a, tr, name, pl.tables[@backingInt(@field(PayloadTable, name))])) return;
    }
    if (!reserve(a, tr, "owned", pl.owned)) return;
    if (!reserve(a, tr, "root_ids", pl.roots)) return;
    // Before the first sort array: the slab frees only what it handed out last.
    if (pl.nested > 0) p.key_hashes.ensureTotalCapacity(a, pl.nested) catch return;

    st.out = p.parseRangeAst(c.hi) catch return;
    st.ok = true;
}
// ---------------------------------------------------------------------------
// Merge

const MergeJob = struct {
    states: []const ChunkState,
    dst: *ast.Ast,
};

/// Runs on a worker thread (or the caller). Reads chunk `ci`'s tree and
/// writes only chunk `ci`'s disjoint slice [base, base + len) of each final
/// array; the final arrays are pre-sized, so nothing reallocates.
fn mergeChunk(job: *MergeJob, ci: u32) void {
    const s = &job.states[ci].out;
    const b = job.states[ci].base;
    const d = job.dst;

    const nb = b.nodes;
    for (s.nodes.items, d.nodes.items[nb..][0..s.nodes.items.len]) |nd, *out| {
        out.* = nd;
        const pt = ast.payloadTable(nd.tag);
        if (pt != .none) out.payload = nd.payload + b.tables[@backingInt(pt)];
    }
    for (s.root_ids.items, d.root_ids.items[b.roots..][0..s.root_ids.items.len]) |r, *out| out.* = r + nb;
    for (s.child_ids.items, d.child_ids.items[b.child_ids..][0..s.child_ids.items.len]) |r, *out| out.* = r + nb;
    const rb = b.tables[@backingInt(PayloadTable.ranges)];
    for (s.ranges.items, d.ranges.items[rb..][0..s.ranges.items.len]) |r, *out| out.* = .{ .start = r.start + b.child_ids, .len = r.len };
    inline for (TABLE_FIELDS) |name| {
        if (comptime std.mem.eql(u8, name, "ranges")) continue;
        const src_items = @field(s, name).items;
        const tb = b.tables[@backingInt(@field(PayloadTable, name))];
        @memcpy(@field(d, name).items[tb..][0..src_items.len], src_items);
    }
}

/// The merged AST's arrays, exactly sized to `acc` and unpoisoned (the merge
/// writes every element), plus one `owned` slot for the slab block. On OOM
/// frees what it allocated, last first, so an arena reclaims all of it.
fn allocFinals(allocator: Allocator, tree: *ast.Ast, acc: Sizes) Allocator.Error!void {
    errdefer freeFinals(allocator, tree);
    try allocExact(allocator, tree, "nodes", acc.nodes);
    try allocExact(allocator, tree, "root_ids", acc.roots);
    try allocExact(allocator, tree, "child_ids", acc.child_ids);
    inline for (TABLE_FIELDS) |name| {
        try allocExact(allocator, tree, name, acc.tables[@backingInt(@field(PayloadTable, name))]);
    }
    try unpoisoned.reserve(allocator, []const u8, &tree.owned, 1);
}

/// `allocFinals`' arrays, freed in reverse allocation order.
fn freeFinals(allocator: Allocator, tree: *ast.Ast) void {
    unpoisoned.deinitList(allocator, []const u8, &tree.owned);
    comptime var k = TABLE_FIELDS.len;
    inline while (k > 0) {
        k -= 1;
        unpoisoned.deinitList(allocator, Elem(TABLE_FIELDS[k]), &@field(tree, TABLE_FIELDS[k]));
    }
    unpoisoned.deinitList(allocator, ast.NodeId, &tree.child_ids);
    unpoisoned.deinitList(allocator, ast.NodeId, &tree.root_ids);
    unpoisoned.deinitList(allocator, ast.Node, &tree.nodes);
}

/// `tree.<name>` (empty) sized to exactly `n`, unpoisoned.
fn allocExact(allocator: Allocator, tree: *ast.Ast, comptime name: []const u8, n: u32) Allocator.Error!void {
    try unpoisoned.reserve(allocator, Elem(name), &@field(tree, name), n);
    @field(tree, name).items.len = n;
}
