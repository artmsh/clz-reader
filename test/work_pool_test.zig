//! WorkPool (clz#456 part 5): pre-spawned workers for the reader's parallel
//! phases. Every item runs exactly once; the generation counter survives more
//! than 2^16 runs; the pool is a try-lock; shutdown never hangs.
const std = @import("std");
const testing = std.testing;
const clz = @import("clz");
const wp = clz.work_pool;
const WorkPool = wp.WorkPool;
const Work = wp.Work;

const Counts = struct {
    slots: []u32,

    fn bump(self: *Counts, i: u32) void {
        self.slots[i] += 1;
    }
};

test "work_pool: every item of a run executes exactly once" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    try testing.expectEqual(@as(u32, 4), pool.parallelism());

    const slots = try a.alloc(u32, 1000);
    defer a.free(slots);
    @memset(slots, 0);
    var ctx: Counts = .{ .slots = slots };
    var w: Work = .{ .run = wp.typed(Counts, Counts.bump), .ctx = &ctx, .n = 1000 };

    try testing.expect(pool.tryAcquire());
    defer pool.release();
    pool.run(&w);
    for (slots) |c| try testing.expectEqual(@as(u32, 1), c);
    try testing.expectEqual(@as(u32, 1000), w.done.load(.acquire));
}

const Sum = struct {
    total: std.atomic.Value(u64) = .init(0),

    fn add(self: *Sum, _: u32) void {
        _ = self.total.fetchAdd(1, .monotonic);
    }
};

test "work_pool: 70,000 consecutive runs (generation wider than 16 bits)" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);

    var sum: Sum = .{};
    try testing.expect(pool.tryAcquire());
    defer pool.release();
    var r: u32 = 0;
    while (r < 70_000) : (r += 1) {
        var w: Work = .{ .run = wp.typed(Sum, Sum.add), .ctx = &sum, .n = 5 };
        pool.run(&w);
    }
    try testing.expectEqual(@as(u64, 350_000), sum.total.load(.monotonic));
    // White-box: a fresh pool starts at gen 0 and each non-empty run bumps it
    // once, so the claim word's gen field must hold 70,000 (> 2^16) unwrapped.
    try testing.expectEqual(@as(u64, 70_000), pool.state.load(.monotonic) >> 32);
}

test "work_pool: tryAcquire is a try-lock" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 1);
    defer pool.destroy(a);

    try testing.expect(pool.tryAcquire());
    try testing.expect(!pool.tryAcquire());
    pool.release();
    try testing.expect(pool.tryAcquire());
    pool.release();
}

fn tryFromOtherThread(pool: *WorkPool, out: *bool) void {
    out.* = pool.tryAcquire();
}

test "work_pool: a second thread gets busy while the pool is held" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 2);
    defer pool.destroy(a);

    try testing.expect(pool.tryAcquire());
    var got = true;
    const th = try std.Thread.spawn(.{}, tryFromOtherThread, .{ pool, &got });
    th.join();
    try testing.expect(!got);
    pool.release();
}

test "work_pool: destroy right after create joins (100x)" {
    const a = testing.allocator;
    var k: u32 = 0;
    while (k < 100) : (k += 1) {
        const pool = try WorkPool.create(a, 3);
        pool.destroy(a);
    }
}

/// Waits (bounded) until every worker is parked in `cond.wait`.
fn waitAllAsleep(pool: *WorkPool) !void {
    const deadline = clz.compat.nanoTimestamp() + 5 * std.time.ns_per_s;
    while (pool.sleepers.load(.monotonic) < pool.threads.len) {
        if (clz.compat.nanoTimestamp() > deadline) return error.WorkersNeverSlept;
        clz.compat.sleepNs(std.time.ns_per_ms);
    }
}

/// Every item blocks until all `p` items have started, so the run completes
/// only if `p` distinct threads each hold one item at the same time. Bounded:
/// on timeout the item records failure and returns instead of hanging.
const Rendezvous = struct {
    p: u32,
    arrived: std.atomic.Value(u32) = .init(0),
    timed_out: std.atomic.Value(bool) = .init(false),

    fn meet(self: *Rendezvous, _: u32) void {
        _ = self.arrived.fetchAdd(1, .acq_rel);
        const deadline = clz.compat.nanoTimestamp() + 5 * std.time.ns_per_s;
        while (self.arrived.load(.acquire) < self.p) {
            if (clz.compat.nanoTimestamp() > deadline) {
                self.timed_out.store(true, .monotonic);
                return;
            }
            std.atomic.spinLoopHint();
        }
    }
};

test "work_pool: sleeping workers wake and all threads run items concurrently" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    try waitAllAsleep(pool);

    try testing.expect(pool.tryAcquire());
    defer pool.release();
    var round: u32 = 0;
    while (round < 3) : (round += 1) {
        var rv: Rendezvous = .{ .p = pool.parallelism() };
        var w: Work = .{ .run = wp.typed(Rendezvous, Rendezvous.meet), .ctx = &rv, .n = rv.p };
        pool.run(&w);
        try testing.expect(!rv.timed_out.load(.monotonic));
        try testing.expectEqual(rv.p, rv.arrived.load(.monotonic));
        try waitAllAsleep(pool); // next round wakes from sleep again
    }
}

test "work_pool: destroy reaches sleeping workers (10x)" {
    const a = testing.allocator;
    var k: u32 = 0;
    while (k < 10) : (k += 1) {
        const pool = try WorkPool.create(a, 3);
        defer pool.destroy(a);
        try waitAllAsleep(pool);
    }
}

test "work_pool: run with n = 0 returns immediately" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);

    var sum: Sum = .{};
    var w: Work = .{ .run = wp.typed(Sum, Sum.add), .ctx = &sum, .n = 0 };
    try testing.expect(pool.tryAcquire());
    defer pool.release();
    pool.run(&w);
    try testing.expectEqual(@as(u64, 0), sum.total.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), w.done.load(.acquire));
}

test "work_pool: zero workers runs everything on the caller" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 0);
    defer pool.destroy(a);
    try testing.expectEqual(@as(u32, 1), pool.parallelism());

    var sum: Sum = .{};
    var w: Work = .{ .run = wp.typed(Sum, Sum.add), .ctx = &sum, .n = 17 };
    try testing.expect(pool.tryAcquire());
    defer pool.release();
    pool.run(&w);
    try testing.expectEqual(@as(u64, 17), sum.total.load(.monotonic));
}

test "work_pool: defaultWorkers is min(cpus, 10) - 1" {
    const cpus = std.Thread.getCpuCount() catch 1;
    const want: u32 = @intCast(@min(@max(cpus, 1), 10) - 1);
    try testing.expectEqual(want, wp.defaultWorkers());
}

test "LazyWorkPool: a finite RLIMIT_AS keeps it off for good; otherwise created once" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const saved = try std.posix.getrlimit(.AS);
    if (saved.cur != std.posix.RLIM.INFINITY or wp.defaultWorkers() == 0) return error.SkipZigTest;
    var off = wp.LazyWorkPool.init(testing.allocator);
    defer off.deinit();
    {
        // A huge but finite soft limit: harmless, and enough to turn it off.
        try std.posix.setrlimit(.AS, .{ .cur = @as(std.posix.rlim_t, 1) << 60, .max = saved.max });
        defer std.posix.setrlimit(.AS, saved) catch unreachable; // raising cur back to max is always permitted
        try testing.expect(wp.addressSpaceLimited());
        try testing.expect(off.get() == null);
    }
    try testing.expect(!wp.addressSpaceLimited());
    try testing.expect(off.get() == null); // remembered: not retried
    try testing.expect(off.peek() == null);
    var lp = wp.LazyWorkPool.init(testing.allocator);
    defer lp.deinit();
    try testing.expect(lp.peek() == null);
    const p = lp.get() orelse return error.TestExpectedPool;
    try testing.expect(lp.get().? == p);
}
