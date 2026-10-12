//! Blocking primitives for the work pool, over the process's `std.Io`.
//!
//! All waits are uncancelable: a pool worker has no caller to report a
//! cancellation to, and `WorkPool.run` returns only when every item is done.
const builtin = @import("builtin");
const std = @import("std");

/// The Io the pool blocks on: the test runner's under `zig test`, else the
/// process-wide blocking one. Not a parameter: a futex wake must reach the
/// waiter whichever thread issues it, so both sides have to agree on it.
fn io() std.Io {
    return if (builtin.is_test) std.testing.io else std.Options.debug_io;
}

pub const Mutex = struct {
    inner: std.Io.Mutex = .init,

    pub fn lock(self: *Mutex) void {
        self.inner.lockUncancelable(io());
    }

    pub fn unlock(self: *Mutex) void {
        self.inner.unlock(io());
    }
};

pub const Condition = struct {
    inner: std.Io.Condition = .init,

    pub fn wait(self: *Condition, mutex: *Mutex) void {
        self.inner.waitUncancelable(io(), &mutex.inner);
    }

    pub fn broadcast(self: *Condition) void {
        self.inner.broadcast(io());
    }
};

/// Wakes at most `max_waiters` threads parked on `ptr`.
pub fn futexWake(comptime T: type, ptr: *const T, max_waiters: u32) void {
    io().futexWake(T, ptr, max_waiters);
}

/// Parks while `ptr.* == expect`; returns at once otherwise. Spurious wakes
/// are possible: the caller re-checks.
pub fn futexWait(comptime T: type, ptr: *const T, expect: T) void {
    io().futexWaitUncancelable(T, ptr, expect);
}
