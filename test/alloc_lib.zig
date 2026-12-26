//! Allocator probes for the reader's two-allocator contract (ADR 0002 in
//! docs/adr): `Counting` (live and peak bytes), `ThreadCheck` (calls from a
//! worker), `FailAt` (one failure, or all from one on) and `LifoCheck`
//! (frees out of allocation order, which an arena cannot reclaim).
//! Single-threaded, but for `ThreadCheck`: the reader calls both allocators
//! from the calling thread.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Live and peak bytes through `child`; fails any request that would take
/// `live` past `limit`.
pub const Counting = struct {
    child: Allocator,
    live: usize = 0,
    peak: usize = 0,
    allocs: usize = 0,
    limit: usize = std.math.maxInt(usize),

    pub fn allocator(self: *Counting) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn grew(self: *Counting, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.peak = @max(self.peak, self.live);
    }
    fn over(self: *const Counting, old: usize, new: usize) bool {
        return new > old and new - old > self.limit - self.live;
    }
    fn alloc(ctx: *anyopaque, n: usize, al: Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (self.over(0, n)) return null;
        const p = self.child.rawAlloc(n, al, ra) orelse return null;
        self.allocs += 1;
        self.grew(0, n);
        return p;
    }
    fn resize(ctx: *anyopaque, m: []u8, al: Alignment, n: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (self.over(m.len, n)) return false;
        if (!self.child.rawResize(m, al, n, ra)) return false;
        self.grew(m.len, n);
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, al: Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (self.over(m.len, n)) return null;
        const p = self.child.rawRemap(m, al, n, ra) orelse return null;
        self.grew(m.len, n);
        return p;
    }
    fn free(ctx: *anyopaque, m: []u8, al: Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(m, al, ra);
        self.grew(m.len, 0);
    }
};

/// Counts the calls that come from another thread than the one that made it.
pub const ThreadCheck = struct {
    child: Allocator,
    owner: std.Thread.Id,
    foreign: std.atomic.Value(u32) = .init(0),

    pub fn init(child: Allocator) ThreadCheck {
        return .{ .child = child, .owner = std.Thread.getCurrentId() };
    }
    pub fn allocator(self: *ThreadCheck) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn of(ctx: *anyopaque) *ThreadCheck {
        const self: *ThreadCheck = @ptrCast(@alignCast(ctx));
        if (std.Thread.getCurrentId() != self.owner) _ = self.foreign.fetchAdd(1, .monotonic);
        return self;
    }
    fn alloc(ctx: *anyopaque, n: usize, al: Alignment, ra: usize) ?[*]u8 {
        return of(ctx).child.rawAlloc(n, al, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, al: Alignment, n: usize, ra: usize) bool {
        return of(ctx).child.rawResize(m, al, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, al: Alignment, n: usize, ra: usize) ?[*]u8 {
        return of(ctx).child.rawRemap(m, al, n, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, al: Alignment, ra: usize) void {
        of(ctx).child.rawFree(m, al, ra);
    }
};

/// Fails allocation `at`, and every later one if `all_after`; the others go
/// to `std.testing.allocator`, which finds the leaks. Refuses every resize
/// and remap, so that a run makes the same allocations each time.
pub const FailAt = struct {
    at: usize = std.math.maxInt(usize),
    all_after: bool = false,
    index: usize = 0,
    induced: bool = false,

    pub fn allocator(self: *FailAt) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = Allocator.noResize, .remap = Allocator.noRemap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, n: usize, al: Alignment, ra: usize) ?[*]u8 {
        const self: *FailAt = @ptrCast(@alignCast(ctx));
        defer self.index += 1;
        if (self.index == self.at or (self.all_after and self.index > self.at)) {
            self.induced = true;
            return null;
        }
        return std.testing.allocator.rawAlloc(n, al, ra);
    }
    fn free(_: *anyopaque, m: []u8, al: Alignment, ra: usize) void {
        std.testing.allocator.rawFree(m, al, ra);
    }
};

/// Counts frees (and moving remaps) of a block that is not the most recent
/// live allocation: on an arena those strand their memory until it dies.
/// The block list lives in `std.testing.allocator`; call `deinit`.
pub const LifoCheck = struct {
    child: Allocator,
    blocks: std.ArrayListUnmanaged([*]u8) = .empty,
    violations: usize = 0,

    pub fn allocator(self: *LifoCheck) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    pub fn deinit(self: *LifoCheck) void {
        self.blocks.deinit(std.testing.allocator);
    }
    fn release(self: *LifoCheck, p: [*]u8) void {
        const i = std.mem.indexOfScalar([*]u8, self.blocks.items, p) orelse @panic("LifoCheck: free of an unknown block");
        if (i + 1 != self.blocks.items.len) self.violations += 1;
        _ = self.blocks.orderedRemove(i);
    }
    fn alloc(ctx: *anyopaque, n: usize, al: Alignment, ra: usize) ?[*]u8 {
        const self: *LifoCheck = @ptrCast(@alignCast(ctx));
        self.blocks.ensureUnusedCapacity(std.testing.allocator, 1) catch return null;
        const p = self.child.rawAlloc(n, al, ra) orelse return null;
        self.blocks.appendAssumeCapacity(p);
        return p;
    }
    fn resize(ctx: *anyopaque, m: []u8, al: Alignment, n: usize, ra: usize) bool {
        const self: *LifoCheck = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(m, al, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, al: Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *LifoCheck = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(m, al, n, ra) orelse return null;
        if (p != m.ptr) {
            // Moved: the old block is freed and the new one is the latest.
            self.blocks.ensureUnusedCapacity(std.testing.allocator, 1) catch @panic("LifoCheck: OOM");
            self.release(m.ptr);
            self.blocks.appendAssumeCapacity(p);
        }
        return p;
    }
    fn free(ctx: *anyopaque, m: []u8, al: Alignment, ra: usize) void {
        const self: *LifoCheck = @ptrCast(@alignCast(ctx));
        self.release(m.ptr);
        self.child.rawFree(m, al, ra);
    }
};

/// `std.testing.checkAllAllocationFailures` over `std.testing.allocator` with
/// every resize and remap refused. Zig 0.17's testing allocator resizes in
/// place only on some runs, so a `realloc` costs an allocation on one run and
/// not the next, which the check reports as `NondeterministicMemoryUsage`.
pub fn checkAllAllocationFailures(comptime test_fn: anytype, extra_args: anytype) !void {
    var no_remap = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    return std.testing.checkAllAllocationFailures(no_remap.allocator(), test_fn, extra_args);
}
