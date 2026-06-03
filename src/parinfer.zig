// src/reader/parinfer.zig
const std = @import("std");
const bracket_check = @import("bracket_check.zig");
const ScanState = bracket_check.ScanState;

pub const ParenEntry = struct { opener: u8, col: u32 };

/// Append inferred closing brackets to `input` based on indentation.
/// Caller owns returned slice. Returns error.MismatchedBracket on invalid input.
pub fn indentMode(input: []const u8, alloc: std.mem.Allocator) ![]u8 {
    const out = try alloc.dupe(u8, input);
    return out; // stub
}
