//! Pre-spawned worker threads for the reader's parallel phases (clz#456 part 5,
//! spec §3). One pool per session; `run` hands an index space [0, n) to the
//! workers plus the calling thread and returns when every item is done.
const std = @import("std");
const Allocator = std.mem.Allocator;
const sync = @import("sync.zig");

/// Idle-worker spin iterations before sleeping on the condition. The spike
/// measured spin 100–20000 within noise; short spin keeps idle sessions off-CPU.
const SPIN: u32 = 2000;

/// Whether this target can run a `WorkPool`: the claim word is a 64-bit atomic,
/// which 32-bit targets (the linux-armv7 dist build) lack. Where false, callers
/// must not reference the pool's methods — `LazyWorkPool.get` returns null and
/// `par_parse` parses sequentially, both comptime-gated so the u64 atomics are
/// never analysed.
pub const SUPPORTED = @bitSizeOf(usize) >= 64;

/// Largest item count one `run` can dispatch (the `n` field of the claim word).
const MAX_ITEMS: u32 = 0xFFFF;

/// Caller wait-spin iterations before parking on the `done` futex (clz#474).
/// Iterations, not time, so the budget's length depends on the CPU's spin
/// hint:
/// - Apple M5 (`isb`): ~8 ns per iteration on a P core, ~19 ns on an E core,
///   so ~0.3–0.6 ms. On the #490 E2E corpus (400 runs) the caller waited at
///   most 22k iterations after its last item (p99 18k): unloaded reads do not
///   park and pay no wake syscall.
/// - x86 Haswell (`pause`, i7-4870HQ): ~3.6 ns per iteration, so ~120 µs.
///   Unloaded reads park in ~12% of runs (59 parks per 100 reads); the E2E
///   cost was not measurable. Short budget: more parks, not long spins.
/// - x86 Skylake and later: `pause` is ~140 cycles, so ~1.3–1.5 ms per run
///   (not measured).
/// Under oversubscription the caller burns at most the budget per `run`, not
/// the descheduled worker's whole timeslice.
pub const WAIT_SPIN: u32 = 1 << 15;

/// `WorkPool.done` bit: the caller is parked (or about to park) on the futex.
pub const PARKED: u32 = 1 << 31;

/// Worker stack size (clz#476). Every job is shallow except the chunk parse,
/// whose recursion `par_parse.MAX_CHUNK_DEPTH` bounds (checked there against
/// this size). Small, so nine idle workers reserve 18 MiB of address space
/// rather than 144 MiB at the 16 MiB default: the pool stays on under a
/// finite `RLIMIT_AS` (Linux `clz --max-memory`).
pub const STACK_SIZE: usize = 2 << 20;

/// Runs on every worker thread before it takes work: the owner's scheduling
/// policy (a QoS class, affinity, a thread name). Workers otherwise inherit
/// whatever the thread that created the pool had, and a lazy pool's creator is
/// whichever caller came first. Must not touch the pool.
pub const WorkerStart = *const fn () void;

/// Work item runner: `run(ctx, i)` for every i in [0, n). The caller owns
/// the `Work` and it must outlive `run`.
pub const Work = struct {
    run: *const fn (ctx: *anyopaque, i: u32) void,
    ctx: *anyopaque,
    n: u32,
};

/// Adapts `fn (*Ctx, u32) void` to `Work.run`.
pub fn typed(comptime Ctx: type, comptime f: fn (*Ctx, u32) void) *const fn (*anyopaque, u32) void {
    return struct {
        fn call(ctx: *anyopaque, i: u32) void {
            // Safety: ctx was created from a `*Ctx` by the same `typed`
            // instantiation's caller.
            f(@ptrCast(@alignCast(ctx)), i);
        }
    }.call;
}

/// `min(cpus, 10) - 1`, at least 0: the worker count for a pool whose total
/// parallelism (workers + caller) is `min(cpus, 10)`.
pub fn defaultWorkers() u32 {
    const cpus = std.Thread.getCpuCount() catch 1;
    return @intCast(@min(@max(cpus, 1), 10) - 1);
}

/// Pre-spawned workers for the reader's parallel phases. Session-owned; not
/// reentrant: callers take it with `tryAcquire` and fall back to sequential
/// work on `false`.
///
/// Dispatch: items are claimed by CAS on one packed word
/// `state = gen:32 | n:16 | next:16`. A late worker from an old generation can
/// never claim (its CAS compares against a word carrying its stale `gen`, which
/// no longer matches), and a successful claim of item i < n pins the
/// generation's `work` (the caller is still waiting for item i). `run`
/// therefore waits only for its items, not for every worker to wake: a
/// descheduled idle worker cannot stall it.
///
/// Idle: workers spin `SPIN` iterations on `state`, then sleep on `cond`.
///
/// Completion: the caller claims items too, then waits for the rest by
/// spinning `wait_spin` iterations on `done` and parking on it as a futex
/// (clz#474). The futex word is the pool's, not the caller's: a last finisher
/// can be descheduled between its count and its wake while the caller returns,
/// releases the pool and (a socket handler) exits; its late wake then lands on
/// the pool, which outlives every worker, as a spurious wake of a later run.
///
/// Synchronization:
/// - `state`: generation publish is a release store (under `mutex`); claims
///   are acq_rel CAS. Acquiring a generation's word makes `work` (written
///   before the publish) visible.
/// - `work`: written only by the holder in `run`, before publishing the new
///   generation; read only by a thread that has just claimed an item of that
///   generation. The next `run` cannot overwrite it before that item's
///   release `done.fetchAdd`, which the caller's `waitDone` acquires.
/// - `mutex` guards the sleep/wake handshake: `sleepers` changes only under
///   the mutex, and `run` stores `state` and reads `sleepers` under it, so a
///   worker about to wait cannot be missed (no lost wakeup).
/// - `done`: low bits count the current generation's finished items; `PARKED`
///   says the caller is parked. Reset by the holder in `run` before the release
///   publish of `state`, so every claim of the new generation counts from 0;
///   every count of the previous generation landed before its `waitDone`
///   returned. Each item counts with a release `fetchAdd` after its last touch
///   of `work`. The caller reads it with acquire loads and an acquire
///   `fetchOr(PARKED)`; the final value comes from the last RMW, which is in
///   the release sequence of every item's `fetchAdd`, so all items' writes are
///   visible when `run` returns. Both sides are RMWs on one word, so they are
///   totally ordered: the last item's `fetchAdd` either precedes the `fetchOr`
///   (which then returns count == n: no park) or follows it (it sees `PARKED`
///   and wakes). The futex wait compares `done` with the parked value
///   atomically in the kernel, so a wake between `fetchOr` and the wait makes
///   the wait return at once. No lost wakeup.
/// - `shutdown`: set under `mutex` by `destroy`, then broadcast.
/// - `in_use`: try-lock over `run`; acquire on take, release on give back.
pub const WorkPool = struct {
    threads: []std.Thread,
    mutex: sync.Mutex = .{},
    cond: sync.Condition = .{},
    state: std.atomic.Value(u64) = .init(0),
    work: ?*Work = null,
    done: std.atomic.Value(u32) = .init(0),
    /// Caller spin before parking; tests lower it to force the park path.
    wait_spin: u32 = WAIT_SPIN,
    /// Runs whose caller reached the futex wait. Holder-only (the `in_use`
    /// try-lock orders successive holders); for tests and diagnostics.
    parks: u64 = 0,
    sleepers: std.atomic.Value(u32) = .init(0),
    /// Immutable after `createWith`; read by each worker once, on entry.
    on_start: ?WorkerStart = null,
    shutdown: std.atomic.Value(bool) = .init(false),
    in_use: std.atomic.Value(bool) = .init(false),

    inline fn genOf(st: u64) u32 {
        return @truncate(st >> 32);
    }
    inline fn nOf(st: u64) u32 {
        return @truncate((st >> 16) & 0xFFFF);
    }
    inline fn nextOf(st: u64) u32 {
        return @truncate(st & 0xFFFF);
    }

    /// Spawns `n_workers` threads. On a failed spawn, joins the threads
    /// already spawned and frees everything.
    pub fn create(allocator: Allocator, n_workers: u32) error{ OutOfMemory, ThreadSpawnFailed }!*WorkPool {
        return createWith(allocator, n_workers, null);
    }

    /// `create`, with `on_start` run on each worker before it takes work.
    pub fn createWith(allocator: Allocator, n_workers: u32, on_start: ?WorkerStart) error{ OutOfMemory, ThreadSpawnFailed }!*WorkPool {
        const self = try allocator.create(WorkPool);
        errdefer allocator.destroy(self);
        const threads = try allocator.alloc(std.Thread, n_workers);
        errdefer allocator.free(threads);
        self.* = .{ .threads = threads, .on_start = on_start };
        for (threads, 0..) |*th, i| {
            th.* = std.Thread.spawn(.{ .stack_size = STACK_SIZE }, loop, .{self}) catch {
                self.stopAndJoin(threads[0..i]);
                return error.ThreadSpawnFailed;
            };
        }
        return self;
    }

    /// Joins all workers and frees the pool. The pool must not be held.
    ///
    /// Ordering contract: the owner joins every thread that can `tryAcquire`
    /// before calling this — `session.destroy` joins socket handlers, async
    /// threads and future workers first (clz#491). A holder here means that
    /// contract broke and the holder would use freed memory, so this checks in
    /// every build mode (a `std.debug.assert` is UB in ReleaseFast/Small; the
    /// `dist` targets ship ReleaseSmall). It deliberately does not wait for the
    /// holder: that thread would still outlive the session arena.
    pub fn destroy(self: *WorkPool, allocator: Allocator) void {
        if (self.in_use.load(.acquire)) @panic("WorkPool.destroy: pool is still held by a live thread");
        self.stopAndJoin(self.threads);
        allocator.free(self.threads);
        allocator.destroy(self);
    }

    fn stopAndJoin(self: *WorkPool, threads: []std.Thread) void {
        self.mutex.lock();
        self.shutdown.store(true, .release);
        self.cond.broadcast();
        self.mutex.unlock();
        for (threads) |th| th.join();
    }

    /// Total parallelism: workers + the calling thread.
    pub fn parallelism(self: *const WorkPool) u32 {
        return @intCast(self.threads.len + 1);
    }

    /// Takes the pool; `false` means another caller holds it (parse
    /// sequentially instead). Never blocks.
    pub fn tryAcquire(self: *WorkPool) bool {
        return self.in_use.cmpxchgStrong(false, true, .acquire, .monotonic) == null;
    }

    /// Gives the pool back. Only the holder may call it.
    pub fn release(self: *WorkPool) void {
        std.debug.assert(self.in_use.load(.monotonic));
        self.in_use.store(false, .release);
    }

    /// Claim and run items of generation `g` until none are left.
    fn claimAll(self: *WorkPool, g: u32) void {
        while (true) {
            const st = self.state.load(.acquire);
            if (genOf(st) != g or nextOf(st) >= nOf(st)) return;
            // next < n <= 0xFFFF, so `st + 1` never carries into `n`.
            if (self.state.cmpxchgWeak(st, st + 1, .acq_rel, .monotonic) != null) continue;
            // Item nextOf(st) of gen g is ours; `work` is pinned until we count it.
            const w = self.work.?;
            w.run(w.ctx, nextOf(st));
            // `w` is not touched past here: the caller may return and free it
            // once the count reaches n, so n comes from the claimed word.
            const prev = self.done.fetchAdd(1, .release);
            if (prev & PARKED != 0 and (prev & ~PARKED) + 1 == nOf(st)) {
                // Address-only; the pool outlives every worker (see `done`).
                sync.futexWake(u32, &self.done.raw, 1);
            }
        }
    }

    /// Waits until `done` counts `n` items: spin, then park (clz#474).
    fn waitDone(self: *WorkPool, n: u32) void {
        var spins: u32 = 0;
        while (spins < self.wait_spin) : (spins += 1) {
            // No `PARKED` bit yet: only this function sets it.
            if (self.done.load(.acquire) == n) return;
            std.atomic.spinLoopHint();
        }
        var cur = self.done.fetchOr(PARKED, .acquire) | PARKED;
        if (cur & ~PARKED == n) return;
        self.parks += 1;
        while (cur & ~PARKED != n) {
            // Returns at once if `done` is no longer `cur`; spurious wakes loop.
            sync.futexWait(u32, &self.done.raw, cur);
            cur = self.done.load(.acquire);
        }
    }

    fn loop(self: *WorkPool) void {
        if (self.on_start) |start| start();
        var seen: u32 = 0;
        while (true) {
            var spins: u32 = 0;
            while (genOf(self.state.load(.acquire)) == seen and spins < SPIN) : (spins += 1) {
                if (self.shutdown.load(.acquire)) return;
                std.atomic.spinLoopHint();
            }
            if (genOf(self.state.load(.acquire)) == seen) {
                self.mutex.lock();
                // `sleepers` changes only under the mutex (lost-wakeup rule).
                _ = self.sleepers.fetchAdd(1, .monotonic);
                while (genOf(self.state.load(.acquire)) == seen and !self.shutdown.load(.acquire))
                    self.cond.wait(&self.mutex);
                _ = self.sleepers.fetchSub(1, .monotonic);
                self.mutex.unlock();
            }
            if (self.shutdown.load(.acquire)) return;
            seen = genOf(self.state.load(.acquire));
            self.claimAll(seen);
        }
    }

    /// Run items [0, w.n) on workers + caller; returns when all are done.
    /// Caller must hold the pool (tryAcquire). Asserts w.n <= 0xFFFF.
    pub fn run(self: *WorkPool, w: *Work) void {
        std.debug.assert(self.in_use.load(.monotonic));
        std.debug.assert(w.n <= MAX_ITEMS);
        if (w.n == 0) return;
        const g: u32 = genOf(self.state.load(.monotonic)) +% 1;
        self.work = w;
        self.done.store(0, .monotonic); // published by the release store of `state`
        const st = (@as(u64, g) << 32) | (@as(u64, w.n) << 16);
        // `sleepers` changes only under the mutex, so this check cannot miss
        // a worker that is about to wait.
        self.mutex.lock();
        self.state.store(st, .release);
        if (self.sleepers.load(.monotonic) > 0) self.cond.broadcast();
        self.mutex.unlock();
        self.claimAll(g);
        self.waitDone(w.n);
    }
};

/// A `WorkPool` created on first `get`, for an owner (the session) whose
/// callers may race on first use. `mutex` guards `state` and `pool`. Creation
/// is attempted once: a failure or a 1-CPU host (`defaultWorkers() == 0`)
/// leaves it `.off` for good, and `get` returns null (sequential parse).
/// Allocates through `allocator`, fixed at init so creation and `deinit`
/// always match.
pub const LazyWorkPool = struct {
    allocator: Allocator,
    /// Handed to the pool's workers (`WorkPool.createWith`).
    on_start: ?WorkerStart,
    mutex: sync.Mutex = .{},
    state: enum { unset, ready, off } = .unset,
    pool: ?*WorkPool = null,

    /// `on_start` is an argument, not a settable field: the first `get` may
    /// come from any thread, so the owner states its worker policy (or
    /// null, to inherit the creating thread's) before the pool can exist.
    pub fn init(allocator: Allocator, on_start: ?WorkerStart) LazyWorkPool {
        return .{ .allocator = allocator, .on_start = on_start };
    }

    /// The pool, created on first call; null when `.off`. Thread-safe.
    pub fn get(self: *LazyWorkPool) ?*WorkPool {
        if (comptime !SUPPORTED) return null;
        self.mutex.lock();
        defer self.mutex.unlock();
        switch (self.state) {
            .ready => return self.pool,
            .off => return null,
            .unset => {},
        }
        self.state = .off;
        const n = defaultWorkers();
        if (n == 0) return null;
        self.pool = WorkPool.createWith(self.allocator, n, self.on_start) catch return null;
        self.state = .ready;
        return self.pool;
    }

    /// The pool if already created; never creates. Thread-safe.
    pub fn peek(self: *LazyWorkPool) ?*WorkPool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.pool;
    }

    /// Joins the workers and frees the pool, if created.
    pub fn deinit(self: *LazyWorkPool) void {
        if (comptime SUPPORTED) {
            if (self.pool) |p| p.destroy(self.allocator);
        }
        self.* = undefined;
    }
};
