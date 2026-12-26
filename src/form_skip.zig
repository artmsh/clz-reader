//! The rest of a form a stream read gave up on (clz#540).
//!
//! `(read)` throws "Nesting too deep" at the token that goes past the
//! parser's limit, long before the form ends. What follows that token is
//! still the rejected form: read as forms of its own, its inner part would
//! be returned (and, at a REPL, evaluated), and each of its closers would be
//! an "unmatched" error. A `FormSkip` carries the failed read's nesting to
//! the stream (`Reader.skip`), which feeds it every byte taken from it until
//! the rejected form has ended: at the closer that brings the depth back to
//! zero, or at the last form its prefixes take (`#_` chains take one each).
//!
//! Memory: ordinary nesting is a depth and a count (`FormTracker`'s
//! counting mode: bracket kinds are not kept, any closer closes), and of the
//! input only the token still open at its end is held, cut to its head when
//! it grows long. A string or comment is not held at all. Conditionals that
//! can end a prefix chain keep a small frame each, in the caller's allocator,
//! until recovery completes; this preserves non-yielding branch semantics.
const std = @import("std");
const form_tracker = @import("form_tracker.zig");
const Options = @import("parser.zig").Options;

/// Most bytes held of an atom that only grows.
pub const HELD_MAX = 64;

/// What is held of a longer one: enough to lex it as the same kind of token
/// (`0x`, `36r`, `#:`, `##`, `\`, `::` are all in its first bytes).
const HELD_HEAD = 16;

/// Owned by one stream between the read that failed and the end of the form
/// it failed in. Owns any conditional frames in `allocator`; deinit at the
/// form's end or EOF. Reader/allocator lifetimes must cover pending recovery.
pub const FormSkip = struct {
    tracker: form_tracker.FormTracker,
    allocator: std.mem.Allocator,
    /// The input the tracker may still re-lex: the token open at its end.
    buf: [4 * HELD_MAX]u8 = undefined,
    len: u32 = 0,

    /// Replays the failed read's final tokens (`input`); the caller hands
    /// the input after them (`Feed.end` on) to `feed`, as all later input.
    /// `opts` are the failed read's; their `features` are borrowed until `deinit`.
    /// Null when the rejected form ends with `input`: there is nothing to skip.
    pub fn init(allocator: std.mem.Allocator, input: []const u8, opts: Options) std.mem.Allocator.Error!?FormSkip {
        var tracker = try form_tracker.FormTracker.counting(input, opts, allocator);
        if (tracker.form_end == null) return .{ .tracker = tracker, .allocator = allocator };
        tracker.deinit(allocator);
        return null;
    }

    pub fn deinit(self: *FormSkip) void {
        self.tracker.deinit(self.allocator);
    }

    /// Takes the next byte of the stream. Null while the rejected form goes
    /// on; once it has ended, the bytes taken past its end (they belong to
    /// the next form; valid until the next call). A closer at depth zero
    /// ends it too: there is no form left for it to close. After an error only
    /// `deinit` may be called. O(1) amortized.
    pub fn feed(self: *FormSkip, byte: u8) std.mem.Allocator.Error!?[]const u8 {
        self.buf[self.len] = byte;
        self.len += 1;
        const input = self.buf[0..self.len];
        // Only relevant conditional frames allocate; `input` is far from 4 GiB.
        const fed = self.tracker.feed(self.allocator, input) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SourceTooLarge => unreachable,
        };
        if (self.tracker.form_end) |end| return input[end..];
        if (fed.status == .invalid) return input[fed.end..];
        const done = self.tracker.dropFinal();
        std.mem.copyForwards(u8, self.buf[0 .. self.len - done], self.buf[done..self.len]);
        self.len -= done;
        // An atom that only grows (`tail`): every byte after its head is of
        // the class that extends it, so the head alone is an atom that ends
        // where this one will. Which atom is of no interest to a skip. A
        // token that fills the buffer without such a class (none known) is
        // cut the same way rather than overrun it.
        const long = if (self.tracker.tail != null) self.len > HELD_MAX else self.len == self.buf.len;
        if (long) {
            // Its last two bytes stay as well: with the next one they may be
            // a whitespace character, which ends the atom. The `x` keeps
            // them from making one with the head.
            const tail = self.buf[self.len - 2 ..][0..2].*;
            self.buf[HELD_HEAD] = 'x';
            self.buf[HELD_HEAD + 1 ..][0..2].* = tail;
            self.len = HELD_HEAD + 3;
            self.tracker.fed = self.len;
        }
        return null;
    }
};
