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

fn expectRefused(input: []const u8, want: anyerror) !void {
    errdefer std.debug.print("input: {s}\n", .{input});
    if (parinfer.indentMode(input, testing.allocator)) |result| {
        defer testing.allocator.free(result);
        std.debug.print("result: {s}\n", .{result});
        return error.TestExpectedError;
    } else |err| try testing.expectEqual(want, err);
}

test "a comment at the end is closed by a line feed before the closers" {
    try expectParinfer("(a ; c", "(a ; c\n)");
    try expectParinfer("(a ; c\n", "(a ; c\n)");
    try expectParinfer("[1 ;; \"(", "[1 ;; \"(\n]");
    try expectParinfer("(a ;x\n ;y", "(a ;x\n ;y\n)");
    try expectParinfer("(a) ; c", "(a) ; c");
}

test "an open string or character is an error" {
    for ([_][]const u8{ "\"", "(a \"b", "(a \"b)", "(a \"b\\\"", "(a #\"b", "(a \"b\" \"" }) |s| try expectRefused(s, error.UnterminatedString);
    for ([_][]const u8{ "\\", "(a \\", "[\\( \\" }) |s| try expectRefused(s, error.UnterminatedCharacter);
}

test "characters, regexes and strings are read as the lexer reads them" {
    for ([_][2][]const u8{
        .{ "[\\( 1]", "[\\( 1]" },
        .{ "[\\( 1", "[\\( 1]" },
        .{ "[\\[ \\] 1", "[\\[ \\] 1]" },
        .{ "(\\\" a", "(\\\" a)" },
        .{ "(\\; 1", "(\\; 1)" },
        .{ "(\\newline", "(\\newline)" },
        .{ "(\\)", "(\\))" },
        .{ "(\\ ", "(\\ )" },
        .{ "(#\"[\"", "(#\"[\")" },
        .{ "#{#(a {", "#{#(a {})}" },
    }) |c| try expectParinfer(c[0], c[1]);
}

test "depth has no limit" {
    const a = testing.allocator;
    for ([_]usize{ 64, 65, 512, 513, 100_000 }) |n| {
        const text = try a.alloc(u8, 2 * n);
        defer a.free(text);
        @memset(text[0..n], '[');
        @memset(text[n..], ']');
        errdefer std.debug.print("{d} brackets\n", .{n});
        try expectParinfer(text[0..n], text);
        try expectParinfer(text, text);
    }
}

test "the first bracket error of the text is the one reported" {
    for ([_][]const u8{ ")", "(a))", "(]", "{(}", "[\\( )", "(a] \"b", "(a] \\" }) |s| try expectRefused(s, error.MismatchedBracket);
}

test "input that closers alone do not make readable is an error" {
    for ([_][]const u8{
        // A form is missing.
        "'",        "(a '", "(a #_", "(a ^:m", "^{:a 1", "(a #inst", "{:a", "{:a 1 [2", "#?(:clj", "(a #:n", "(a ##", "(a #",
        // The last element repeats one as long as it goes no further.
        "#{[1] [1",
        // Wrong whatever follows.
        "(08",  "(a/ b",
    }) |s| try expectRefused(s, error.Unreadable);
}
