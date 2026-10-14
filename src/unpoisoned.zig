//! Reader allocations without safe-mode poisoning (clz#478, clz#489).
//! `Allocator.alloc` and `Allocator.free` memset every byte to `undefined` in
//! safe builds. For the reader's upper-bound reservations and the frees of
//! its tape, AST and scratch arrays that memset cost more than the work they
//! hold: on a freshly mapped buffer it also faults in every page the reader
//! never touched. Outside Debug these helpers skip it; Debug keeps the poison
//! on both sides, so tests still catch reads before writes and after frees.
//! Memory from `alloc` may be released with `Allocator.free` or `free`, and
//! `free` accepts memory from `Allocator.alloc`.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const POISON = builtin.mode == .debug;

/// `allocator.alloc(T, n)` without the poisoning memset outside Debug. For
/// buffers written before they are read. O(1) outside Debug.
pub fn alloc(allocator: Allocator, comptime T: type, n: usize) Allocator.Error![]T {
    // As `alloc`: no allocator call for nothing (an arena asserts len > 0).
    if (n == 0 or @sizeOf(T) == 0) return &.{};
    const bytes = std.math.mul(usize, @sizeOf(T), n) catch return error.OutOfMemory;
    const p = allocator.rawAlloc(bytes, .of(T), @returnAddress()) orelse return error.OutOfMemory;
    // Safety: `rawAlloc` returned `bytes` bytes aligned for `T`.
    const tp: [*]T = @ptrCast(@alignCast(p));
    if (POISON) @memset(tp[0..n], undefined);
    return tp[0..n];
}

/// `allocator.free(slice)` without the poisoning memset outside Debug.
/// O(1) outside Debug.
pub fn free(allocator: Allocator, comptime T: type, slice: []const T) void {
    if (POISON) return allocator.free(slice);
    if (slice.len == 0 or @sizeOf(T) == 0) return;
    allocator.rawFree(@constCast(std.mem.sliceAsBytes(slice)), .of(T), @returnAddress());
}

/// Sets the empty, capacity-0 `list` to exactly `n` unpoisoned slots.
pub fn reserve(allocator: Allocator, comptime T: type, list: *std.ArrayListUnmanaged(T), n: usize) Allocator.Error!void {
    std.debug.assert(list.capacity == 0);
    const buf = try alloc(allocator, T, n);
    list.* = .{ .items = buf[0..0], .capacity = buf.len, .pointer_stability = .{} };
}

/// `list.deinit(allocator)` through `free`.
pub fn deinitList(allocator: Allocator, comptime T: type, list: *std.ArrayListUnmanaged(T)) void {
    free(allocator, T, list.allocatedSlice());
    list.* = .empty;
}
