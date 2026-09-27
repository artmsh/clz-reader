// src/zig/reader/parinfer.zig
const std = @import("std");
const bracket_check = @import("bracket_check.zig");
const ScanState = bracket_check.ScanState;

pub const ParenEntry = struct { opener: u8, col: u32 };

/// Infer closing brackets from indentation (REPL append mode).
/// Appends missing closers at EOF in innermost-first order.
/// Caller owns returned slice.
/// Returns error.MismatchedBracket on invalid input.
pub fn indentMode(input: []const u8, alloc: std.mem.Allocator) ![]u8 {
    // Manual stack (std.BoundedArray removed in Zig 0.16).
    var stack: [64]ParenEntry = undefined;
    var stack_len: usize = 0;

    var state: ScanState = .normal;
    var col: u32 = 0;

    for (input) |ch| {
        switch (state) {
            .normal => switch (ch) {
                '(', '[', '{' => {
                    if (stack_len >= 64) return error.MismatchedBracket;
                    stack[stack_len] = .{ .opener = ch, .col = col };
                    stack_len += 1;
                },
                ')' => {
                    if (stack_len == 0) return error.MismatchedBracket;
                    stack_len -= 1;
                    if (stack[stack_len].opener != '(') return error.MismatchedBracket;
                },
                ']' => {
                    if (stack_len == 0) return error.MismatchedBracket;
                    stack_len -= 1;
                    if (stack[stack_len].opener != '[') return error.MismatchedBracket;
                },
                '}' => {
                    if (stack_len == 0) return error.MismatchedBracket;
                    stack_len -= 1;
                    if (stack[stack_len].opener != '{') return error.MismatchedBracket;
                },
                '"' => state = .in_string,
                ';' => state = .in_comment,
                '\n' => {
                    col = 0;
                    continue;
                },
                else => {},
            },
            .in_string => switch (ch) {
                '\\' => state = .escaped,
                '"' => state = .normal,
                else => {},
            },
            .escaped => state = .in_string,
            .in_comment => if (ch == '\n') {
                state = .normal;
                col = 0;
                continue;
            },
        }
        if (ch != '\n') col += 1;
    }

    // Nothing to close — return a copy of the original.
    if (stack_len == 0) {
        return alloc.dupe(u8, input);
    }

    // Append closers innermost-first (stack top = innermost = stack[stack_len-1]).
    var out = std.ArrayListUnmanaged(u8).empty;
    try out.ensureTotalCapacity(alloc, input.len + stack_len);
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, input);
    var i: usize = stack_len;
    while (i > 0) {
        i -= 1;
        try out.append(alloc, switch (stack[i].opener) {
            '(' => ')',
            '[' => ']',
            '{' => '}',
            else => unreachable,
        });
    }
    return out.toOwnedSlice(alloc);
}
