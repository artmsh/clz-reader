// test/parinfer_test.zig
const std = @import("std");
const testing = std.testing;
const reader = @import("clz_reader");
const parinfer = reader.parinfer;

fn expectParinfer(input: []const u8, expected: []const u8) !void {
    const result = try parinfer.indentMode(input, testing.allocator);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings(expected, result);
}

test "already balanced — no change" {
    try expectParinfer("(+ 1 2)", "(+ 1 2)");
}

test "empty input — no change" {
    try expectParinfer("", "");
}

test "single unclosed paren" {
    try expectParinfer("(+ 1 2", "(+ 1 2)");
}

test "single unclosed bracket" {
    try expectParinfer("[1 2 3", "[1 2 3]");
}

test "single unclosed brace" {
    try expectParinfer("{:a 1", "{:a 1}");
}

test "nested: two unclosed" {
    try expectParinfer("(a (b (c", "(a (b (c)))");
}

test "multi-line — simple" {
    try expectParinfer("(defn foo\n  [x]\n  x", "(defn foo\n  [x]\n  x)");
}

test "multi-line — nested unclosed" {
    try expectParinfer(
        "(let [x 1\n      y 2]\n  (+ x y",
        "(let [x 1\n      y 2]\n  (+ x y))",
    );
}

test "string with parens — ignored" {
    try expectParinfer(
        "(defn foo [] \"str with (paren\"",
        "(defn foo [] \"str with (paren\")",
    );
}

test "comment with parens — ignored" {
    try expectParinfer("; comment (\n(+ 1 2", "; comment (\n(+ 1 2)");
}

test "mixed bracket types" {
    try expectParinfer("(vec {:a [1 2", "(vec {:a [1 2]})");
}

test "escaped quote in string" {
    try expectParinfer("(str \"say \\\"hi\\\"\"", "(str \"say \\\"hi\\\"\")");
}

test "already balanced multi-line" {
    const s = "(defn foo [x]\n  (+ x 1))";
    try expectParinfer(s, s);
}

test "mismatched bracket returns error" {
    const result = parinfer.indentMode("(+ 1]", testing.allocator);
    try testing.expectError(error.MismatchedBracket, result);
}

test "just whitespace — balanced" {
    try expectParinfer("   ", "   ");
}
