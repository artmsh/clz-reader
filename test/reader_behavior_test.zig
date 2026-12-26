//! Syntax-level reader cases ported from art/clz test/reader_test.zig.
const std = @import("std");
const testing = std.testing;
const reader = @import("clz_reader");
const Lexer = reader.lexer.Lexer;
const TokenTag = reader.lexer.TokenTag;
const Parser = reader.parser.Parser;
const ast = reader.ast;

test "lexer: integers" {
    var lex = Lexer.init("42 -7 0");
    try testing.expectEqual(TokenTag.integer, lex.next().tag);
    try testing.expectEqual(TokenTag.integer, lex.next().tag);
    try testing.expectEqual(TokenTag.integer, lex.next().tag);
    try testing.expectEqual(TokenTag.eof, lex.next().tag);
}

test "lexer: floats" {
    var lex = Lexer.init("3.14 0.5");
    const t1 = lex.next();
    try testing.expectEqual(TokenTag.float, t1.tag);
    try testing.expectEqualStrings("3.14", t1.lexeme);
    try testing.expectEqual(TokenTag.float, lex.next().tag);
}

test "lexer: strings" {
    var lex = Lexer.init("\"hello\" \"world\"");
    const t1 = lex.next();
    try testing.expectEqual(TokenTag.string, t1.tag);
    try testing.expectEqualStrings("\"hello\"", t1.lexeme);
}

test "lexer: symbols and keywords" {
    var lex = Lexer.init("foo bar :baz");
    try testing.expectEqual(TokenTag.symbol, lex.next().tag);
    try testing.expectEqual(TokenTag.symbol, lex.next().tag);
    try testing.expectEqual(TokenTag.keyword, lex.next().tag);
}

test "lexer: JVM-style symbols may contain dollar" {
    var lex = Lexer.init("clojure.lang.Compiler$CompilerException");
    const token = lex.next();
    try testing.expectEqual(TokenTag.symbol, token.tag);
    try testing.expectEqualStrings("clojure.lang.Compiler$CompilerException", token.lexeme);
}

test "lexer: special words" {
    var lex = Lexer.init("nil true false");
    try testing.expectEqual(TokenTag.kw_nil, lex.next().tag);
    try testing.expectEqual(TokenTag.kw_true, lex.next().tag);
    try testing.expectEqual(TokenTag.kw_false, lex.next().tag);
}

test "lexer: delimiters" {
    var lex = Lexer.init("( ) [ ] { } #{");
    try testing.expectEqual(TokenTag.lparen, lex.next().tag);
    try testing.expectEqual(TokenTag.rparen, lex.next().tag);
    try testing.expectEqual(TokenTag.lbracket, lex.next().tag);
    try testing.expectEqual(TokenTag.rbracket, lex.next().tag);
    try testing.expectEqual(TokenTag.lbrace, lex.next().tag);
    try testing.expectEqual(TokenTag.rbrace, lex.next().tag);
    try testing.expectEqual(TokenTag.hash_set, lex.next().tag);
}

test "lexer: comments" {
    var lex = Lexer.init("42 ; this is a comment\n 99");
    try testing.expectEqual(TokenTag.integer, lex.next().tag);
    const t2 = lex.next();
    try testing.expectEqual(TokenTag.integer, t2.tag);
    try testing.expectEqualStrings("99", t2.lexeme);
}

fn tokenLineCol(src: []const u8, index: u32) !reader.tape.LineCol {
    var t = try reader.tape.Tape.build(testing.allocator, src);
    defer t.deinit(testing.allocator);
    var cur: reader.tape.LineCursor = .{};
    var i: u32 = 0;
    while (i < index) : (i += 1) _ = t.span(i, &cur);
    const sp = t.span(index, &cur);
    return .{ .line = sp.start_line, .col = sp.start_col };
}

test "tape: line tracking — single line" {
    try testing.expectEqual(@as(u32, 1), (try tokenLineCol("foo 42", 0)).line);
    try testing.expectEqual(@as(u32, 1), (try tokenLineCol("foo 42", 1)).line);
}

test "tape: line tracking — multiline" {
    try testing.expectEqual(@as(u32, 1), (try tokenLineCol("foo\nbar\nbaz", 0)).line);
    try testing.expectEqual(@as(u32, 2), (try tokenLineCol("foo\nbar\nbaz", 1)).line);
    try testing.expectEqual(@as(u32, 3), (try tokenLineCol("foo\nbar\nbaz", 2)).line);
}

test "tape: line tracking — after comment" {
    try testing.expectEqual(@as(u32, 2), (try tokenLineCol("; comment\n42", 0)).line);
}

test "tape: col tracking — after comment on same line" {
    const lc = try tokenLineCol("; abc\n(", 0);
    try testing.expectEqual(@as(u32, 2), lc.line);
    try testing.expectEqual(@as(u32, 1), lc.col);
}

test "lexer: commas as whitespace" {
    var lex = Lexer.init("{:a 1, :b 2}");
    try testing.expectEqual(TokenTag.lbrace, lex.next().tag);
    try testing.expectEqual(TokenTag.keyword, lex.next().tag);
    try testing.expectEqual(TokenTag.integer, lex.next().tag);
    try testing.expectEqual(TokenTag.keyword, lex.next().tag);
    try testing.expectEqual(TokenTag.integer, lex.next().tag);
    try testing.expectEqual(TokenTag.rbrace, lex.next().tag);
}

// --- Parser ---

test "lexer: delimiter character literals" {
    const cases = [_]struct { src: []const u8, ch: u21 }{
        .{ .src = "\\(", .ch = '(' },
        .{ .src = "\\)", .ch = ')' },
        .{ .src = "\\[", .ch = '[' },
        .{ .src = "\\]", .ch = ']' },
        .{ .src = "\\{", .ch = '{' },
        .{ .src = "\\}", .ch = '}' },
        .{ .src = "\\,", .ch = ',' },
    };
    for (cases) |c| {
        var lex = Lexer.init(c.src);
        const tok = lex.next();
        try testing.expectEqual(TokenTag.character, tok.tag);
        try testing.expectEqual(@as(usize, 2), tok.lexeme.len);
        try testing.expectEqual(c.ch, @as(u21, tok.lexeme[1]));
        try testing.expectEqual(TokenTag.eof, lex.next().tag);
    }
}

test "lexer: named character literals" {
    const cases = [_]struct { src: []const u8, lexeme: []const u8 }{
        .{ .src = "\\space", .lexeme = "\\space" },
        .{ .src = "\\newline", .lexeme = "\\newline" },
        .{ .src = "\\tab", .lexeme = "\\tab" },
        .{ .src = "\\a", .lexeme = "\\a" },
    };
    for (cases) |c| {
        var lex = Lexer.init(c.src);
        const tok = lex.next();
        try testing.expectEqual(TokenTag.character, tok.tag);
        try testing.expectEqualStrings(c.lexeme, tok.lexeme);
        try testing.expectEqual(TokenTag.eof, lex.next().tag);
    }
}

test "lexer: char literal boundary and EOF" {
    // \( immediately followed by ) — two separate tokens
    {
        var lex = Lexer.init("\\()");
        const t1 = lex.next();
        try testing.expectEqual(TokenTag.character, t1.tag);
        try testing.expectEqual(@as(usize, 2), t1.lexeme.len);
        try testing.expectEqual(@as(u8, '('), t1.lexeme[1]);
        const t2 = lex.next();
        try testing.expectEqual(TokenTag.rparen, t2.tag);
    }
    // bare \ at EOF → .err token, not crash
    {
        var lex = Lexer.init("\\");
        const tok = lex.next();
        try testing.expectEqual(TokenTag.err, tok.tag);
    }
}

test "reader ast: parseAllAst returns owned tree independent of parser cleanup" {
    var p = try Parser.init(testing.allocator, "(+ 1 2)", .{});
    var tree = try p.parseAllAst();
    defer tree.deinit();
    p.deinit();

    const roots = tree.roots();
    try testing.expectEqual(@as(usize, 1), roots.len);
    try testing.expectEqual(reader.ast.NodeTag.list, tree.node(roots[0]).tag);
    const children = tree.children(roots[0]);
    try testing.expectEqualStrings("+", tree.symbolName(children[0]));
    try testing.expectEqual(@as(i64, 1), tree.integerValue(children[1]));
    try testing.expectEqual(@as(i64, 2), tree.integerValue(children[2]));
}

test "lexer: backtick" {
    var lex = Lexer.init("`x");
    try testing.expectEqual(TokenTag.backtick, lex.next().tag);
    try testing.expectEqual(TokenTag.symbol, lex.next().tag);
}

test "lexer: unquote" {
    var lex = Lexer.init("~x");
    try testing.expectEqual(TokenTag.unquote, lex.next().tag);
    try testing.expectEqual(TokenTag.symbol, lex.next().tag);
}

test "lexer: splice unquote" {
    var lex = Lexer.init("~@xs");
    try testing.expectEqual(TokenTag.splice_unquote, lex.next().tag);
    try testing.expectEqual(TokenTag.symbol, lex.next().tag);
}

test "lexer: backtick with list" {
    var lex = Lexer.init("`(a ~b ~@c)");
    try testing.expectEqual(TokenTag.backtick, lex.next().tag);
    try testing.expectEqual(TokenTag.lparen, lex.next().tag);
    try testing.expectEqual(TokenTag.symbol, lex.next().tag);
    try testing.expectEqual(TokenTag.unquote, lex.next().tag);
    try testing.expectEqual(TokenTag.symbol, lex.next().tag);
    try testing.expectEqual(TokenTag.splice_unquote, lex.next().tag);
    try testing.expectEqual(TokenTag.symbol, lex.next().tag);
    try testing.expectEqual(TokenTag.rparen, lex.next().tag);
}

test "reader ast: scalar nodes keep lexeme-derived values and spans" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), " 42\n\"hi\" :kw sym", .{});
    const tree = try p.parseAllAst();
    const roots = tree.roots();

    try testing.expectEqual(@as(usize, 4), roots.len);

    const int_id = roots[0];
    const int_node = tree.node(int_id);
    try testing.expectEqual(ast.NodeTag.integer, int_node.tag);
    try testing.expectEqual(@as(i64, 42), tree.integerValue(int_id));
    try testing.expectEqual(@as(u32, 1), int_node.span.start);
    try testing.expectEqual(@as(u32, 3), int_node.span.end);
    try testing.expectEqual(@as(u32, 1), int_node.span.start_line);
    try testing.expectEqual(@as(u32, 2), int_node.span.start_col);
    try testing.expectEqual(@as(u32, 1), int_node.span.end_line);
    try testing.expectEqual(@as(u32, 4), int_node.span.end_col);

    const string_id = roots[1];
    try testing.expectEqual(ast.NodeTag.string, tree.node(string_id).tag);
    try testing.expectEqualStrings("hi", tree.stringValue(string_id));
    try testing.expectEqual(@as(u32, 4), tree.node(string_id).span.start);
    try testing.expectEqual(@as(u32, 8), tree.node(string_id).span.end);

    const keyword_id = roots[2];
    const keyword_node = tree.node(keyword_id);
    try testing.expectEqual(ast.NodeTag.keyword, keyword_node.tag);
    try testing.expectEqualStrings("kw", tree.keywordValue(keyword_id));
    try testing.expectEqual(@as(u32, 9), keyword_node.span.start);
    try testing.expectEqual(@as(u32, 12), keyword_node.span.end);
    try testing.expectEqual(@as(u32, 2), keyword_node.span.start_line);
    try testing.expectEqual(@as(u32, 6), keyword_node.span.start_col);

    const symbol_id = roots[3];
    try testing.expectEqual(ast.NodeTag.symbol, tree.node(symbol_id).tag);
    try testing.expectEqualStrings("sym", tree.symbolName(symbol_id));
}

test "reader ast: preserves auto-resolved keyword syntax" {
    var lex = Lexer.init("::alias/name");
    const auto_token = lex.next();
    try testing.expectEqual(TokenTag.auto_keyword, auto_token.tag);
    try testing.expectEqualStrings("alias/name", auto_token.lexeme);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "::foo :foo", .{});
    const tree = try p.parseAllAst();
    const roots = tree.roots();
    try testing.expectEqual(@as(usize, 2), roots.len);

    const auto_node = tree.node(roots[0]);
    try testing.expectEqual(ast.NodeTag.auto_keyword, auto_node.tag);
    try testing.expectEqualStrings("foo", tree.keywordValue(roots[0]));
    try testing.expectEqual(@as(u32, 0), auto_node.span.start);
    try testing.expectEqual(@as(u32, 5), auto_node.span.end);
    try testing.expectEqual(@as(u32, 1), auto_node.span.start_line);
    try testing.expectEqual(@as(u32, 1), auto_node.span.start_col);
    try testing.expectEqual(@as(u32, 1), auto_node.span.end_line);
    try testing.expectEqual(@as(u32, 6), auto_node.span.end_col);

    const keyword_id = roots[1];
    try testing.expectEqual(ast.NodeTag.keyword, tree.node(keyword_id).tag);
    try testing.expectEqualStrings("foo", tree.keywordValue(keyword_id));
}

// Line/col are derived from byte offsets via the tape's newline table
// (clz#456 part 2), not tracked per byte by the lexer. A multi-line string
// is still the case most likely to break, because it is the only token kind
// whose bytes contain `\n`.
test "reader ast: multi-line string span end position tracks embedded newlines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "\"ab\ncd\nef\" :done", .{});
    const tree = try p.parseAllAst();
    const roots = tree.roots();
    try testing.expectEqual(@as(usize, 2), roots.len);

    const string_node = tree.node(roots[0]);
    try testing.expectEqualStrings("ab\ncd\nef", tree.stringValue(roots[0]));
    try testing.expectEqual(@as(u32, 1), string_node.span.start_line);
    try testing.expectEqual(@as(u32, 1), string_node.span.start_col);
    try testing.expectEqual(@as(u32, 3), string_node.span.end_line);
    try testing.expectEqual(@as(u32, 4), string_node.span.end_col);

    const kw_node = tree.node(roots[1]);
    try testing.expectEqualStrings("done", tree.keywordValue(roots[1]));
    try testing.expectEqual(@as(u32, 3), kw_node.span.start_line);
    try testing.expectEqual(@as(u32, 5), kw_node.span.start_col);
    try testing.expectEqual(@as(u32, 3), kw_node.span.end_line);
    try testing.expectEqual(@as(u32, 10), kw_node.span.end_col);
}

test "reader ast: collection nodes preserve child order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "(a [1 2] {:b 3} #{x y})", .{});
    const tree = try p.parseAllAst();
    const root = tree.roots()[0];

    try testing.expectEqual(ast.NodeTag.list, tree.node(root).tag);
    const list_children = tree.children(root);
    try testing.expectEqual(@as(usize, 4), list_children.len);
    try testing.expectEqualStrings("a", tree.symbolName(list_children[0]));

    const vector_children = tree.children(list_children[1]);
    try testing.expectEqual(@as(i64, 1), tree.integerValue(vector_children[0]));
    try testing.expectEqual(@as(i64, 2), tree.integerValue(vector_children[1]));

    const map_children = tree.children(list_children[2]);
    try testing.expectEqual(@as(usize, 2), map_children.len);
    try testing.expectEqualStrings("b", tree.keywordValue(map_children[0]));
    try testing.expectEqual(@as(i64, 3), tree.integerValue(map_children[1]));

    const set_children = tree.children(list_children[3]);
    try testing.expectEqual(@as(usize, 2), set_children.len);
    try testing.expectEqualStrings("x", tree.symbolName(set_children[0]));
    try testing.expectEqualStrings("y", tree.symbolName(set_children[1]));
}

test "reader ast: quote forms are wrapper nodes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "'foo `(a ~b ~@c) @d", .{});
    const tree = try p.parseAllAst();
    const roots = tree.roots();

    try testing.expectEqual(@as(usize, 3), roots.len);

    const quote_node = tree.node(roots[0]);
    try testing.expectEqual(ast.NodeTag.quote, quote_node.tag);
    const quoted = tree.children(roots[0]);
    try testing.expectEqual(@as(usize, 1), quoted.len);
    try testing.expectEqualStrings("foo", tree.symbolName(quoted[0]));

    const syntax_node = tree.node(roots[1]);
    try testing.expectEqual(ast.NodeTag.syntax_quote, syntax_node.tag);
    const syntax_children = tree.children(roots[1]);
    try testing.expectEqual(@as(usize, 1), syntax_children.len);
    const list_children = tree.children(syntax_children[0]);
    try testing.expectEqualStrings("a", tree.symbolName(list_children[0]));
    try testing.expectEqual(ast.NodeTag.unquote, tree.node(list_children[1]).tag);
    try testing.expectEqualStrings("b", tree.symbolName(tree.children(list_children[1])[0]));
    try testing.expectEqual(ast.NodeTag.unquote_splicing, tree.node(list_children[2]).tag);
    try testing.expectEqualStrings("c", tree.symbolName(tree.children(list_children[2])[0]));

    const deref_node = tree.node(roots[2]);
    try testing.expectEqual(ast.NodeTag.deref, deref_node.tag);
    const derefed = tree.children(roots[2]);
    try testing.expectEqual(@as(usize, 1), derefed.len);
    try testing.expectEqualStrings("d", tree.symbolName(derefed[0]));
}

test "reader ast: metadata is generic source structure" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "(def ^:dynamic ^:private x 1)", .{});
    const tree = try p.parseAllAst();
    const root = tree.roots()[0];
    const children = tree.children(root);

    try testing.expectEqual(ast.NodeTag.list, tree.node(root).tag);
    try testing.expectEqualStrings("def", tree.symbolName(children[0]));
    try testing.expectEqual(ast.NodeTag.meta, tree.node(children[1]).tag);

    const first_meta = tree.children(children[1]);
    try testing.expectEqualStrings("dynamic", tree.keywordValue(first_meta[0]));
    try testing.expectEqual(ast.NodeTag.meta, tree.node(first_meta[1]).tag);

    const second_meta = tree.children(first_meta[1]);
    try testing.expectEqualStrings("private", tree.keywordValue(second_meta[0]));
    try testing.expectEqualStrings("x", tree.symbolName(second_meta[1]));
    try testing.expectEqual(@as(i64, 1), tree.integerValue(children[2]));
}

test "lexer: hash-cond" {
    var lex = Lexer.init("#?");
    const t = lex.next();
    try testing.expectEqual(TokenTag.hash_cond, t.tag);
    try testing.expectEqualStrings("#?", t.lexeme);
    try testing.expectEqual(TokenTag.eof, lex.next().tag);
}

test "lexer: hash-cond-splice" {
    var lex = Lexer.init("#?@");
    const t = lex.next();
    try testing.expectEqual(TokenTag.hash_cond_splice, t.tag);
    try testing.expectEqualStrings("#?@", t.lexeme);
    try testing.expectEqual(TokenTag.eof, lex.next().tag);
}

test "lexer: hash-cond adjacent to paren" {
    var lex = Lexer.init("#?(:clj 1)");
    try testing.expectEqual(TokenTag.hash_cond, lex.next().tag);
    try testing.expectEqual(TokenTag.lparen, lex.next().tag);
    try testing.expectEqual(TokenTag.keyword, lex.next().tag);
    try testing.expectEqual(TokenTag.integer, lex.next().tag);
    try testing.expectEqual(TokenTag.rparen, lex.next().tag);
}

test "lexer: hash-cond-splice adjacent to paren" {
    var lex = Lexer.init("#?@(:clj [1])");
    try testing.expectEqual(TokenTag.hash_cond_splice, lex.next().tag);
    try testing.expectEqual(TokenTag.lparen, lex.next().tag);
}

test "lexer: bare hash-question still hash_cond" {
    var lex = Lexer.init("#? ");
    try testing.expectEqual(TokenTag.hash_cond, lex.next().tag);
}

test "lexer: tagged literal #inst" {
    var lex = Lexer.init("#inst \"2020-01-01T00:00:00Z\"");
    const t = lex.next();
    try testing.expectEqual(TokenTag.tagged_literal, t.tag);
    try testing.expectEqualStrings("#inst", t.lexeme);
    try testing.expectEqual(TokenTag.string, lex.next().tag);
}

test "lexer: tagged literal stops at brace" {
    var lex = Lexer.init("#some.ns.Record{:a 1}");
    const t = lex.next();
    try testing.expectEqual(TokenTag.tagged_literal, t.tag);
    try testing.expectEqualStrings("#some.ns.Record", t.lexeme);
    try testing.expectEqual(TokenTag.lbrace, lex.next().tag);
}

test "lexer: namespaced map literals tokenize as .namespaced_map" {
    var explicit = Lexer.init("#:foo{:a 1}");
    const e = explicit.next();
    try testing.expectEqual(TokenTag.namespaced_map, e.tag);
    try testing.expectEqualStrings("#:foo", e.lexeme);
    try testing.expectEqual(TokenTag.lbrace, explicit.next().tag);

    var auto = Lexer.init("#::{:a 1}");
    const a = auto.next();
    try testing.expectEqual(TokenTag.namespaced_map, a.tag);
    try testing.expectEqualStrings("#::", a.lexeme);
    try testing.expectEqual(TokenTag.lbrace, auto.next().tag);

    var alias = Lexer.init("#::str {:a 1}"); // space before brace is allowed
    const al = alias.next();
    try testing.expectEqual(TokenTag.namespaced_map, al.tag);
    try testing.expectEqualStrings("#::str", al.lexeme);
    try testing.expectEqual(TokenTag.lbrace, alias.next().tag);
}

test "lexer: #= is a token of its own" {
    var lx = Lexer.init("#=a #=1 #=(b) #a= #=#=");
    for ([_]struct { TokenTag, []const u8 }{
        .{ .tagged_literal, "#=" }, .{ .symbol, "a" }, .{ .tagged_literal, "#=" },  .{ .integer, "1" },         .{ .tagged_literal, "#=" }, .{ .lparen, "(" },
        .{ .symbol, "b" },          .{ .rparen, ")" }, .{ .tagged_literal, "#a=" }, .{ .tagged_literal, "#=" }, .{ .tagged_literal, "#=" }, .{ .eof, "" },
    }) |want| {
        const t = lx.next();
        try testing.expectEqual(want[0], t.tag);
        try testing.expectEqualStrings(want[1], t.lexeme);
    }
}

test "lexer: explicit hash macros still take priority over tagged literal" {
    // #_ #' ## #? must match before the generic tagged-literal branch.
    var disc = Lexer.init("#_");
    try testing.expectEqual(TokenTag.hash_discard, disc.next().tag);
    var vq = Lexer.init("#'inc");
    try testing.expectEqual(TokenTag.var_quote, vq.next().tag);
    var sym = Lexer.init("##Inf");
    try testing.expectEqual(TokenTag.float, sym.next().tag);
}

test "diag: stray close paren records token and location" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "  )", .{});
    try testing.expectError(error.UnexpectedToken, p.parseAllAst());
    const d = p.diag orelse return error.TestExpectedDiag;
    try testing.expectEqual(error.UnexpectedToken, d.err);
    try testing.expectEqualStrings(")", d.lexeme);
    try testing.expectEqual(@as(u32, 1), d.line);
    try testing.expectEqual(@as(u32, 3), d.col);
}

test "diag: unterminated list reports eof location" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "(foo bar", .{});
    try testing.expectError(error.UnterminatedCollection, p.parseAllAst());
    const d = p.diag orelse return error.TestExpectedDiag;
    try testing.expectEqual(error.UnterminatedCollection, d.err);
}

test "diag: deepest token wins on second line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "(ok)\n(foo }", .{});
    try testing.expectError(error.UnexpectedToken, p.parseAllAst());
    const d = p.diag orelse return error.TestExpectedDiag;
    try testing.expectEqualStrings("}", d.lexeme);
    try testing.expectEqual(@as(u32, 2), d.line);
}

test "diag: clean parse leaves diag null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "(foo bar)", .{});
    var tree = try p.parseAllAst();
    tree.deinit();
    try testing.expect(p.diag == null);
}

test "lexer: hash-underscore is hash_discard" {
    var lex = Lexer.init("#_x");
    try testing.expectEqual(TokenTag.hash_discard, lex.next().tag);
    try testing.expectEqual(TokenTag.symbol, lex.next().tag);
}

test "regex node span starts at '#'" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src = "x #\"a+\"";
    var p = try Parser.init(arena.allocator(), src, .{});
    const tree = try p.parseAllAst();
    const re = tree.node(tree.roots()[1]);
    try testing.expectEqual(ast.NodeTag.regex, re.tag);
    try testing.expectEqual(@as(u32, 2), re.span.start);
    try testing.expectEqual(@as(u32, 7), re.span.end);
}

test "parser: tape is freed by deinit (non-arena allocator)" {
    var p = try Parser.init(testing.allocator, "(defn f [x] (+ x 1)) :k \"s\"", .{});
    defer p.deinit();
    var tree = try p.parseAllAst();
    defer tree.deinit();
    try testing.expectEqual(@as(usize, 3), tree.roots().len);
}

test "parser: initFromTape borrows the tape" {
    var t = try reader.tape.Tape.build(testing.allocator, "[1 2]");
    defer t.deinit(testing.allocator);
    var p = try Parser.initFromTape(testing.allocator, testing.allocator, t, .{});
    defer p.deinit();
    var tree = try p.parseAllAst();
    defer tree.deinit();
    try testing.expectEqual(ast.NodeTag.vector, tree.node(tree.roots()[0]).tag);
}

test "string \\u escapes decode to UTF-8" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Source bytes: "\u0041\u00e9\u20ac" — written with escaped backslashes so
    // no tool decodes them before the parser sees them.
    var p = try Parser.init(a, "\"\\u0041\\u00e9\\u20ac\"", .{});
    const tree = try p.parseAllAst();
    try std.testing.expectEqualStrings("A\xc3\xa9\xe2\x82\xac", tree.stringValue(tree.roots()[0]));
}

test "string \\b \\f escapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "\"a\\bb\\fc\"", .{});
    const tree = try p.parseAllAst();
    try std.testing.expectEqualStrings("a\x08b\x0cc", tree.stringValue(tree.roots()[0]));
}

test "bad unicode escapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "\"\\u12\"", "\"\\uZZZZ\"", "\"\\uD800\"", "\"\\u\"", "\"\\u+041\"", "\"\\u0_41\"" }) |src| {
        var p = try Parser.init(arena.allocator(), src, .{});
        try std.testing.expectError(error.UnexpectedToken, p.parseAllAst());
        try std.testing.expect(p.diag != null);
    }
}

test "string \\u surrogate pair decodes to one 4-byte codepoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // U+1F600 as the pair \uD83D\uDE00, between plain bytes.
    var p = try Parser.init(arena.allocator(), "\"a\\uD83D\\uDE00b\"", .{});
    const tree = try p.parseAllAst();
    try std.testing.expectEqualStrings("a\xf0\x9f\x98\x80b", tree.stringValue(tree.roots()[0]));
}

test "lone or misordered surrogate escapes are rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "\"\\uD83D\"", // lone high at end
        "\"\\uD83Dx\"", // high then a plain byte
        "\"\\uD83D\\n\"", // high then another escape
        "\"\\uD83D\\u0041\"", // high then a BMP escape
        "\"\\uD83D\\uD83D\"", // high then high
        "\"\\uDE00\"", // lone low
        "\"\\uDE00\\uD83D\"", // low then high
        "\"\\uD83D\\uDE0\"", // truncated low
    }) |src| {
        var p = try Parser.init(arena.allocator(), src, .{});
        try std.testing.expectError(error.UnexpectedToken, p.parseAllAst());
        try std.testing.expect(p.diag != null);
    }
}

test "character \\u literal wants exactly 4 hex digits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "\\u+041", "\\u0_41", "\\u-041", "\\uZZZZ" }) |src| {
        var p = try Parser.init(arena.allocator(), src, .{});
        try std.testing.expectError(error.UnexpectedToken, p.parseAllAst());
    }
    var p = try Parser.init(arena.allocator(), "\\u00e9", .{});
    const tree = try p.parseAllAst();
    try std.testing.expectEqual(@as(u21, 0xe9), tree.characterValue(tree.roots()[0]));
}

test "ratio literals reduce" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "2/4 4/2 -3/6 0/5", .{});
    const tree = try p.parseAllAst();
    const r = tree.roots();
    try std.testing.expectEqual(@as(i128, 1), tree.ratioValue(r[0]).numerator);
    try std.testing.expectEqual(@as(u128, 2), tree.ratioValue(r[0]).denominator);
    try std.testing.expectEqual(ast.NodeTag.integer, tree.node(r[1]).tag);
    try std.testing.expectEqual(@as(i64, 2), tree.integerValue(r[1]));
    try std.testing.expectEqual(@as(i128, -1), tree.ratioValue(r[2]).numerator);
    try std.testing.expectEqual(@as(i64, 0), tree.integerValue(r[3]));
}

test "ratio reduction overflowing i64 becomes a big int with no leading plus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "20000000000000000000/2", .{});
    const tree = try p.parseAllAst();
    try std.testing.expectEqualStrings("10000000000000000000", tree.bigIntValue(tree.roots()[0]));
}

test "ratio reduction with negative numerator overflowing i64 becomes a negative big int" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "-20000000000000000000/2", .{});
    const tree = try p.parseAllAst();
    try std.testing.expectEqualStrings("-10000000000000000000", tree.bigIntValue(tree.roots()[0]));
}

// Controller ruling R4: gcd(0, d) == d, and d can be maxInt(u128)-sized (2^127),
// which does not fit i128 — must not panic on an unchecked cast. Also covers the
// i128::min numerator whose magnitude (2^127) has no positive i128 representation.
test "ratio reduction at i128 magnitude boundaries does not crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "0/170141183460469231731687303715884105728 " ++
        "-170141183460469231731687303715884105728/170141183460469231731687303715884105728 " ++
        "-170141183460469231731687303715884105728/3", .{});
    const tree = try p.parseAllAst();
    const r = tree.roots();
    try std.testing.expectEqual(ast.NodeTag.integer, tree.node(r[0]).tag);
    try std.testing.expectEqual(@as(i64, 0), tree.integerValue(r[0]));
    try std.testing.expectEqual(ast.NodeTag.integer, tree.node(r[1]).tag);
    try std.testing.expectEqual(@as(i64, -1), tree.integerValue(r[1]));
    try std.testing.expectEqual(ast.NodeTag.ratio, tree.node(r[2]).tag);
    try std.testing.expectEqual(std.math.minInt(i128), tree.ratioValue(r[2]).numerator);
    try std.testing.expectEqual(@as(u128, 3), tree.ratioValue(r[2]).denominator);
}

test "big literals strip leading plus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "+12N +1.5M", .{});
    const tree = try p.parseAllAst();
    try std.testing.expectEqualStrings("12", tree.bigIntValue(tree.roots()[0]));
    try std.testing.expectEqualStrings("1.5", tree.bigDecimalValue(tree.roots()[1]));
}

// --- Parser Options: dialect + read-cond (clz#456 part 3, T2) ---

fn expectDialectError(src: []const u8, opts: reader.parser.Options, msg: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), src, opts);
    try std.testing.expectError(error.UnexpectedToken, p.parseAllAst());
    try std.testing.expectEqualStrings(msg, p.diag.?.msg.?);
}

test "edn dialect rejects source-only syntax" {
    const edn: reader.parser.Options = .{ .dialect = .edn, .read_cond = .reject };
    try expectDialectError("'a", edn, "' not allowed in EDN");
    try expectDialectError("`a", edn, "` not allowed in EDN");
    try expectDialectError("~a", edn, "~ not allowed in EDN");
    try expectDialectError("~@a", edn, "~@ not allowed in EDN");
    try expectDialectError("@a", edn, "@ not allowed in EDN");
    try expectDialectError("#'a", edn, "#' not allowed in EDN");
    try expectDialectError("#(a)", edn, "#( not allowed in EDN");
    try expectDialectError("#\"r\"", edn, "#\" not allowed in EDN");
    try expectDialectError("::a", edn, "Invalid token: ::");
    try expectDialectError("#::{:a 1}", edn, "Invalid token: ::");
    try expectDialectError("#?(:clj 1)", edn, "Conditional read not allowed");
}

test "edn dialect accepts meta, nsmap, discard, symbolic, tags, sets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "^:a [1] #:x{:a 1} #_ 1 ##Inf #inst \"2020-01-01\" #{1}", .{ .dialect = .edn, .read_cond = .reject });
    const tree = try p.parseAllAst();
    try std.testing.expectEqual(@as(usize, 5), tree.roots().len);
}

test "source dialect read_cond reject" {
    try expectDialectError("#?(:clj 1)", .{ .read_cond = .reject }, "Conditional read not allowed");
    try expectDialectError("[#?@(:clj [1])]", .{ .read_cond = .reject }, "Conditional read not allowed");
}

test "failedAtEnd distinguishes incomplete from malformed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const incomplete = [_][]const u8{ "(a", "[1 2", "{:a", "'", "^:m", "#_", "#inst", "\"abc", "#\"ab", "#?(:clj", "`(a ~", "#:x{" };
    for (incomplete) |src| {
        var p = try Parser.init(arena.allocator(), src, .{});
        _ = p.parseFormAst() catch {
            try std.testing.expect(p.failedAtEnd());
            continue;
        };
        return error.TestExpectedError;
    }
    const malformed = [_][]const u8{ ")", "(a]", "{:a}", "#?(1 2)" };
    for (malformed) |src| {
        var p = try Parser.init(arena.allocator(), src, .{});
        _ = p.parseFormAst() catch {
            try std.testing.expect(!p.failedAtEnd());
            continue;
        };
        return error.TestExpectedError;
    }
}

test "failedAtEnd is false for what no more input repairs, up to the end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const Case = struct { []const u8, ?[]const u8, []const u8 };
    for ([_]Case{
        .{ "[#?@(:clj 1)", reader.parser.COND_SPLICE_NO_LIST, "1" },
        .{ "#?@(:clj {1 2} 3)", reader.parser.COND_SPLICE_NO_LIST, "{1 2}" },
        .{ "#?\"abc", reader.parser.COND_NO_LIST, "\"abc" },
        .{ "[#?@#", reader.parser.COND_NO_LIST, "#" },
        .{ "#:a \"b", reader.parser.NS_MAP_NO_MAP, "\"b" },
        .{ "\"\\q abc", reader.parser.UNSUPPORTED_ESCAPE, "\\q" },
        .{ "[a \"x\\ug", reader.parser.INVALID_UNICODE_ESCAPE, "\\ug" },
        .{ "\"\\400", reader.parser.OCTAL_RANGE, "\"\\400" },
        .{ "\"\\18 a", reader.parser.INVALID_DIGIT, "8" },
        // A surrogate half alone: no value, and no message of the JVM's.
        .{ "\"\\uD83Dx", null, "\"\\uD83Dx" },
        .{ "\"\\uDE00", null, "\"\\uDE00" },
        .{ "\"\\uD83D\\n", null, "\"\\uD83D\\n" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        var p = try Parser.init(arena.allocator(), c[0], .{});
        try testing.expect(std.meta.isError(p.parseAllAst()));
        try testing.expect(!p.failedAtEnd());
        const d = p.diag.?;
        if (c[1]) |msg| try testing.expectEqualStrings(msg, d.msg orelse "") else try testing.expectEqual(null, d.msg);
        try testing.expectEqualStrings(c[2], d.lexeme);
    }
    // A regex is an error in EDN before its quote is closed.
    for ([_][]const u8{ "#\"", "#\"abc", "[1 #\"a\\" }) |src| {
        errdefer std.debug.print("{s}\n", .{src});
        var p = try Parser.init(arena.allocator(), src, .{ .dialect = .edn });
        try testing.expect(std.meta.isError(p.parseAllAst()));
        try testing.expect(!p.failedAtEnd());
        try testing.expectEqualStrings("#\" not allowed in EDN", p.diag.?.msg orelse "");
    }
    // An escape that is only cut short may go on.
    for ([_][]const u8{
        "\"\\",      "\"\\u",       "\"\\u0",       "\"\\u004",        "\"\\1",                "\"\\40",
        "\"\\uD83D", "\"\\uD83D\\", "\"\\uD83D\\u", "\"\\uD83D\\uDE0", "\"\\n \\uD83D\\uDE00", "#\"\\q",
        "#",         "[\\",         "#?",           "#?@",             "#:a",                  "[#?@(:clj 1",
    }) |src| {
        errdefer std.debug.print("{s}\n", .{src});
        var p = try Parser.init(arena.allocator(), src, .{});
        try testing.expect(std.meta.isError(p.parseAllAst()));
        try testing.expect(p.failedAtEnd());
        try testing.expectEqual(null, p.diag.?.msg);
    }
    // At the nesting limit no form can follow a prefix, but a closer can
    // follow a bracket.
    const limit = reader.parser.MAX_DEPTH;
    for ([_]struct { []const u8, usize, []const u8, bool }{
        .{ "'", limit, "", false },       .{ "#_", limit, " ", false },       .{ "^", limit, "", false },
        .{ "[", limit - 1, "'", false },  .{ "[", limit, "\"a", false },      .{ "'", limit - 1, "", true },
        .{ "[", limit, "", true },        .{ "[", limit - 1, "'(", false },   .{ "[", limit - 2, "'(", true },
        .{ "[", limit - 1, "#?(", true }, .{ "[", limit - 1, "#?@( ", true }, .{ "[", limit - 1, "#?(:clj", false },
    }) |c| {
        const src = try std.mem.concat(arena.allocator(), u8, &.{ try strTimes(arena.allocator(), c[0], c[1]), c[2] });
        errdefer std.debug.print("{d} of {s}, then {s}\n", .{ c[1], c[0], c[2] });
        var p = try Parser.init(arena.allocator(), src, .{});
        try testing.expect(std.meta.isError(p.parseAllAst()));
        try testing.expectEqual(c[3], p.failedAtEnd());
        if (c[3]) try testing.expectEqual(null, p.diag.?.msg) else try testing.expectEqualStrings(reader.parser.TOO_DEEP, p.diag.?.msg.?);
    }
}

fn strTimes(a: std.mem.Allocator, s: []const u8, n: usize) ![]const u8 {
    const out = try a.alloc(u8, s.len * n);
    for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
    return out;
}

test "consumedEnd is the end of the last consumed token" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "#?(:clj 1) :x", .{});
    _ = try p.parseFormAst();
    try std.testing.expectEqual(@as(u32, 10), p.consumedEnd());
    var q = try Parser.init(arena.allocator(), "  abc def", .{});
    _ = try q.parseFormAst();
    try std.testing.expectEqual(@as(u32, 5), q.consumedEnd());
}

test "parser: #() rejects %N past MAX_FN_ARG before synthesizing parameters (clz#583)" {
    // `%4000000000` fits a u32 and used to synthesize 4e9 symbols; the 20-digit
    // one overflowed the parse and was silently read as a plain symbol.
    const cases = [_]struct { src: []const u8, col: u32, lexeme: []const u8 }{
        .{ .src = "#(%21)", .col = 3, .lexeme = "%21" },
        .{ .src = "#(%4000000000)", .col = 3, .lexeme = "%4000000000" },
        .{ .src = "#(%99999999999999999999)", .col = 3, .lexeme = "%99999999999999999999" },
        .{ .src = "#(+ %1 [{:k '%4294967296}])", .col = 14, .lexeme = "%4294967296" },
        .{ .src = "#(a [(%21)])", .col = 7, .lexeme = "%21" },
    };
    for (cases) |c| {
        // A budget far below what one parameter per index would take.
        var buf: [64 << 10]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        var p = try Parser.init(fba.allocator(), c.src, .{});
        try testing.expectError(error.UnexpectedToken, p.parseAllAst());
        const d = p.diag.?;
        try testing.expectEqualStrings("arg literal exceeds %20", d.msg.?);
        try testing.expectEqualStrings(c.lexeme, d.lexeme);
        try testing.expectEqual(@as(u32, 1), d.line);
        try testing.expectEqual(c.col, d.col);
        try testing.expect(!p.failedAtEnd());
    }
}

test "parser: a map or set literal with a repeated key is a syntax error wherever it is read (clz#560)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // JVM 1.12.6 throws "Duplicate key: <key>" reading each of these.
    const cases = [_]struct { src: []const u8, col: u32, key: []const u8 }{
        .{ .src = "#{1 1}", .col = 5, .key = "1" },
        .{ .src = "{:a 1 :a 2}", .col = 7, .key = ":a" },
        .{ .src = "#{a a}", .col = 5, .key = "a" },
        .{ .src = "{(f) 1 (f) 2}", .col = 8, .key = "(f)" },
        .{ .src = "#{(rand) (rand)}", .col = 10, .key = "(rand)" },
        .{ .src = "#{^:x a a}", .col = 9, .key = "a" },
        .{ .src = "#{[^:x a] [a]}", .col = 11, .key = "[a]" },
        // Metadata is no part of a key, on a collection literal either (clz#529).
        .{ .src = "#{^:a {:k 1} {:k 1}}", .col = 14, .key = "{:k 1}" },
        .{ .src = "{^:a {:k 1} 1 ^:b {:k 1} 2}", .col = 15, .key = "^:b {:k 1}" },
        .{ .src = "#{^{:a 1} [1] ^{:b 2} [1]}", .col = 15, .key = "^{:b 2} [1]" },
        .{ .src = "#{0.0 -0.0}", .col = 7, .key = "-0.0" },
        .{ .src = "#{\"s\" \\c \"s\"}", .col = 10, .key = "\"s\"" },
        .{ .src = "#{'a 'a}", .col = 6, .key = "'a" },
        .{ .src = "#{@a @a}", .col = 6, .key = "@a" },
        .{ .src = "#{{:k [1 #{2}]} {:k [1 #{2}]}}", .col = 17, .key = "{:k [1 #{2}]}" },
        .{ .src = "#(#{% %})", .col = 7, .key = "%" },
        // Never evaluated, read all the same.
        .{ .src = "[#_#{1 1} 2]", .col = 8, .key = "1" },
        .{ .src = "[#_{:a 1 :a 2}]", .col = 10, .key = ":a" },
        .{ .src = "(comment {:a 1 :a 2})", .col = 16, .key = ":a" },
        .{ .src = "#?(:cljs #{1 1} :clj 2)", .col = 14, .key = "1" },
        .{ .src = "(when x #{1 1})", .col = 13, .key = "1" },
        .{ .src = "`#{1 1}", .col = 6, .key = "1" },
        .{ .src = "'{:a 1 :a 2}", .col = 8, .key = ":a" },
        .{ .src = "#{1 2 3 4 5 6 7 8 9 10 11 12 [x] 14 [x]}", .col = 37, .key = "[x]" },
        .{ .src = "{1 0 2 0 3 0 4 0 5 0 6 0 7 0 8 0 9 0 :k 0 11 0 :k 0}", .col = 48, .key = ":k" },
        // Past PAIRWISE_MAX keys: the sorted path.
        .{ .src = "#{0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 [x] 33 [x]}", .col = 96, .key = "[x]" },
        .{ .src = "{0 0 1 0 2 0 3 0 4 0 5 0 6 0 7 0 8 0 9 0 10 0 11 0 12 0 13 0 14 0 15 0 16 0 17 0 18 0 19 0 20 0 21 0 22 0 23 0 24 0 25 0 26 0 27 0 28 0 29 0 30 0 31 0 :k 0 33 0 :k 0}", .col = 162, .key = ":k" },
    };
    for (cases) |c| {
        var p = try Parser.init(a, c.src, .{});
        try testing.expectError(error.UnexpectedToken, p.parseAllAst());
        const d = p.diag.?;
        try testing.expectEqualStrings("Duplicate key", d.msg.?);
        try testing.expectEqualStrings(c.key, d.lexeme);
        try testing.expectEqual(@as(u32, 1), d.line);
        try testing.expectEqual(c.col, d.col);
        try testing.expect(!p.failedAtEnd());
    }

    // The JVM reads each of these: distinct forms, or forms that read as
    // distinct values (a gensym per `#()` / `x#`, two regex patterns).
    const reads = [_][]const u8{
        "#{1 2}",                                                "{:a 1 :b 1}",  "#{a b}",            "#{:a ::a}",
        "#{[a] [b]}",                                            "#{(f) (f 1)}", "#{\"1\" 1 \\1 :1}", "{:a {:a 1} :b {:a 1}}",
        "#{#(inc %) #(inc %)}",                                  "#{`a# `a#}",   "#{#\"a\" #\"a\"}",  "#{[1 2] [2 1]}",
        "#{nil false}",                                          "#{1 1.5}",     "#{a 'a}",           "#{}",
        "#{1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20}",
    };
    for (reads) |src| {
        var p = try Parser.init(a, src, .{});
        _ = try p.parseAllAst();
    }

    // A `#(...)` is not the `(fn [%1] ...)` it reads as (the JVM gives it
    // gensym parameters), on either side, pairwise or sorted (past
    // `PAIRWISE_MAX` keys).
    var filler: []const u8 = "";
    var map_filler: []const u8 = "";
    for (0..40) |k| {
        filler = try std.fmt.allocPrint(a, "{s} {d}", .{ filler, k });
        map_filler = try std.fmt.allocPrint(a, "{s} :k{d} 0", .{ map_filler, k });
    }
    for ([_][2][]const u8{
        .{ "(fn [%1] (inc %1))", "#(inc %1)" },
        .{ "(fn [%] (inc %))", "#(inc %)" },
        .{ "(fn [%1 & %&] (f %1 %&))", "#(f %1 %&)" },
        .{ "[(fn [%1] (inc %1))]", "[#(inc %1)]" },
    }) |pair| {
        for ([_][]const u8{ "", filler }) |more| {
            for ([_][2]usize{ .{ 0, 1 }, .{ 1, 0 } }) |ix| {
                const set = try std.mem.concat(a, u8, &.{ "#{", pair[ix[0]], " ", pair[ix[1]], more, "}" });
                var ps = try Parser.init(a, set, .{});
                _ = try ps.parseAllAst();
                const map = try std.mem.concat(a, u8, &.{ "{", pair[ix[0]], " 1 ", pair[ix[1]], " 2", if (more.len > 0) map_filler else "", "}" });
                var pm = try Parser.init(a, map, .{});
                _ = try pm.parseAllAst();
            }
        }
    }

    // Several repeats: the first repeating key in source order, pairwise
    // and sorted.
    for ([_][]const u8{ "", filler }) |more| {
        const src = try std.mem.concat(a, u8, &.{ "#{", more, " z y x w v b a b a}" });
        var multi = try Parser.init(a, src, .{});
        try testing.expectError(error.UnexpectedToken, multi.parseAllAst());
        try testing.expectEqualStrings("b", multi.diag.?.lexeme);
        try testing.expectEqual(@as(u32, @intCast(src.len - 3)), multi.diag.?.col);
    }

    // Past 128 keys the sort array moves from the stack to the scratch allocator.
    var big: std.ArrayListUnmanaged(u8) = .empty;
    try big.appendSlice(a, "#{");
    for (0..1000) |i| try big.print(a, "k{d} ", .{i});
    const distinct = try std.mem.concat(a, u8, &.{ big.items, "}" });
    var ok = try Parser.init(a, distinct, .{});
    _ = try ok.parseAllAst();
    const repeated = try std.mem.concat(a, u8, &.{ big.items, "k500}" });
    var bad = try Parser.init(a, repeated, .{});
    try testing.expectError(error.UnexpectedToken, bad.parseAllAst());
    try testing.expectEqualStrings("Duplicate key", bad.diag.?.msg.?);
    try testing.expectEqualStrings("k500", bad.diag.?.lexeme);
    try testing.expectEqual(@as(u32, @intCast(big.items.len + 1)), bad.diag.?.col);
}

/// Node pairs the duplicate-key check compares while parsing `src`.
fn dupKeyWork(a: std.mem.Allocator, src: []const u8) !usize {
    var p = try Parser.init(a, src, .{});
    const before = reader.dup_keys.test_node_pairs;
    _ = try p.parseAllAst();
    return reader.dup_keys.test_node_pairs - before;
}

test "parser: the duplicate-key check's work is bounded on adversarial literals (clz#560)" {
    // Wall time is not asserted; the count of node pairs compared is.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src: std.ArrayListUnmanaged(u8) = .empty;

    // 2,000 keys that collide in one bucket of the hash table an earlier
    // version used (Wyhash, seed 0, tag byte 2 ++ i64; low 12 bits zero, so
    // one slot of its 4,096): linear probing then, 1.8e9 probes at
    // 60,000 keys. A sort has no bucket to aim at.
    const n_flood = 2_000;
    try src.appendSlice(a, "#_#{");
    var found: usize = 0;
    var i: i64 = 1;
    while (found < n_flood) : (i += 1) {
        var h = std.hash.Wyhash.init(0);
        h.update(&.{2});
        h.update(std.mem.asBytes(&i));
        if (h.final() & 0xFFF != 0) continue;
        try src.print(a, "{d} ", .{i});
        found += 1;
    }
    try src.appendSlice(a, "}");
    // n log2 n is 2.2e4; pdq stays within a small multiple of it.
    try testing.expect(try dupKeyWork(a, src.items) < 40 * n_flood);

    // 60,000 keys with one sketch (same class, length and ends): every
    // comparison of the sort is a full one, and there are still O(n log n).
    const n_tie = 60_000;
    src.clearRetainingCapacity();
    try src.appendSlice(a, "#{");
    for (0..n_tie) |k| try src.print(a, "kkk{d:0>5}kkk ", .{k});
    try src.appendSlice(a, "}");
    try testing.expect(try dupKeyWork(a, src.items) < 40 * n_tie);

    // A big key under 500 nested sets is not rewalked per level: each
    // level's 9 keys differ at their first node.
    const levels = 500;
    const n_ints = 150_000;
    src.clearRetainingCapacity();
    for (0..levels) |_| try src.appendSlice(a, "#{0 1 2 3 4 5 6 7 ");
    try src.appendSlice(a, "[");
    for (0..n_ints) |k| try src.print(a, "{d} ", .{k});
    try src.appendSlice(a, "]");
    for (0..levels) |_| try src.appendSlice(a, "}");
    // 9 keys with 9 sketches per level: no full comparison at all.
    try testing.expectEqual(@as(usize, 0), try dupKeyWork(a, src.items));

    // Up to PAIRWISE_MAX keys with one sketch (vectors of one length): every
    // pair is compared in full, at most PAIRWISE_MAX^2 / 2 per literal.
    const n_small = 2_000;
    src.clearRetainingCapacity();
    for (0..n_small) |_| {
        try src.appendSlice(a, "#{");
        for (0..32) |k| try src.print(a, "[0 1 2 3 {d}] ", .{k});
        try src.appendSlice(a, "} ");
    }
    // One node pair for the vectors and one per element.
    try testing.expectEqual(@as(usize, n_small * (32 * 31 / 2) * 6), try dupKeyWork(a, src.items));

    // The remaining worst case: n keys sharing a long prefix cost
    // O(n log n) comparisons of prefix length each, O(S log n) in all.
    const n_keys = 20_000;
    const prefix = 40;
    src.clearRetainingCapacity();
    try src.appendSlice(a, "#{");
    for (0..n_keys) |k| {
        try src.appendSlice(a, "[");
        for (0..prefix) |j| try src.print(a, "{d} ", .{j});
        try src.print(a, "{d}] ", .{k});
    }
    try src.appendSlice(a, "}");
    // S = n_keys * (prefix + 2) nodes; log2 n is 14.3.
    try testing.expect(try dupKeyWork(a, src.items) < 40 * n_keys * (prefix + 2));

    // Equal sets or maps in every key at every level: a level that compared
    // its equal parts anew would cost four times the one below it, for twice
    // the text. 2^12 - 1 literals, at most 12 nodes each.
    for ([_][3][]const u8{ .{ "#{[", " 0] [", " 1]}" }, .{ "{[", " 0] 0 [", " 1] 0}" }, .{ "{0 #{[", " 0] [", " 1]}}" } }) |around| {
        var nested: []const u8 = "a";
        for (0..12) |_| nested = try std.mem.concat(a, u8, &.{ around[0], nested, around[1], nested, around[2] });
        const source = try std.fmt.allocPrint(a, "#{{[{s} 0] [{s} 1]}}", .{ nested, nested });
        try testing.expect(try dupKeyWork(a, source) < 40 * 12 * (1 << 12));
    }
}

test "parser: a chain of metadata is checked in time linear in its length" {
    // Each link once asked anew what the end of the chain is.
    const links = 400;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var src: std.ArrayListUnmanaged(u8) = .empty;
    for ([_][]const u8{ "x ", "1" }) |target| {
        for (0..links) |_| try src.appendSlice(arena.allocator(), "^a ");
        try src.appendSlice(arena.allocator(), target);
    }
    const before = reader.dup_keys.test_target_steps;
    try expectFailure(src.items, .{}, "Metadata can only be applied to IMetas", "1");
    try testing.expect(reader.dup_keys.test_target_steps - before <= 4 * links);
}

test "parser: a hash of one tree is not taken for another's" {
    // Node ids start again with each tree. The second literal's equal sets
    // have the ids that the first one's different sets had.
    const a = testing.allocator;
    var tape = try reader.tape.Tape.build(a, "#{#{1} #{2}} #{#{3} #{3}}");
    defer tape.deinit(a);
    var p = try Parser.initFromTape(a, a, tape, .{});
    defer p.deinit();
    var first = try p.parseRangeAst(8);
    defer first.deinit();
    try testing.expectError(error.UnexpectedToken, p.parseRangeAst(tape.len() - 1));
    try testing.expectEqualStrings("Duplicate key", p.diag.?.msg.?);
}

test "parser: a failed allocation in the duplicate-key check is OutOfMemory" {
    const a = testing.allocator;
    // The `1` makes room for the roots: past the check nothing allocates, so
    // a failure in it that is lost shows. In turn the memo's first block, the
    // sorted elements of equal sets, and the memo growing in a sort, of keys
    // on the stack and off it.
    try testing.checkAllAllocationFailures(a, parseOnce, .{"1 #{#{a 1} #{a 2}}"});
    try testing.checkAllAllocationFailures(a, parseOnce, .{"1 #{[#{a b} 0] [#{b a} 1]}"});
    for ([_]usize{ 40, 200 }) |n| {
        var src: std.ArrayListUnmanaged(u8) = .empty;
        defer src.deinit(a);
        try src.appendSlice(a, "1 #{");
        for (0..n) |i| try src.print(a, "#{{a {d}}} ", .{i});
        try src.appendSlice(a, "}");
        try testing.checkAllAllocationFailures(a, parseOnce, .{src.items});
    }
}

fn parseOnce(a: std.mem.Allocator, src: []const u8) !void {
    var p = try Parser.init(a, src, .{});
    defer p.deinit();
    var tree = try p.parseAllAst();
    tree.deinit();
}

test "literal decoders report values and malformed lexemes directly" {
    const decodeInt = reader.parser.decodeInteger;
    try testing.expectEqual(@as(i64, 15), decodeInt("017").integer);
    try testing.expectEqual(@as(i64, 31), decodeInt("0x1f").integer);
    try testing.expectEqual(@as(i64, 5), decodeInt("010/2").integer);
    try testing.expectEqual(@as(i128, 1), decodeInt("2/4").ratio.numerator);
    try testing.expectEqual(@as(u128, 2), decodeInt("2/4").ratio.denominator);
    try testing.expect(decodeInt("08") == .invalid);
    try testing.expect(decodeInt("3/0") == .invalid);

    const decodeFloat = reader.parser.decodeFloat;
    try testing.expectEqual(@as(f64, 3.5), decodeFloat("3.5").float);
    try testing.expectEqualStrings("1.5", decodeFloat("+1.5M").big_decimal);
    try testing.expect(std.math.isNan(decodeFloat("##NaN").float));
    try testing.expect(decodeFloat("1e+") == .invalid);

    try testing.expectEqual(@as(?u21, '\n'), reader.parser.decodeCharacter("\\newline"));
    try testing.expectEqual(@as(?u21, 'A'), reader.parser.decodeCharacter("\\u0041"));
    try testing.expectEqual(@as(?u21, null), reader.parser.decodeCharacter("\\uD800"));

    const unescaped = try Parser.unescape(testing.allocator, "a\\nb");
    defer testing.allocator.free(unescaped);
    try testing.expectEqualStrings("a\nb", unescaped);
    try testing.expectError(error.BadEscape, Parser.unescape(testing.allocator, "\\q"));
}

test "parser syntax: multiple forms, discards, and wrappers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { src: []const u8, tags: []const ast.NodeTag }{
        .{ .src = "nil true false 42 \"s\"", .tags = &.{ .nil, .boolean, .boolean, .integer, .string } },
        .{ .src = "#_ x y", .tags = &.{.symbol} },
        .{ .src = "'#_ a b", .tags = &.{.quote} },
        .{ .src = "(a #_ b c)", .tags = &.{.list} },
        .{ .src = "[1 #_ 2 3]", .tags = &.{.vector} },
        .{ .src = "{:a 1 :b 2} #{x y}", .tags = &.{ .map, .set } },
        .{ .src = "#inst \"2020-01-01\" #:ns{:a 1}", .tags = &.{ .tagged_literal, .namespaced_map } },
    };
    for (cases) |case| {
        var p = try Parser.init(arena.allocator(), case.src, .{});
        const tree = try p.parseAllAst();
        try testing.expectEqual(case.tags.len, tree.roots().len);
        for (case.tags, tree.roots()) |tag, id| try testing.expectEqual(tag, tree.node(id).tag);
    }
    var p = try Parser.init(arena.allocator(), "(a #_ b c) [1 #_ 2 3] '#_ a b", .{});
    const tree = try p.parseAllAst();
    try testing.expectEqual(@as(usize, 2), tree.children(tree.roots()[0]).len);
    try testing.expectEqual(@as(usize, 2), tree.children(tree.roots()[1]).len);
    try testing.expectEqualStrings("b", tree.symbolName(tree.children(tree.roots()[2])[0]));
}

test "parser syntax: numeric spellings follow JVM octal, radix, and ratio rules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const good = [_]struct { src: []const u8, value: i64 }{
        .{ .src = "0", .value = 0 },
        .{ .src = "00", .value = 0 },
        .{ .src = "-0", .value = 0 },
        .{ .src = "017", .value = 15 },
        .{ .src = "-017", .value = -15 },
        .{ .src = "+017", .value = 15 },
        .{ .src = "0777", .value = 511 },
        .{ .src = "08/2", .value = 4 },
        .{ .src = "010/2", .value = 5 },
        .{ .src = "0x1F", .value = 31 },
        .{ .src = "8r17", .value = 15 },
        .{ .src = "36rZ", .value = 35 },
        .{ .src = "2r1000000000000000000000000000000", .value = 1073741824 },
    };
    for (good) |case| {
        var p = try Parser.init(arena.allocator(), case.src, .{});
        const tree = try p.parseAllAst();
        try testing.expectEqual(case.value, tree.integerValue(tree.roots()[0]));
    }
    for ([_][]const u8{ "08", "09", "-08", "+08", "018", "0178", "08N", "019N", "08r17", "0r0", "00r1", "37r1", "1r0", "3/0" }) |src| {
        var p = try Parser.init(arena.allocator(), src, .{});
        try testing.expectError(error.UnexpectedToken, p.parseAllAst());
    }
}

test "parser syntax: an integer in any radix but ten has up to 128 bits" {
    const zeros: [128]u8 = @splat('0');
    const ones: [128]u8 = @splat('1');
    const sevens: [42]u8 = @splat('7');
    const effs: [32]u8 = @splat('F');
    const MAX = "340282366920938463463374607431768211455";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "2r1" ++ zeros[0..63], "9223372036854775808" }, .{ "36r1Y2P0IJ32E8E8", "9223372036854775808" },
        .{ "-36r1Y2P0IJ32E8E9", "-9223372036854775809" },  .{ "16rFFFFFFFFFFFFFFFF", "18446744073709551615" },
        .{ "36rf5lxx1zz5pnorynqglhzmsp33", MAX },          .{ "2r" ++ ones, MAX },
        .{ "03" ++ sevens, MAX },                          .{ "0x" ++ effs, MAX },
        .{ "-2r" ++ ones, "-" ++ MAX },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        var p = try Parser.init(a, c[0], .{});
        const tree = try p.parseAllAst();
        try testing.expectEqualStrings(c[1], tree.bigIntValue(tree.roots()[0]));
    }
    // Around the ends of a long, and the limit itself, in every notation.
    for (1..37) |n| {
        // 1 stands for `0x`; octal is `8` with its own prefix as well.
        const base: u8 = if (n == 1) 16 else @intCast(n);
        if (base == 10) continue;
        const prefixes: []const []const u8 = if (n == 1) &.{"0x"} else if (n == 8) &.{ "8r", "0" } else &.{try std.fmt.allocPrint(a, "{d}r", .{n})};
        for (prefixes) |prefix| {
            const long: u128 = 1 << 63;
            for ([_]struct { []const u8, u128, bool }{ .{ "", long - 1, false }, .{ "", long, true }, .{ "-", long, false }, .{ "-", long + 1, true }, .{ "", std.math.maxInt(u128), true } }) |c| {
                const src = try std.mem.concat(a, u8, &.{ c[0], prefix, try digitsIn(a, c[1], base) });
                errdefer std.debug.print("{s}\n", .{src});
                const want = try std.fmt.allocPrint(a, "{s}{d}", .{ c[0], c[1] });
                var p = try Parser.init(a, src, .{});
                const tree = try p.parseAllAst();
                const root = tree.roots()[0];
                try testing.expectEqual(if (c[2]) ast.NodeTag.big_int else .integer, tree.node(root).tag);
                try testing.expectEqualStrings(want, if (c[2]) tree.bigIntValue(root) else try std.fmt.allocPrint(a, "{d}", .{tree.integerValue(root)}));
            }
            // 2^128: the last digits that are the largest turn to 0, and the one before goes up.
            const over = try std.mem.concat(a, u8, &.{ "0", try digitsIn(a, std.math.maxInt(u128), base) });
            var i = over.len - 1;
            while (try std.fmt.charToDigit(over[i], base) == base - 1) : (i -= 1) over[i] = '0';
            over[i] = std.fmt.digitToChar(try std.fmt.charToDigit(over[i], base) + 1, .lower);
            const src = try std.mem.concat(a, u8, &.{ prefix, if (over[0] == '0') over[1..] else over });
            try expectFailure(src, .{}, reader.parser.INVALID_NUMBER, src);
        }
    }
    // The smallest long, and what is one digit past the limit.
    try testing.expectEqual(std.math.minInt(i64), reader.parser.decodeInteger("-2r1" ++ zeros[0..63]).integer);
    for ([_][]const u8{ "2r1" ++ zeros, "36rF5LXX1ZZ5PNORYNQGLHZMSP34", "04" ++ zeros[0..42], "0x1" ++ zeros[0..32], "10r5N" }) |src|
        try expectFailure(src, .{}, reader.parser.INVALID_NUMBER, src);
}

/// The digits of `n` in `base`.
fn digitsIn(a: std.mem.Allocator, n: u128, base: u8) ![]u8 {
    var buf: [128]u8 = undefined;
    var i = buf.len;
    var rest = n;
    while (rest > 0) : (rest /= base) {
        i -= 1;
        buf[i] = std.fmt.digitToChar(@intCast(rest % base), .lower);
    }
    return a.dupe(u8, buf[i..]);
}

test "parser syntax: the scale of a decimal fits an int" {
    for ([_][]const u8{
        "1e-2147483647M",   "1e2147483647M",     "1e2147483648M",  "1.5e2147483649M",                       "1e00000000000001M",
        "1.5e-2147483646M", "15.25e2147483650M", "1.e2147483648M", "1e+000000000000000000000002147483648M", "-0e-2147483647M",
    }) |src| try expectParses(src, .{});
    for ([_][]const u8{
        "1e-2147483648M", "1.5e-2147483647M", "1e2147483649M",                "15.25e2147483651M", "1e99999999999M",
        "0e99999999999M", "-1e-99999999999M", "1e9999999999999999999999999M", "+1e2147483649M",
    }) |src| try expectFailure(src, .{}, reader.parser.INVALID_NUMBER, src);
    // A double is infinite there, as on the JVM.
    try expectParses("1e99999999999", .{});
}

test "parser syntax: valid function placeholders and invalid indices" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(u32, 20), reader.parser.MAX_FN_ARG);
    for ([_][]const u8{ "#(+ % %2 %&)", "#(%20)", "[ % %1 %& %x ]" }) |src| {
        var p = try Parser.init(arena.allocator(), src, .{});
        const tree = try p.parseAllAst();
        try testing.expectEqual(@as(usize, 1), tree.roots().len);
    }
    for ([_][]const u8{ "#(%x)", "#(%+1)", "#(%1_0)", "#(%-1)", "#(%0)", "#(%020)", "#(%&x)", "#(a %%)", "#(%21)" }) |src| {
        var p = try Parser.init(arena.allocator(), src, .{});
        try testing.expectError(error.UnexpectedToken, p.parseAllAst());
    }
}

test "parser syntax: collection order, nesting, and consumed input" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "{:b 1 :a (+ 1 2)} #{1 (+ 1 2) :k} (def x (+ 1 2))", .{});
    const tree = try p.parseAllAst();
    const roots = tree.roots();
    try testing.expectEqual(@as(usize, 3), roots.len);
    try testing.expectEqual(ast.NodeTag.map, tree.node(roots[0]).tag);
    const map = tree.children(roots[0]);
    try testing.expectEqual(@as(usize, 4), map.len);
    try testing.expectEqualStrings("b", tree.keywordValue(map[0]));
    try testing.expectEqual(@as(i64, 1), tree.integerValue(map[1]));
    try testing.expectEqualStrings("a", tree.keywordValue(map[2]));
    try testing.expectEqual(ast.NodeTag.list, tree.node(map[3]).tag);
    try testing.expectEqual(ast.NodeTag.set, tree.node(roots[1]).tag);
    try testing.expectEqual(@as(usize, 3), tree.children(roots[1]).len);
    try testing.expectEqual(ast.NodeTag.list, tree.node(roots[2]).tag);
    try testing.expectEqual(@as(usize, 3), tree.children(roots[2]).len);
    const again = try p.parseAllAst();
    try testing.expectEqual(@as(usize, 0), again.roots().len);
}

test "parser syntax: metadata stays wrapped on names and other forms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { src: []const u8, children: usize, meta_index: usize }{
        .{ .src = "(def ^:dynamic x 1)", .children = 3, .meta_index = 1 },
        .{ .src = "(def ^:dynamic *v* \"the docstring\" nil)", .children = 4, .meta_index = 1 },
        .{ .src = "(def ^:dynamic ^:private x 1)", .children = 3, .meta_index = 1 },
        .{ .src = "(def ^:dynamic x 1 ^:private y)", .children = 4, .meta_index = 3 },
    };
    for (cases) |case| {
        var p = try Parser.init(arena.allocator(), case.src, .{});
        const tree = try p.parseAllAst();
        const list = tree.children(tree.roots()[0]);
        try testing.expectEqual(case.children, list.len);
        try testing.expectEqualStrings("def", tree.symbolName(list[0]));
        try testing.expectEqual(ast.NodeTag.meta, tree.node(list[case.meta_index]).tag);
    }
    var top = try Parser.init(arena.allocator(), "^:dynamic x", .{});
    const tree = try top.parseAllAst();
    const root = tree.roots()[0];
    try testing.expectEqual(ast.NodeTag.meta, tree.node(root).tag);
    const children = tree.children(root);
    try testing.expectEqualStrings("dynamic", tree.keywordValue(children[0]));
    try testing.expectEqualStrings("x", tree.symbolName(children[1]));
}

test "parser syntax: scalar payloads match reader behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(arena.allocator(), "nil true false 42 \"hello\" \\a \\newline \\space \\tab \\return \\backspace \\formfeed \\u0041 2/3 7N 7M 0.0M ##NaN ##Inf ##-Inf #\"a*b\"" ++
        // Bytes that are no UTF-8, or a character cut short, are kept.
        " \"\xff \xe2\x82\" #\"\xc3\" ;\xed\xa0\x80 \xf0\x9f\n z", .{});
    const tree = try p.parseAllAst();
    const roots = tree.roots();
    try testing.expectEqual(@as(usize, 24), roots.len);
    try testing.expectEqual(ast.NodeTag.nil, tree.node(roots[0]).tag);
    try testing.expect(tree.booleanValue(roots[1]));
    try testing.expect(!tree.booleanValue(roots[2]));
    try testing.expectEqual(@as(i64, 42), tree.integerValue(roots[3]));
    try testing.expectEqualStrings("hello", tree.stringValue(roots[4]));
    const chars = [_]u21{ 'a', '\n', ' ', '\t', '\r', 0x08, 0x0c, 'A' };
    for (chars, 0..) |c, i| try testing.expectEqual(c, tree.characterValue(roots[5 + i]));
    try testing.expectEqual(@as(i128, 2), tree.ratioValue(roots[13]).numerator);
    try testing.expectEqual(@as(u128, 3), tree.ratioValue(roots[13]).denominator);
    try testing.expectEqualStrings("7", tree.bigIntValue(roots[14]));
    try testing.expectEqualStrings("7", tree.bigDecimalValue(roots[15]));
    try testing.expectEqualStrings("0.0", tree.bigDecimalValue(roots[16]));
    try testing.expect(std.math.isNan(tree.floatValue(roots[17])));
    try testing.expect(std.math.isPositiveInf(tree.floatValue(roots[18])));
    try testing.expect(std.math.isNegativeInf(tree.floatValue(roots[19])));
    try testing.expectEqualStrings("a*b", tree.regexValue(roots[20]));
    try testing.expectEqualStrings("\xff \xe2\x82", tree.stringValue(roots[21]));
    try testing.expectEqualStrings("\xc3", tree.regexValue(roots[22]));
    const z = tree.node(roots[23]).span;
    try testing.expectEqual([2]u32{ 2, 2 }, [2]u32{ z.start_line, z.start_col });
}

test "parser syntax: `Object.` at the head of a written list is `clz/sentinel`" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, []const u8 }{
        .{ "(Object.)", "clz/sentinel" }, .{ "(Object. 1)", "clz/sentinel" }, .{ "'(Object.)", "clz/sentinel" },
        .{ "[Object.]", "Object." },      .{ "(f Object.)", "Object." },      .{ "(^:a Object.)", "Object." },
        .{ "#(Object.)", "Object." },     .{ "Object.", "Object." },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var p = try Parser.init(arena.allocator(), case[0], .{});
        const tree = try p.parseAllAst();
        var found: usize = 0;
        for (tree.nodes.items, 0..) |node, id| {
            if (node.tag != .symbol) continue;
            if (!std.mem.eql(u8, "Object.", case[0][node.span.start..node.span.end])) continue;
            // The node the rewrite replaced may still be in the table; the
            // tree does not reach it.
            if (std.mem.indexOfScalar(ast.NodeId, tree.child_ids.items, @intCast(id)) == null and
                std.mem.indexOfScalar(ast.NodeId, tree.roots(), @intCast(id)) == null) continue;
            found += 1;
            try testing.expectEqualStrings(case[1], tree.symbolName(@intCast(id)));
        }
        try testing.expectEqual(@as(usize, 1), found);
    }
}

test "parser syntax: discard placement and dangling discard" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { src: []const u8, tag: ast.NodeTag, count: usize }{
        .{ .src = "(a #_ b c)", .tag = .list, .count = 2 },
        .{ .src = "[1 #_ 2 3]", .tag = .vector, .count = 2 },
        .{ .src = "(a b #_ c)", .tag = .list, .count = 2 },
        .{ .src = "[#_ #_ a b c]", .tag = .vector, .count = 1 },
    };
    for (cases) |case| {
        var p = try Parser.init(arena.allocator(), case.src, .{});
        const tree = try p.parseAllAst();
        const root = tree.roots()[0];
        try testing.expectEqual(case.tag, tree.node(root).tag);
        try testing.expectEqual(case.count, tree.children(root).len);
    }
    var top = try Parser.init(arena.allocator(), "#_ x y", .{});
    const top_tree = try top.parseAllAst();
    try testing.expectEqual(@as(usize, 1), top_tree.roots().len);
    try testing.expectEqualStrings("y", top_tree.symbolName(top_tree.roots()[0]));
    var quote = try Parser.init(arena.allocator(), "'#_ a b", .{});
    const quote_tree = try quote.parseAllAst();
    try testing.expectEqualStrings("b", quote_tree.symbolName(quote_tree.children(quote_tree.roots()[0])[0]));
    var dangling = try Parser.init(arena.allocator(), "#_", .{});
    try testing.expectError(error.UnexpectedToken, dangling.parseAllAst());
}

/// The message of the error `src` ends in, and the text it names.
fn expectFailure(src: []const u8, opts: reader.parser.Options, msg: []const u8, lexeme: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    errdefer std.debug.print("{s}\n", .{src});
    var p = try Parser.init(arena.allocator(), src, opts);
    try testing.expectError(error.UnexpectedToken, p.parseAllAst());
    try testing.expectEqualStrings(msg, p.diag.?.msg.?);
    try testing.expectEqualStrings(lexeme, p.diag.?.lexeme);
}

fn expectParses(src: []const u8, opts: reader.parser.Options) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    errdefer std.debug.print("{s}\n", .{src});
    var p = try Parser.init(arena.allocator(), src, opts);
    _ = try p.parseAllAst();
}

test "parser: a duplicate key is one the JVM finds equal, and is named as written" {
    const dup = "Duplicate key";
    try expectFailure("{1 :a 1N :b}", .{}, dup, "1N");
    try expectFailure("#{[1 2] (1 2)}", .{}, dup, "(1 2)");
    try expectFailure("#:a{:b 1 :a/b 2}", .{}, dup, ":a/b");
    try expectFailure("#{x ^:m x}", .{}, dup, "^:m x");
    try expectFailure("#{'x (quote x)}", .{}, dup, "(quote x)");
    try expectFailure("#{:\u{e9} :\u{e9}}", .{}, dup, ":\u{e9}");
    // A literal is checked when it closes: an error inside it comes first,
    // one after it does not.
    try expectFailure("{:a 1 :a 2 :b 1x}", .{}, reader.parser.INVALID_NUMBER, "1x");
    try expectFailure("#{a a [1/x]}", .{}, reader.parser.INVALID_NUMBER, "1/x");
    try expectFailure("{:a 1 :a}", .{}, "Map literal must contain an even number of forms", "}");
    try expectFailure("[{:a 1 :a 2} 1x]", .{}, dup, ":a");
    try expectFailure("{#{a a} 1x}", .{}, dup, "a");
    // Not the JVM's answer: it reads both NaNs as one object.
    try expectParses("#{##NaN ##NaN}", .{});
    for ([_][]const u8{ "#{1 1.0}", "#{1.0 1.0M}", "#{x :x \"x\"}", "#{#\"a\" #\"a\"}", "#{#(f %) #(f %)}", "#::{:a 1 :user/a 2}" }) |src| try expectParses(src, .{});
}

test "parser: tagged_data makes tagged literals data to the checks" {
    for ([_][]const u8{ "#{#t 1 #t 1}", "^#t 1 x", "^:m #t x" }) |src| try expectParses(src, .{});
    try expectFailure("#{#t 1 #t 1}", .{ .tagged_data = true }, "Duplicate key", "#t 1");
    try expectParses("#{#t 1 #u 1 #t 2}", .{ .tagged_data = true });
    try expectFailure("^#t 1 x", .{ .tagged_data = true }, "Metadata must be Symbol,Keyword,String,Vector or Map", "#t 1");
    try expectFailure("^:m #t x", .{ .tagged_data = true }, "Metadata can only be applied to IMetas", "#t x");
}

test "parser: under a tag, data is equal as Java's equals has it" {
    // `TaggedLiteral` compares its form with `.equals`, so a number equals
    // only one of its own type, and a decimal one of its own scale. Checked
    // with `clojure.edn` 1.12.8 and `tagged-literal` as the reader fn.
    const opts: reader.parser.Options = .{ .dialect = .edn, .tagged_data = true };
    for ([_][]const u8{
        "#{#t 1 #t 1N}",     "{#m 1.0M 1 #m 1.00M 2}",    "#{#t 0M #t 0.0M}",
        "#{#t 1E1M #t 10M}", "#{#t [1] #t [1N]}",         "#{#t {1 2} #t {1 2N}}",
        "#{#t 0.0 #t -0.0}", "#{#t [0.0] #t [-0.0]}",     "#{#t #u 1 #t #u 1N}",
        "#{[#t 1] [#t 1N]}", "#{#t #{1.0M} #t #{1.00M}}", "#{#{#t 1} #{#t 1N}}",
    }) |src| try expectParses(src, opts);
    for ([_][2][]const u8{
        .{ "#{#t 1 #t 1}", "#t 1" },                .{ "#{#t [1] #t (1)}", "#t (1)" },
        .{ "#{#t 1/2 #t 2/4}", "#t 2/4" },          .{ "#{#t 01 #t 1}", "#t 1" },
        .{ "#{#t 1.0 #t 1.00}", "#t 1.00" },        .{ "#{#t ##NaN #t ##NaN}", "#t ##NaN" },
        .{ "#{#t ^:a x #t x}", "#t x" },            .{ "#{#t 01.0M #t 1.0M}", "#t 1.0M" },
        .{ "#{#t #{1 2} #t #{2 1}}", "#t #{2 1}" }, .{ "#{#t {1 [2]} #t {1 (2)}}", "#t {1 (2)}" },
        .{ "#{#t 1N #t 1N}", "#t 1N" },             .{ "#{#t #{1N 2} #t #{2 1N}}", "#t #{2 1N}" },
    }) |c| try expectFailure(c[0], opts, "Duplicate key", c[1]);
    // The same values without a tag are compared with `=`, before and after.
    for ([_][]const u8{ "#{1 1N}", "#{[#t 1 1.0M] [#t 1 1.00M]}", "[#t #{[1] [2]} #{[1] [1N]}]" }) |src| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var p = try Parser.init(arena.allocator(), src, opts);
        try testing.expectError(error.UnexpectedToken, p.parseAllAst());
    }
}

test "parser: #=form can have metadata and be it, tagged_data or not" {
    for ([_]bool{ false, true }) |tagged_data| {
        const opts: reader.parser.Options = .{ .read_eval = .pass, .tagged_data = tagged_data };
        try expectParses("^:m #=(list 1 2)", opts);
        try expectParses("^#=(keyword \"a\") x", opts);
        try expectParses("^:n ^:m #=(list 1 2)", opts);
    }
}

test "parser: #() reads its body as any list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{ .{ "#(f #_x)", "(f)" }, .{ "#(f #?@(:clj [1 2]))", "(f 1 2)" }, .{ "#(#?(:cljs f))", "()" } }) |c| {
        var p = try Parser.init(a, c[0], .{});
        const tree = try p.parseAllAst();
        var q = try Parser.init(a, c[1], .{});
        const want = try q.parseAllAst();
        const body = tree.children(tree.roots()[0])[2];
        try testing.expectEqual(want.children(want.roots()[0]).len, tree.children(body).len);
    }
}

test "parser: a % of a #() counts and is checked where it is read, also in a dropped form" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Literal, parameters (the rest parameter is `&` and its name).
    for ([_]struct { []const u8, usize }{
        .{ "#(f %1 #_%2)", 2 },      .{ "#(f #?(:cljs %3 :clj %))", 3 },        .{ "#(#_%&)", 2 },
        .{ "#(f #?(:cljs %4))", 4 }, .{ "#(f #?@(:cljs [%2] :clj [1 2]))", 2 }, .{ "#(f #_[a (%3)] %)", 3 },
        .{ "#(f #%2 1)", 2 },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        var p = try Parser.init(arena.allocator(), c[0], .{});
        const tree = try p.parseAllAst();
        try testing.expectEqual(c[1], tree.children(tree.children(tree.roots()[0])[1]).len);
    }
    // One literal's parameters are not the next one's.
    var p = try Parser.init(arena.allocator(), "#(%3) #(%)", .{});
    const tree = try p.parseAllAst();
    try testing.expectEqual(1, tree.children(tree.children(tree.roots()[1])[1]).len);
    // The symbol is the first error, before what follows it.
    for ([_][2][]const u8{
        .{ "#(f #_%x)", "%x" }, .{ "#(f #?(:cljs %x))", "%x" }, .{ "#(f %x 1x)", "%x" },  .{ "#(f %x", "%x" },
        .{ "#(%/)", "%/" },     .{ "#(f #%a 1)", "%a" },        .{ "#(f %a/ 1)", "%a/" },
    }) |c| try expectFailure(c[0], .{}, reader.parser.BAD_FN_ARG, c[1]);
    try expectFailure("#(f #_%21)", .{}, "arg literal exceeds %20", "%21");
    try expectFailure("#(f #?(:cljs %21 :clj 1x))", .{}, "arg literal exceeds %20", "%21");
    // Outside a literal `%` starts an ordinary symbol, checked as one.
    try expectFailure("%/", .{}, reader.parser.INVALID_TOKEN, "%/");
}

test "parser: #! and #< are errors where they stand, in either dialect" {
    for ([_]reader.parser.Dialect{ .source, .edn }) |dialect| {
        const opts: reader.parser.Options = .{ .dialect = dialect };
        try expectFailure("#<x> 1", opts, reader.parser.NO_DISPATCH, "<");
        try expectFailure("#<", opts, reader.parser.NO_DISPATCH, "<");
        try expectFailure("[#<a.b.C@1f> 2", opts, reader.parser.NO_DISPATCH, "<");
        try expectFailure("#!/bin/x\n(a)", opts, reader.parser.NO_DISPATCH, "!");
        try expectFailure("#! x", opts, reader.parser.NO_DISPATCH, "!");
        try expectFailure("#_#!x 1", opts, reader.parser.NO_DISPATCH, "!");
        // A `#` before a space or a comment has no message.
        for ([_][]const u8{ "[a # b]", "[a #;c\n b]", "[a #\tb 1x]" }) |src| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var p = try Parser.init(arena.allocator(), src, opts);
            try testing.expectError(error.UnexpectedToken, p.parseAllAst());
            const d = p.diag.?;
            try testing.expectEqual(null, d.msg);
            try testing.expectEqualStrings("#", d.lexeme);
            try testing.expectEqual([2]u32{ 1, 4 }, [2]u32{ d.line, d.col });
        }
    }
    // Other tags of these characters are tags.
    try expectParses("#a<b 1 #a! 2 #>x 3", .{});
}

test "parser: the namespace of a #:ns{} is checked before its map" {
    const NS = reader.parser.NS_MAP_NS;
    for ([_][2][]const u8{ .{ "#:n/m{:a 1x}", "n/m" }, .{ "#:n/m{:a 1 :a 2}", "n/m" }, .{ "#:n/m{:a}", "n/m" }, .{ "#:n/m {:a 1", "n/m" }, .{ "[#:1{} 1x]", "1" } }) |c|
        try expectFailure(c[0], .{}, NS, c[1]);
    // That there is a map at all comes first.
    try expectFailure("#:n/m 1", .{}, reader.parser.NS_MAP_NO_MAP, "1");
    for ([_]reader.parser.Dialect{ .source, .edn }) |dialect| {
        const opts: reader.parser.Options = .{ .dialect = dialect };
        try expectFailure("#:a [1]", opts, reader.parser.NS_MAP_NO_MAP, "[");
        try expectFailure("#:a/b{}", opts, NS, "a/b");
        // No space after the `#:`, in EDN either.
        try expectFailure("#: a{:b 1}", opts, reader.parser.NS_MAP_NO_MAP, "a");
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, bool }{ .{ "#:n/m{:a 1", false }, .{ "#:n/m", true }, .{ "#:n{:a 1", true } }) |c| {
        var p = try Parser.init(arena.allocator(), c[0], .{});
        try testing.expect(std.meta.isError(p.parseAllAst()));
        try testing.expectEqual(c[1], p.failedAtEnd());
    }
}

test "parser: what ends a short escape in a string is the dialect's" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `'`, `@`, a backquote, `~` and `%` are macro characters of source alone.
    for ("'@`~%") |c| {
        const octal = try std.fmt.allocPrint(a, "\"\\1{c}\"", .{c});
        try expectParses(octal, .{});
        try expectFailure(octal, .{ .dialect = .edn }, reader.parser.INVALID_DIGIT, &.{c});
        const hex = try std.fmt.allocPrint(a, "\"\\u00{c}\"", .{c});
        try expectFailure(hex, .{}, reader.parser.UNICODE_LENGTH[1], hex);
        try expectFailure(hex, .{ .dialect = .edn }, reader.parser.INVALID_DIGIT, &.{c});
    }
    for ([_]reader.parser.Dialect{ .source, .edn }) |dialect| {
        const opts: reader.parser.Options = .{ .dialect = dialect };
        for ([_][]const u8{ ";", "^", "(", ")", "[", "]", "{", "}", "#", "\\n", " ", ",", "\t", "\x1c", "\u{1680}", "\u{2003}", "\u{2028}", "\u{205f}", "\u{3000}", "" }) |end| {
            const octal = try std.fmt.allocPrint(a, "\"\\1{s}\"", .{end});
            var p = try Parser.init(a, octal, opts);
            const tree = p.parseAllAst() catch |err| {
                std.debug.print("{t} {s}\n", .{ dialect, octal });
                return err;
            };
            try testing.expectEqual(1, tree.stringValue(tree.roots()[0])[0]);
            const hex = try std.fmt.allocPrint(a, "\"\\u00{s}\"", .{end});
            try expectFailure(hex, opts, reader.parser.UNICODE_LENGTH[1], hex);
        }
        // No-break spaces are no whitespace.
        for ([_][]const u8{ "\u{a0}", "\u{2007}", "\u{e9}", "a", "8" }) |c|
            try expectFailure(try std.fmt.allocPrint(a, "\"\\1{s}\"", .{c}), opts, reader.parser.INVALID_DIGIT, c);
    }
}

test "parser: firstErrorAt claims no error where the form's place decides" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Source, the token a read resumes at, whether that shows the first error.
    for ([_]struct { []const u8, u32, bool }{
        // `#?@` is a form of the collection around it.
        .{ "[1 #?@(:clj [2]) 1x]", 2, false }, .{ "[1 #?@(:clj [1x])]", 2, false },
        // Inside a `#()` another one is an error, and so is `%x`.
        .{ "#(f [#(g) 1x])", 2, false },       .{ "#(f [%x 1x])", 2, false },
        .{ "#(f [#%x 1 1x])", 2, false },      .{ "#(f %a/)", 2, false },
        .{ "[[%x 1x]]", 1, false },            .{ "#(f {%1 1 % 1x})", 2, false },
        // What comes before those does not depend on it.
        .{ "#(f [1x #(g)])", 2, true },        .{ "[[a 1x %]]", 1, true },
        .{ "[1 #?(:clj 1x)]", 2, true },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        var whole = try Parser.init(a, c[0], .{});
        try testing.expectError(error.UnexpectedToken, whole.parseAllAst());
        var p = try Parser.init(a, c[0], .{});
        try testing.expectEqual(c[2], try p.firstErrorAt(.{ .form = .{ .tok = c[1], .depth = 1 } }));
        if (c[2]) try testing.expectEqualDeep(whole.diag, p.diag) else try testing.expectEqual(null, p.diag);
    }
    // The two keys are one parameter in a `#()`, and two symbols elsewhere.
    var p = try Parser.init(a, "#(f {% 1 %1 2})", .{});
    try testing.expect(!try p.firstErrorAt(.{ .repeat = .{ .first = 3, .again = 5, .depth = 2 } }));
    // A conditional that is not allowed is not allowed anywhere.
    var q = try Parser.init(a, "[#?@(:clj [1])]", .{ .read_cond = .reject });
    try testing.expect(try q.firstErrorAt(.{ .form = .{ .tok = 1, .depth = 1 } }));
}

test "ast: nodeStartingAt finds the forms of a #()" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src = "[#(f [%2 {:k '%&}] a) #:n{:b 1} b]";
    var p = try Parser.init(arena.allocator(), src, .{});
    const tree = try p.parseAllAst();
    const root = tree.roots()[0];
    const fn_list = tree.children(root)[0];
    const body = tree.children(fn_list)[2];
    // The literal is its `fn*` list, and what is written in it is in the body.
    try testing.expectEqual(fn_list, tree.nodeStartingAt(root, 1).?.id);
    for (tree.children(body)) |id| {
        const place = tree.nodeStartingAt(root, tree.node(id).span.start) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(ast.Ast.Place{ .id = id, .parent = body, .grand = fn_list }, place);
    }
    const map = tree.children(tree.children(body)[1])[1];
    for ([_]struct { []const u8, ast.NodeTag, ?ast.NodeId }{ .{ ":k", .keyword, map }, .{ "'%&", .quote, map }, .{ "%&", .symbol, tree.children(map)[1] } }) |c| {
        const place = tree.nodeStartingAt(root, @intCast(std.mem.indexOf(u8, src, c[0]).?)) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(c[1], tree.node(place.id).tag);
        try testing.expectEqual(c[2], place.parent);
    }
    // No form starts at its closer.
    try testing.expectEqual(null, tree.nodeStartingAt(root, 20));
}

test "parser: a big zero has no sign, and an overflowing literal no plus" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{ .{ "-0N", "0" }, .{ "+9223372036854775808", "9223372036854775808" }, .{ "-9223372036854775809", "-9223372036854775809" } }) |c| {
        var p = try Parser.init(arena.allocator(), c[0], .{});
        const tree = try p.parseAllAst();
        try testing.expectEqualStrings(c[1], tree.bigIntValue(tree.roots()[0]));
    }
}
