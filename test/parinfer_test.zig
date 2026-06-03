// test/parinfer_test.zig
const std = @import("std");
const testing = std.testing;
const clz = @import("clz");
const parinfer = clz.parinfer;

test "stub compiles" {
    const result = try parinfer.indentMode("(+ 1 2)", testing.allocator);
    defer testing.allocator.free(result);
}
