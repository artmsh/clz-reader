//! Clock, sleep and environment for the tests, over the test runner's Io.
const std = @import("std");

pub fn nanoTimestamp() i96 {
    return std.Io.Timestamp.now(std.testing.io, .real).nanoseconds;
}

pub fn sleepNs(ns: u64) void {
    // A shortened sleep only makes a stress test less patient.
    std.Io.sleep(std.testing.io, .{ .nanoseconds = @intCast(ns) }, .awake) catch {};
}

/// The variable's value, owned by the caller. Needs libc.
pub fn getenvOwned(allocator: std.mem.Allocator, key: []const u8) (std.mem.Allocator.Error || error{EnvironmentVariableNotFound})![]u8 {
    const key_z = try allocator.dupeSentinel(u8, key, 0);
    defer allocator.free(key_z);
    const value_z = std.c.getenv(key_z.ptr) orelse return error.EnvironmentVariableNotFound;
    return try allocator.dupe(u8, std.mem.span(value_z));
}
