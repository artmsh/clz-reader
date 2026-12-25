//! WorkPool (clz#456 part 5): pre-spawned workers for the reader's parallel
//! phases. Every item runs exactly once; the generation counter survives more
//! than 2^16 runs; the pool is a try-lock; shutdown never hangs; a caller
//! waiting on a slow worker parks, and no wakeup is lost (clz#474).
const std = @import("std");
const testing = std.testing;
const reader = @import("clz_reader");
const os = @import("os_lib.zig");
const wp = reader.work_pool;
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
    var wd: Watchdog = .{ .pool = pool };
    try wd.start();
    defer wd.stop();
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
    var wd: Watchdog = .{ .pool = pool };
    try wd.start();
    defer wd.stop();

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

/// Turns a hung `run` into a test failure instead of a CI hang (clz#474).
/// - Lost wakeup: the in-flight run's items are all counted (`n`, set by the
///   holder; 0 = not tracked) while its caller stays parked for over 5 s.
///   The last finisher saw `PARKED` and should have woken it. Recorded in
///   `lost`, and the caller is woken so the test can fail.
/// - Stall: neither `state` nor `done` changes for 30 s. Panics: the run
///   cannot be rescued and the test binary must not hang.
const Watchdog = struct {
    pool: *WorkPool,
    n: std.atomic.Value(u32) = .init(0),
    lost: std.atomic.Value(u32) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(self: *Watchdog) !void {
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
    }

    fn stop(self: *Watchdog) void {
        self.stopping.store(true, .release);
        if (self.thread) |th| th.join();
    }

    fn loop(self: *Watchdog) void {
        var last_state = self.pool.state.load(.acquire);
        var last_done = self.pool.done.load(.acquire);
        var since = os.nanoTimestamp();
        while (!self.stopping.load(.acquire)) {
            os.sleepNs(10 * std.time.ns_per_ms);
            const now = os.nanoTimestamp();
            const st = self.pool.state.load(.acquire);
            const d = self.pool.done.load(.acquire);
            if (st != last_state or d != last_done) {
                last_state = st;
                last_done = d;
                since = now;
                continue;
            }
            const n = self.n.load(.acquire);
            if (n != 0 and d == (n | wp.PARKED) and now - since > 5 * std.time.ns_per_s) {
                _ = self.lost.fetchAdd(1, .monotonic);
                testing.io.futexWake(u32, &self.pool.done.raw, 1);
                since = now;
            }
            if (now - since > 30 * std.time.ns_per_s) {
                std.debug.print("work_pool watchdog: state {x} done {x} frozen 30 s\n", .{ st, d });
                @panic("work_pool: a run made no progress for 30 s");
            }
        }
    }
};

/// Waits (bounded) until every worker is parked in `cond.wait`.
fn waitAllAsleep(pool: *WorkPool) !void {
    const deadline = os.nanoTimestamp() + 5 * std.time.ns_per_s;
    while (pool.sleepers.load(.monotonic) < pool.threads.len) {
        if (os.nanoTimestamp() > deadline) return error.WorkersNeverSlept;
        os.sleepNs(std.time.ns_per_ms);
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
        const deadline = os.nanoTimestamp() + 5 * std.time.ns_per_s;
        while (self.arrived.load(.acquire) < self.p) {
            if (os.nanoTimestamp() > deadline) {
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
    var wd: Watchdog = .{ .pool = pool };
    try wd.start();
    defer wd.stop();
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

var starts: std.atomic.Value(u32) = .init(0);

fn countStart() void {
    _ = starts.fetchAdd(1, .monotonic);
}

test "work_pool: on_start runs once on every worker, also through a lazy pool" {
    const a = testing.allocator;
    starts.store(0, .monotonic);
    const pool = try WorkPool.createWith(a, 3, countStart);
    // `destroy` joins the workers, and each ran the hook on entry.
    pool.destroy(a);
    try testing.expectEqual(@as(u32, 3), starts.load(.monotonic));

    starts.store(0, .monotonic);
    var lp = wp.LazyWorkPool.init(a, countStart);
    const created = lp.get() != null;
    lp.deinit();
    try testing.expectEqual(if (created) wp.defaultWorkers() else 0, starts.load(.monotonic));
}

test "LazyWorkPool: created once, even under a finite RLIMIT_AS" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const saved = try std.posix.getrlimit(.AS);
    if (saved.cur != std.posix.RLIM.INFINITY or wp.defaultWorkers() == 0) return error.SkipZigTest;
    var lp = wp.LazyWorkPool.init(testing.allocator, null);
    defer lp.deinit();
    try testing.expect(lp.peek() == null);
    {
        // A huge but finite soft limit used to turn the pool off (clz#476).
        try std.posix.setrlimit(.AS, .{ .cur = @as(std.posix.rlim_t, 1) << 60, .max = saved.max });
        defer std.posix.setrlimit(.AS, saved) catch unreachable; // raising cur back to max is always permitted
        const p = lp.get() orelse return error.TestExpectedPool;
        try testing.expect(lp.get().? == p);
        try testing.expect(lp.peek().? == p);
    }
}

// --- clz#474: the caller parks instead of spinning on a slow worker --------

fn threadCpuNs() u64 {
    var ts: std.c.timespec = undefined;
    std.debug.assert(std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) == 0);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Every item sleeps `short_ns`, except the first item a worker (not the
/// caller) runs, which sleeps `long_ns`: a worker descheduled mid-item. The
/// caller finishes its own items long before that one.
const SlowWorker = struct {
    caller: std.Thread.Id,
    short_ns: u64,
    long_ns: u64,
    long_taken: std.atomic.Value(bool) = .init(false),
    worker_items: std.atomic.Value(u32) = .init(0),

    fn item(self: *SlowWorker, _: u32) void {
        if (std.Thread.getCurrentId() != self.caller) {
            _ = self.worker_items.fetchAdd(1, .monotonic);
            if (self.long_taken.cmpxchgStrong(false, true, .monotonic, .monotonic) == null) {
                os.sleepNs(self.long_ns);
                return;
            }
        }
        os.sleepNs(self.short_ns);
    }
};

test "work_pool: a caller waiting on a slow worker parks instead of spinning" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    var wd: Watchdog = .{ .pool = pool };
    try wd.start();
    defer wd.stop();
    try testing.expect(pool.tryAcquire());
    defer pool.release();

    const long_ns: u64 = 100 * std.time.ns_per_ms;
    var sw: SlowWorker = .{ .caller = std.Thread.getCurrentId(), .short_ns = std.time.ns_per_ms, .long_ns = long_ns };
    var w: Work = .{ .run = wp.typed(SlowWorker, SlowWorker.item), .ctx = &sw, .n = 4 * pool.parallelism() };
    const t0 = os.nanoTimestamp();
    const c0 = threadCpuNs();
    pool.run(&w);
    const cpu = threadCpuNs() - c0;
    const wall: u64 = @intCast(os.nanoTimestamp() - t0);

    try testing.expect(sw.long_taken.load(.monotonic));
    try testing.expect(sw.worker_items.load(.monotonic) > 0);
    try testing.expect(wall >= long_ns);
    // A spinning caller burns ~the whole 100 ms wait; a parked one burns the
    // bounded spin (< 1 ms) plus its own short items' bookkeeping.
    if (cpu * 4 >= long_ns) {
        std.debug.print("caller cpu {d} us over a {d} us run\n", .{ cpu / 1000, wall / 1000 });
        return error.CallerSpun;
    }
}

// --- clz#474: park/wake stress with a lost-wakeup watchdog -----------------

fn mix(x0: u64) u64 {
    var x = x0 +% 0x9E3779B97F4A7C15;
    x = (x ^ (x >> 30)) *% 0xBF58476D1CE4E5B9;
    x = (x ^ (x >> 27)) *% 0x94D049BB133111EB;
    return x ^ (x >> 31);
}

/// Items count their own runs, then idle for a per-(run, item) pseudo-random
/// time: none, a busy spin, or a sleep (a descheduled worker), sized around
/// the pool's `wait_spin` so the last item lands on both sides of the park.
const Jitter = struct {
    seed: u64,
    run_ix: u64 = 0,
    spin_max: u32 = 1,
    counts: []std.atomic.Value(u32),

    fn item(self: *Jitter, i: u32) void {
        _ = self.counts[i].fetchAdd(1, .monotonic);
        const r = mix(self.seed ^ (self.run_ix << 20) ^ i);
        switch (r % 4) {
            0 => {},
            1, 2 => {
                var k: u32 = @intCast((r >> 8) % self.spin_max);
                while (k > 0) : (k -= 1) std.atomic.spinLoopHint();
            },
            else => os.sleepNs(((r >> 8) % 200) * std.time.ns_per_us),
        }
    }
};

test "work_pool: park/wake stress, no lost wakeup (watchdog)" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 5);
    defer pool.destroy(a);
    const p = pool.parallelism();

    const max_n: u32 = 200;
    const counts = try a.alloc(std.atomic.Value(u32), max_n);
    defer a.free(counts);
    const seed: u64 = @truncate(@as(u128, @bitCast(@as(i128, os.nanoTimestamp()))));
    errdefer std.debug.print("work_pool stress seed = {d}\n", .{seed});

    var wd: Watchdog = .{ .pool = pool };
    try wd.start();
    defer wd.stop();

    try testing.expect(pool.tryAcquire());
    defer pool.release();
    const spins = [_]u32{ 0, 1, 64, 2048, wp.WAIT_SPIN };
    const ns = [_]u32{ 1, 2, p - 1, p, p + 1, 3 * p, max_n };
    var jt: Jitter = .{ .seed = seed, .counts = counts };
    var total: u64 = 0;
    var rep: u32 = 0;
    while (rep < 40) : (rep += 1) {
        for (spins) |sp| {
            pool.wait_spin = sp;
            jt.spin_max = @max(1, 2 * sp);
            for (ns) |n| {
                for (counts[0..n]) |*c| c.store(0, .monotonic);
                wd.n.store(n, .release);
                var w: Work = .{ .run = wp.typed(Jitter, Jitter.item), .ctx = &jt, .n = n };
                pool.run(&w);
                wd.n.store(0, .release); // no run in flight
                total += 1;
                jt.run_ix = total;
                if (wd.lost.load(.monotonic) != 0) return error.LostWakeup;
                for (counts[0..n]) |*c| try testing.expectEqual(@as(u32, 1), c.load(.monotonic));
            }
        }
    }
    try testing.expectEqual(@as(u32, 0), wd.lost.load(.monotonic));
    // The park path must actually run: a green stress that never parked
    // proves nothing. wait_spin 0 parks whenever the caller is not last.
    try testing.expect(pool.parks * 5 >= total);
}

// --- clz#474: holders on short-lived threads race the main thread ----------

const Racer = struct {
    pool: *WorkPool,
    wd: *Watchdog,
    iters: u32,
    seed: u64,
    pooled: u32 = 0,
    sequential: u32 = 0,
    failed: bool = false,

    fn go(self: *Racer) void {
        var counts: [64]std.atomic.Value(u32) = undefined;
        var jt: Jitter = .{ .seed = self.seed, .spin_max = 256, .counts = &counts };
        var k: u32 = 0;
        while (k < self.iters and self.wd.lost.load(.monotonic) == 0) : (k += 1) {
            const n: u32 = 1 + @as(u32, @intCast(mix(self.seed ^ k) % counts.len));
            for (counts[0..n]) |*c| c.store(0, .monotonic);
            jt.run_ix = k;
            if (self.pool.tryAcquire()) {
                self.wd.n.store(n, .release); // holder-only, like the run
                var w: Work = .{ .run = wp.typed(Jitter, Jitter.item), .ctx = &jt, .n = n };
                self.pool.run(&w);
                self.wd.n.store(0, .release); // no run in flight
                self.pool.release();
                self.pooled += 1;
            } else {
                for (0..n) |i| jt.item(@intCast(i));
                self.sequential += 1;
            }
            for (counts[0..n]) |*c| {
                if (c.load(.monotonic) != 1) self.failed = true;
            }
        }
    }
};

test "work_pool: holders on exiting threads race the main thread (parking)" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    pool.wait_spin = 0; // every non-last caller parks

    var wd: Watchdog = .{ .pool = pool };
    try wd.start();
    defer wd.stop();

    var main_racer: Racer = .{ .pool = pool, .wd = &wd, .iters = 50, .seed = 1 };
    var pooled: u32 = 0;
    var wave: u32 = 0;
    // Waves of short-lived "socket handler" threads: each exits right after
    // its last run, while the main thread keeps taking the pool.
    while (wave < 8) : (wave += 1) {
        var racers: [4]Racer = undefined;
        var threads: [4]std.Thread = undefined;
        for (&racers, &threads, 0..) |*r, *th, i| {
            r.* = .{ .pool = pool, .wd = &wd, .iters = 50, .seed = @as(u64, 100) * wave + i + 2 };
            th.* = try std.Thread.spawn(.{}, Racer.go, .{r});
        }
        main_racer.go();
        for (threads) |th| th.join();
        for (racers) |r| {
            try testing.expect(!r.failed);
            pooled += r.pooled;
        }
    }
    try testing.expect(!main_racer.failed);
    pooled += main_racer.pooled;
    try testing.expectEqual(@as(u32, 0), wd.lost.load(.monotonic));
    try testing.expect(pooled > 0);
    try testing.expect(pool.parks > 0);
}

// --- clz#474: `done` orderings publish item writes to the caller ------------

/// Items write a per-run stamp with plain stores; only `done`'s acquire side
/// makes them visible to the caller after `run`.
const Stamp = struct {
    slots: []u64,
    stamp: u64 = 0,

    fn item(self: *Stamp, i: u32) void {
        self.slots[i] = self.stamp;
    }
};

const Alternator = struct {
    pool: *WorkPool,
    wd: *Watchdog,
    id: u64,
    runs: u32,
    bad: u32 = 0,

    fn go(self: *Alternator) void {
        var slots: [16]u64 = undefined;
        var st: Stamp = .{ .slots = &slots };
        const p = self.pool.parallelism();
        var k: u32 = 0;
        while (k < self.runs and self.wd.lost.load(.monotonic) == 0) : (k += 1) {
            while (!self.pool.tryAcquire()) std.atomic.spinLoopHint();
            const n: u32 = 1 + (k % (p + 1));
            st.stamp = (self.id << 32) | k;
            self.wd.n.store(n, .release); // holder-only, like the run
            var w: Work = .{ .run = wp.typed(Stamp, Stamp.item), .ctx = &st, .n = n };
            self.pool.run(&w);
            self.wd.n.store(0, .release); // no run in flight
            self.pool.release();
            for (slots[0..n]) |v| {
                if (v != st.stamp) self.bad += 1;
            }
        }
    }
};

// Catches a weakened `done` ordering (the caller's `fetchOr(PARKED)` or its
// loads at `.monotonic`): the caller then reads stale stamps. It bites only on
// weakly ordered CPUs (aarch64); on x86 every locked RMW and plain load is
// already acquire, so the orderings are indistinguishable there. Detection is
// probabilistic. With the three caller sites weakened, an M5 failed 8 of 10
// ReleaseSafe runs at this run count (1e5), against 3 of 10 at 5e4. Debug
// catches it less often, and less often still on a busy host.
test "work_pool: item writes are visible to alternating parked holders" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    pool.wait_spin = 0; // every non-last caller parks
    var wd: Watchdog = .{ .pool = pool };
    try wd.start();
    defer wd.stop();

    var other: Alternator = .{ .pool = pool, .wd = &wd, .id = 2, .runs = 50_000 };
    const th = try std.Thread.spawn(.{}, Alternator.go, .{&other});
    var me: Alternator = .{ .pool = pool, .wd = &wd, .id = 1, .runs = 50_000 };
    me.go();
    th.join();
    try testing.expectEqual(@as(u32, 0), wd.lost.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), me.bad + other.bad);
}

test "work_pool: 65,535 items, the most one run takes, each run once, and so in the runs after it" {
    const a = testing.allocator;
    const pool = try WorkPool.create(a, 3);
    defer pool.destroy(a);
    var wd: Watchdog = .{ .pool = pool };
    try wd.start();
    defer wd.stop();
    const slots = try a.alloc(u32, 65_535);
    defer a.free(slots);
    try testing.expect(pool.tryAcquire());
    defer pool.release();
    for ([_]u32{ 65_535, 1, 0, 65_535, 2 }) |n| {
        @memset(slots, 0);
        var ctx: Counts = .{ .slots = slots };
        var w: Work = .{ .run = wp.typed(Counts, Counts.bump), .ctx = &ctx, .n = n };
        pool.run(&w);
        for (slots, 0..) |c, i| try testing.expectEqual(@as(u32, @intFromBool(i < n)), c);
    }
}

const LazyRace = struct {
    lazy: *wp.LazyWorkPool,
    ready: *std.atomic.Value(u32),
    got: ?*WorkPool = null,

    fn go(self: *LazyRace) void {
        _ = self.ready.fetchAdd(1, .acq_rel);
        while (self.ready.load(.acquire) < 8) std.atomic.spinLoopHint();
        self.got = self.lazy.get();
    }
};

test "LazyWorkPool: eight threads that ask first at once get one pool" {
    if (wp.defaultWorkers() == 0) return error.SkipZigTest;
    for (0..20) |_| {
        // A second pool would be lost, and the testing allocator says so.
        var lazy: wp.LazyWorkPool = .init(testing.allocator, null);
        defer lazy.deinit();
        var ready: std.atomic.Value(u32) = .init(0);
        var racers: [8]LazyRace = @splat(.{ .lazy = &lazy, .ready = &ready });
        var threads: [8]std.Thread = undefined;
        for (&racers, &threads) |*r, *th| th.* = try std.Thread.spawn(.{}, LazyRace.go, .{r});
        for (threads) |th| th.join();
        for (racers) |r| {
            try testing.expect(r.got != null);
            try testing.expectEqual(lazy.peek(), r.got);
        }
    }
}

test "LazyWorkPool: a creation that runs out of memory is not tried again" {
    if (wp.defaultWorkers() == 0) return error.SkipZigTest;
    const alloc_lib = @import("alloc_lib.zig");
    for (0..2) |at| {
        // Memory is back after the one failure.
        var fail: alloc_lib.FailAt = .{ .at = at };
        var lazy: wp.LazyWorkPool = .init(fail.allocator(), null);
        defer lazy.deinit();
        try testing.expectEqual(null, lazy.get());
        try testing.expect(fail.induced);
        const asked = fail.index;
        try testing.expectEqual(null, lazy.get());
        try testing.expectEqual(null, lazy.peek());
        try testing.expectEqual(asked, fail.index);
    }
}

test "work_pool: a creation that runs out of memory frees what it had" {
    const alloc_lib = @import("alloc_lib.zig");
    var at: usize = 0;
    while (true) : (at += 1) {
        // Over the testing allocator, which finds the leaks.
        var fail: alloc_lib.FailAt = .{ .at = at };
        const pool = WorkPool.create(fail.allocator(), 3) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            try testing.expect(fail.induced);
            continue;
        };
        pool.destroy(fail.allocator());
        if (!fail.induced) break;
    }
    try testing.expect(at >= 1);
}
