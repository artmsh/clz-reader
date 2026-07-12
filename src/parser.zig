const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const lexer_mod = @import("lexer.zig");
const Lexer = lexer_mod.Lexer;
const Token = lexer_mod.Token;
const value_mod = @import("../data/value.zig");
const CljVal = value_mod.CljVal;
const PersistentList = value_mod.PersistentList;
const PersistentVector = value_mod.PersistentVector;
const PersistentHashMap = value_mod.PersistentHashMap;

/// Reader conditional features recognized at read time. Source order within a
/// `#?` form determines first-match precedence; this set just tells us which
/// keywords are "active". See docs/superpowers/specs/2026-04-24-reader-conditionals-design.md
const ACTIVE_FEATURES = std.StaticStringMap(void).initComptime(.{
    .{ "clz", {} },
    .{ "clj", {} },
    .{ "default", {} },
});

fn isActiveFeature(keyword_name: []const u8) bool {
    return ACTIVE_FEATURES.has(keyword_name);
}

// Grammar (EBNF):
//
//   file      = form* EOF
//   form      = scalar | collection | wrapper | meta-form
//   scalar    = INTEGER | FLOAT | CHAR | STRING | REGEX | SYMBOL | KEYWORD | "nil" | "true" | "false"
//   collection = list | vector | map | set
//   list      = "(" form* ")"
//   vector    = "[" form* "]"
//   map       = "{" (form form)* "}"
//   set       = "#{" form* "}"
//   wrapper   = quote | syntax-quote | unquote | unquote-splicing | deref
//   quote          = "'" form
//   syntax-quote   = "`" form
//   unquote        = "~" form
//   unquote-splicing = "~@" form
//   deref          = "@" form
//   meta-form = "^" form form
//   discard   = "#_" form                                  ; read and throw away the next form
//   reader-cond        = "#?"  "(" (KEYWORD form)* ")"     ; first-match feature selection
//   reader-cond-splice = "#?@" "(" (KEYWORD form)* ")"     ; winning branch (list|vector) is spliced into parent

const SpannedToken = struct {
    token: Token,
    span: ast.Span,
};

pub const ParseError = error{
    UnexpectedToken,
    UnterminatedCollection,
    OutOfMemory,
};

/// First parse error encountered, with the offending token's lexeme and 1-based
/// source location. `lexeme` aliases the source buffer, so it is only valid while
/// the source outlives the Parser (true on every synchronous compile path).
pub const Diagnostic = struct {
    err: ParseError,
    lexeme: []const u8,
    line: u32,
    col: u32,
};

pub const Parser = struct {
    lexer: Lexer,
    allocator: Allocator,
    current: Token,
    current_span: ast.Span,
    tree: ast.Ast,
    child_stack: std.ArrayListUnmanaged(ast.NodeId),
    /// Set by the first `fail()` call. Deepest failing frame wins because outer
    /// frames only propagate via `try`; they never call `fail()` themselves.
    diag: ?Diagnostic = null,

    pub fn init(allocator: Allocator, source: []const u8) Parser {
        var lex = Lexer.init(source);
        const first = lex.next();
        const first_span = spanFromLexerState(lex.source, lex.pos, first);
        return .{
            .lexer = lex,
            .allocator = allocator,
            .current = first,
            .current_span = first_span,
            .tree = ast.Ast.init(allocator),
            .child_stack = .empty,
        };
    }

    /// Record a parse diagnostic for the current token and return the error.
    /// First call wins, so the innermost failing frame is reported.
    fn fail(self: *Parser, err: ParseError) ParseError {
        if (self.diag == null) {
            self.diag = .{
                .err = err,
                .lexeme = self.current.lexeme,
                .line = self.current_span.start_line,
                .col = self.current_span.start_col,
            };
        }
        return err;
    }

    /// Like `fail`, but for an already-consumed token whose span is held in `tok`
    /// (current/current_span have moved past it).
    fn failSpanned(self: *Parser, err: ParseError, tok: SpannedToken) ParseError {
        if (self.diag == null) {
            self.diag = .{
                .err = err,
                .lexeme = tok.token.lexeme,
                .line = tok.span.start_line,
                .col = tok.span.start_col,
            };
        }
        return err;
    }

    /// Releases parser-owned AST and scratch storage. Any CljVal slices returned
    /// by compatibility lowering must not be used after deinit.
    pub fn deinit(self: *Parser) void {
        self.tree.deinit();
        self.child_stack.deinit(self.allocator);
        self.tree = ast.Ast.init(self.allocator);
        self.child_stack = .empty;
    }

    fn bump(self: *Parser) SpannedToken {
        const prev = self.current;
        const prev_span = self.current_span;
        self.current = self.lexer.next();
        self.current_span = spanFromLexerState(self.lexer.source, self.lexer.pos, self.current);
        return .{ .token = prev, .span = prev_span };
    }

    /// Parse all top-level forms until EOF. Returns a source AST.
    pub fn parseAllAst(self: *Parser) ParseError!ast.Ast {
        while (self.current.tag != .eof) {
            if (self.current.tag == .hash_cond_splice) {
                const spliced = try self.parseReaderCondSplice();
                for (spliced) |c| {
                    self.tree.appendRoot(c) catch return error.OutOfMemory;
                }
                continue;
            }
            if (try self.parseFormAstOpt()) |form| {
                self.tree.appendRoot(form) catch return error.OutOfMemory;
            }
        }
        const result = self.tree;
        self.tree = ast.Ast.init(self.allocator);
        return result;
    }

    /// Parse a single form. Returns null iff the input was a reader-conditional
    /// form (`#?(...)`) whose branches did not match any active feature —
    /// meaning the form is read, but contributes nothing to the stream.
    ///
    /// Callers that require a concrete form (wrapper reads after ' ~ ~@ ^,
    /// map values, etc.) should call `parseFormAst` instead.
    pub fn parseFormAstOpt(self: *Parser) ParseError!?ast.NodeId {
        return switch (self.current.tag) {
            .integer => @as(?ast.NodeId, try self.parseIntegerAst()),
            .float => @as(?ast.NodeId, try self.parseFloatAst()),
            .character => @as(?ast.NodeId, try self.parseCharacterAst()),
            .string => @as(?ast.NodeId, try self.parseStringAst()),
            .regex => @as(?ast.NodeId, try self.parseRegexAst()),
            .symbol => @as(?ast.NodeId, try self.parseSymbolAst()),
            .keyword => @as(?ast.NodeId, try self.parseKeywordAst()),
            .kw_nil => @as(?ast.NodeId, try self.parseNilAst()),
            .kw_true => @as(?ast.NodeId, try self.parseBooleanAst(true)),
            .kw_false => @as(?ast.NodeId, try self.parseBooleanAst(false)),
            .lparen => @as(?ast.NodeId, try self.parseListAst()),
            .lbracket => @as(?ast.NodeId, try self.parseVectorAst()),
            .lbrace => @as(?ast.NodeId, try self.parseMapAst()),
            .hash_set => @as(?ast.NodeId, try self.parseSetAst()),
            .hash_fn => @as(?ast.NodeId, try self.parseFnLiteralAst()),
            .quote => @as(?ast.NodeId, try self.parseWrapperAst(.quote)),
            .backtick => @as(?ast.NodeId, try self.parseWrapperAst(.syntax_quote)),
            .unquote => @as(?ast.NodeId, try self.parseWrapperAst(.unquote)),
            .splice_unquote => @as(?ast.NodeId, try self.parseWrapperAst(.unquote_splicing)),
            .deref => @as(?ast.NodeId, try self.parseWrapperAst(.deref)),
            .var_quote => @as(?ast.NodeId, try self.parseWrapperAst(.var_quote)),
            .tagged_literal => @as(?ast.NodeId, try self.parseTaggedLiteralAst()),
            .namespaced_map => @as(?ast.NodeId, try self.parseNamespacedMapAst()),
            .meta => @as(?ast.NodeId, try self.parseMetaAst()),
            .hash_cond => self.parseReaderCond(),
            .hash_cond_splice => self.fail(error.UnexpectedToken),
            .hash_discard => blk: {
                _ = self.bump(); // consume #_
                // Discard exactly one real datum. Loop past nested #_ and
                // non-matching #?, both of which return null. parseFormAstOpt
                // fails on eof/terminator, so a dangling #_ surfaces a clean
                // UnexpectedToken via `try`.
                while ((try self.parseFormAstOpt()) == null) {}
                break :blk @as(?ast.NodeId, null);
            },
            .rparen, .rbracket, .rbrace => self.fail(error.UnexpectedToken),
            .eof => self.fail(error.UnexpectedToken),
            .err => self.fail(error.UnexpectedToken),
        };
    }

    /// Parse a single form, requiring one. Skips leading discards / non-matching
    /// `#?` forms (each returns null) until a concrete form is read.
    pub fn parseFormAst(self: *Parser) ParseError!ast.NodeId {
        while (true) {
            if (try self.parseFormAstOpt()) |id| return id;
            // null = #_ discard or non-matching #?; a required form keeps reading.
            // parseFormAstOpt already failed (via try) on eof/terminator, so this
            // loop cannot spin: every null-returning arm bumps >=1 token first.
        }
    }

    /// Shared pair-reading loop for #?(...) and #?@(...).
    /// Precondition: the opening '(' has been consumed.
    /// Reads (KEYWORD form)* pairs until ')'; returns the NodeId of the first
    /// matching branch, or null if no branch matched. Losing branches are still
    /// parsed to advance the token stream; their NodeIds are discarded.
    /// Keyword lexeme does NOT include the leading ':' (lexer sets kw_start after ':').
    fn parseReaderCondPairs(self: *Parser) ParseError!?ast.NodeId {
        var picked = false;
        var winner: ?ast.NodeId = null;
        while (self.current.tag != .rparen) {
            if (self.current.tag == .eof) return self.fail(error.UnexpectedToken);
            if (self.current.tag != .keyword) return self.fail(error.UnexpectedToken);
            const kw = self.bump();
            const is_match = !picked and isActiveFeature(kw.token.lexeme);
            if (self.current.tag == .rparen or self.current.tag == .eof) return self.fail(error.UnexpectedToken);
            const form_opt = try self.parseFormAstOpt();
            if (is_match) {
                picked = true; // first-match latch — later matching keys are ignored
                winner = form_opt; // null if winning branch was itself a skipping #?
            }
        }
        _ = self.bump(); // consume ')'
        return winner;
    }

    /// Read `#?@(:kw coll ...)`. Returns the winning branch's child NodeIds
    /// (slice view into parser's AST child_ids table — do not hold across
    /// further parse calls that mutate the tree). Empty slice if no branch
    /// matched. Winning branch MUST be a list or vector.
    fn parseReaderCondSplice(self: *Parser) ParseError![]const ast.NodeId {
        _ = self.bump(); // consume .hash_cond_splice
        if (self.current.tag != .lparen) return self.fail(error.UnexpectedToken);
        _ = self.bump(); // consume '('
        const winner = try self.parseReaderCondPairs();
        if (winner) |id| {
            switch (self.tree.node(id).tag) {
                .list, .vector => return self.tree.children(id),
                else => return self.fail(error.UnexpectedToken),
            }
        }
        return &[_]ast.NodeId{};
    }

    /// Read `#?(:kw form ...)`. Returns the winning form's NodeId or null.
    fn parseReaderCond(self: *Parser) ParseError!?ast.NodeId {
        _ = self.bump(); // consume .hash_cond
        if (self.current.tag != .lparen) return self.fail(error.UnexpectedToken);
        _ = self.bump(); // consume '('
        return self.parseReaderCondPairs();
    }

    /// Append the next form (or spliced forms) to `child_stack`. Handles
    /// `#?@` splice inline; skips non-matching `#?` forms silently.
    fn appendFormOrSpliceToStack(self: *Parser) ParseError!void {
        if (self.current.tag == .hash_cond_splice) {
            const spliced = try self.parseReaderCondSplice();
            for (spliced) |c| self.child_stack.append(self.allocator, c) catch return error.OutOfMemory;
        } else if (try self.parseFormAstOpt()) |form| {
            self.child_stack.append(self.allocator, form) catch return error.OutOfMemory;
        }
    }

    /// Parse all top-level forms until EOF. Returns slice of CljVals.
    ///
    /// AST state accumulates in `self.tree` during this call (string/symbol/keyword
    /// side-table allocations). The caller must call `parser.deinit()` to release
    /// those allocations — the tree is NOT reset after lowering. Callers using an
    /// arena allocator may free the arena instead of calling deinit explicitly.
    pub fn parseAll(self: *Parser) ParseError![]CljVal {
        var forms: std.ArrayListUnmanaged(CljVal) = .empty;
        while (self.current.tag != .eof) {
            if (self.current.tag == .hash_cond_splice) {
                const spliced = try self.parseReaderCondSplice();
                for (spliced) |id| {
                    const form = try self.lowerNode(id);
                    forms.append(self.allocator, form) catch return error.OutOfMemory;
                }
                continue;
            }
            if (try self.parseFormAstOpt()) |id| {
                const form = try self.lowerNode(id);
                forms.append(self.allocator, form) catch return error.OutOfMemory;
            }
        }
        return forms.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
    }

    /// Parse a single form.
    pub fn parseForm(self: *Parser) ParseError!CljVal {
        const id = try self.parseFormAst();
        return self.lowerNode(id);
    }

    fn parseIntegerAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        hex: {
            // 0x10 / -0xFF (the lexer only emits an x marker after a signed zero)
            const lex = tok.token.lexeme;
            const negate = lex.len > 0 and lex[0] == '-';
            const sign_off: usize = if (negate or (lex.len > 0 and lex[0] == '+')) 1 else 0;
            if (lex.len < sign_off + 3 or lex[sign_off] != '0') break :hex;
            if (lex[sign_off + 1] != 'x' and lex[sign_off + 1] != 'X') break :hex;
            const mag = std.fmt.parseInt(i64, lex[sign_off + 2 ..], 16) catch return self.failSpanned(error.UnexpectedToken, tok);
            const val = if (negate) -mag else mag;
            return self.tree.appendInteger(val, tok.span) catch return error.OutOfMemory;
        }
        if (std.mem.indexOfAny(u8, tok.token.lexeme, "rR")) |radix_marker| {
            const negate = tok.token.lexeme.len > 0 and tok.token.lexeme[0] == '-';
            const sign_off: usize = if (negate or (tok.token.lexeme.len > 0 and tok.token.lexeme[0] == '+')) 1 else 0;
            const radix = std.fmt.parseInt(u8, tok.token.lexeme[sign_off..radix_marker], 10) catch return self.failSpanned(error.UnexpectedToken, tok);
            if (radix < 2 or radix > 36) return self.failSpanned(error.UnexpectedToken, tok);
            const digits = tok.token.lexeme[radix_marker + 1 ..];
            if (digits.len == 0) return self.failSpanned(error.UnexpectedToken, tok);
            const mag = std.fmt.parseInt(i64, digits, radix) catch return self.failSpanned(error.UnexpectedToken, tok);
            const val = if (negate) -mag else mag;
            return self.tree.appendInteger(val, tok.span) catch return error.OutOfMemory;
        }
        if (std.mem.indexOfScalar(u8, tok.token.lexeme, '/')) |slash| {
            const lhs = tok.token.lexeme[0..slash];
            const rhs = tok.token.lexeme[slash + 1 ..];
            if (lhs.len == 0 or rhs.len == 0) return self.failSpanned(error.UnexpectedToken, tok);
            const n = std.fmt.parseInt(i128, lhs, 10) catch return self.failSpanned(error.UnexpectedToken, tok);
            const d = std.fmt.parseInt(u128, rhs, 10) catch return self.failSpanned(error.UnexpectedToken, tok);
            if (d == 0) return self.failSpanned(error.UnexpectedToken, tok);
            return self.tree.appendRatio(.{ .numerator = n, .denominator = d }, tok.span) catch return error.OutOfMemory;
        }
        if (std.mem.endsWith(u8, tok.token.lexeme, "N")) {
            const raw = tok.token.lexeme[0 .. tok.token.lexeme.len - 1];
            const val = self.allocator.dupe(u8, raw) catch return error.OutOfMemory;
            errdefer self.allocator.free(val);
            return self.tree.appendBigInt(val, tok.span) catch return error.OutOfMemory;
        }
        if (std.fmt.parseInt(i64, tok.token.lexeme, 10)) |val| {
            return self.tree.appendInteger(val, tok.span) catch return error.OutOfMemory;
        } else |err| switch (err) {
            error.Overflow => {
                const raw = self.allocator.dupe(u8, tok.token.lexeme) catch return error.OutOfMemory;
                errdefer self.allocator.free(raw);
                return self.tree.appendBigInt(raw, tok.span) catch return error.OutOfMemory;
            },
            else => return self.failSpanned(error.UnexpectedToken, tok),
        }
    }

    fn parseFloatAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        if (std.mem.eql(u8, tok.token.lexeme, "##NaN")) return self.tree.appendFloat(std.math.nan(f64), tok.span) catch return error.OutOfMemory;
        if (std.mem.eql(u8, tok.token.lexeme, "##Inf")) return self.tree.appendFloat(std.math.inf(f64), tok.span) catch return error.OutOfMemory;
        if (std.mem.eql(u8, tok.token.lexeme, "##-Inf")) return self.tree.appendFloat(-std.math.inf(f64), tok.span) catch return error.OutOfMemory;
        if (std.mem.endsWith(u8, tok.token.lexeme, "M")) {
            const raw = tok.token.lexeme[0 .. tok.token.lexeme.len - 1];
            const val = self.allocator.dupe(u8, raw) catch return error.OutOfMemory;
            errdefer self.allocator.free(val);
            return self.tree.appendBigDecimal(val, tok.span) catch return error.OutOfMemory;
        }
        const val = std.fmt.parseFloat(f64, tok.token.lexeme) catch return self.failSpanned(error.UnexpectedToken, tok);
        return self.tree.appendFloat(val, tok.span) catch return error.OutOfMemory;
    }

    fn parseCharacterAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        const name = tok.token.lexeme[1..];
        if (name.len == 0) return self.failSpanned(error.UnexpectedToken, tok);
        const ch: u21 = if (std.mem.eql(u8, name, "newline"))
            '\n'
        else if (std.mem.eql(u8, name, "space"))
            ' '
        else if (std.mem.eql(u8, name, "tab"))
            '\t'
        else if (std.mem.eql(u8, name, "return"))
            '\r'
        else if (std.mem.eql(u8, name, "backspace"))
            0x08
        else if (std.mem.eql(u8, name, "formfeed"))
            0x0c
        else if (name.len == 5 and name[0] == 'u')
            std.fmt.parseInt(u21, name[1..], 16) catch return self.failSpanned(error.UnexpectedToken, tok)
        else if (name.len == 1)
            name[0]
        else
            return self.failSpanned(error.UnexpectedToken, tok);
        return self.tree.appendCharacter(ch, tok.span) catch return error.OutOfMemory;
    }

    fn parseStringAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        // Strip quotes and unescape once into the AST string side table.
        const raw = tok.token.lexeme[1 .. tok.token.lexeme.len - 1];
        const unescaped = unescape(self.allocator, raw) catch return error.OutOfMemory;
        errdefer self.allocator.free(unescaped);
        return self.tree.appendString(unescaped, tok.span) catch return error.OutOfMemory;
    }

    fn parseRegexAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        // Regex literal content is RAW: backslashes (\d, \(, \r?\n) are part of the
        // pattern, not string escapes. Keep the source verbatim — no unescape.
        const raw = tok.token.lexeme[1 .. tok.token.lexeme.len - 1];
        const pattern = self.allocator.dupe(u8, raw) catch return error.OutOfMemory;
        errdefer self.allocator.free(pattern);
        return self.tree.appendRegex(pattern, tok.span) catch return error.OutOfMemory;
    }

    fn parseSymbolAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        const name = self.allocator.dupe(u8, tok.token.lexeme) catch return error.OutOfMemory;
        errdefer self.allocator.free(name);
        return self.tree.appendSymbol(name, tok.span) catch return error.OutOfMemory;
    }

    fn parseKeywordAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        const name = self.allocator.dupe(u8, tok.token.lexeme) catch return error.OutOfMemory;
        errdefer self.allocator.free(name);
        return self.tree.appendKeyword(name, tok.span) catch return error.OutOfMemory;
    }

    fn parseNilAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        return self.tree.appendNil(tok.span) catch return error.OutOfMemory;
    }

    fn parseBooleanAst(self: *Parser, value: bool) ParseError!ast.NodeId {
        const tok = self.bump();
        return self.tree.appendBoolean(value, tok.span) catch return error.OutOfMemory;
    }

    fn parseListAst(self: *Parser) ParseError!ast.NodeId {
        const open = self.bump(); // consume '('
        const child_start = self.child_stack.items.len;
        errdefer self.child_stack.shrinkRetainingCapacity(child_start);
        while (self.current.tag != .rparen) {
            if (self.current.tag == .eof) return self.fail(error.UnterminatedCollection);
            try self.appendFormOrSpliceToStack();
        }
        const close = self.bump(); // consume ')'
        const kids = self.child_stack.items[child_start..];
        // Java-interop shim: (Object.) → (clz/sentinel). clz has no Java interop;
        // this lets our port of clojure.core.server/repl-read use the canonical
        // (Object.) form verbatim. Revisit when interop lands.
        if (kids.len >= 1) {
            const head = kids[0];
            if (self.tree.node(head).tag == .symbol and
                std.mem.eql(u8, self.tree.symbolName(head), "Object."))
            {
                const new_name = self.allocator.dupe(u8, "clz/sentinel") catch return error.OutOfMemory;
                errdefer self.allocator.free(new_name);
                const new_head = self.tree.appendSymbol(new_name, self.tree.node(head).span) catch return error.OutOfMemory;
                kids[0] = new_head;
            }
        }
        const id = self.tree.appendChildren(.list, kids, spanBetween(open.span, close.span)) catch return error.OutOfMemory;
        self.child_stack.shrinkRetainingCapacity(child_start);
        return id;
    }

    fn parseVectorAst(self: *Parser) ParseError!ast.NodeId {
        const open = self.bump(); // consume '['
        const child_start = self.child_stack.items.len;
        errdefer self.child_stack.shrinkRetainingCapacity(child_start);
        while (self.current.tag != .rbracket) {
            if (self.current.tag == .eof) return self.fail(error.UnterminatedCollection);
            try self.appendFormOrSpliceToStack();
        }
        const close = self.bump(); // consume ']'
        const id = self.tree.appendChildren(.vector, self.child_stack.items[child_start..], spanBetween(open.span, close.span)) catch return error.OutOfMemory;
        self.child_stack.shrinkRetainingCapacity(child_start);
        return id;
    }

    fn parseMapAst(self: *Parser) ParseError!ast.NodeId {
        const open = self.bump(); // consume '{'
        const child_start = self.child_stack.items.len;
        errdefer self.child_stack.shrinkRetainingCapacity(child_start);
        while (self.current.tag != .rbrace) {
            if (self.current.tag == .eof) return self.fail(error.UnterminatedCollection);
            if (self.current.tag == .hash_cond_splice) {
                const spliced = try self.parseReaderCondSplice();
                for (spliced) |c| {
                    self.child_stack.append(self.allocator, c) catch return error.OutOfMemory;
                }
                continue;
            }
            const key_opt = try self.parseFormAstOpt();
            if (key_opt) |key| {
                if (self.current.tag == .eof) return self.fail(error.UnterminatedCollection);
                if (self.current.tag == .rbrace) return self.fail(error.UnexpectedToken); // key without value
                const val = try self.parseFormAst();
                self.child_stack.append(self.allocator, key) catch return error.OutOfMemory;
                self.child_stack.append(self.allocator, val) catch return error.OutOfMemory;
            } else {
                // Key was a non-matching #?; consume and discard the paired value too.
                if (self.current.tag == .eof) return self.fail(error.UnterminatedCollection);
                if (self.current.tag == .rbrace) return self.fail(error.UnexpectedToken);
                _ = try self.parseFormAstOpt();
            }
        }
        const close = self.bump(); // consume '}'
        const count = self.child_stack.items.len - child_start;
        if (count % 2 != 0) return self.fail(error.UnexpectedToken); // splice broke parity
        const id = self.tree.appendChildren(.map, self.child_stack.items[child_start..], spanBetween(open.span, close.span)) catch return error.OutOfMemory;
        self.child_stack.shrinkRetainingCapacity(child_start);
        return id;
    }

    fn parseSetAst(self: *Parser) ParseError!ast.NodeId {
        const open = self.bump(); // consume '#{'
        const child_start = self.child_stack.items.len;
        errdefer self.child_stack.shrinkRetainingCapacity(child_start);
        while (self.current.tag != .rbrace) {
            if (self.current.tag == .eof) return self.fail(error.UnterminatedCollection);
            try self.appendFormOrSpliceToStack();
        }
        const close = self.bump(); // consume '}'
        const id = self.tree.appendChildren(.set, self.child_stack.items[child_start..], spanBetween(open.span, close.span)) catch return error.OutOfMemory;
        self.child_stack.shrinkRetainingCapacity(child_start);
        return id;
    }

    fn parseWrapperAst(self: *Parser, tag: ast.NodeTag) ParseError!ast.NodeId {
        const tok = self.bump();
        const child = try self.parseFormAst();
        const children = [_]ast.NodeId{child};
        return self.tree.appendChildren(tag, &children, self.spanFromTokenToNode(tok.span, child)) catch return error.OutOfMemory;
    }

    fn parseTaggedLiteralAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump(); // consume `#<tag>` (lexeme includes leading '#')
        const tag_name = tok.token.lexeme[1..]; // strip '#'
        const tag_dup = self.allocator.dupe(u8, tag_name) catch return error.OutOfMemory;
        const tag_node = self.tree.appendSymbol(tag_dup, tok.span) catch return error.OutOfMemory;
        // Require a following form; a dangling `#foo` at EOF/terminator fails
        // cleanly via parseFormAst.
        const value = try self.parseFormAst();
        const children = [_]ast.NodeId{ tag_node, value };
        return self.tree.appendChildren(.tagged_literal, &children, self.spanFromTokenToNode(tok.span, value)) catch return error.OutOfMemory;
    }

    fn parseNamespacedMapAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump(); // consume `#:...` (lexeme includes leading '#')
        const spec = tok.token.lexeme[1..]; // strip '#'; keeps leading ':' (":ns" / "::" / "::alias")
        const spec_dup = self.allocator.dupe(u8, spec) catch return error.OutOfMemory;
        const spec_node = self.tree.appendSymbol(spec_dup, tok.span) catch return error.OutOfMemory;
        // A map literal must follow. Namespace resolution + key qualification
        // happen in the compiler, which holds the *ns*/alias context.
        if (self.current.tag != .lbrace) return self.fail(error.UnexpectedToken);
        const map_node = try self.parseMapAst();
        const children = [_]ast.NodeId{ spec_node, map_node };
        return self.tree.appendChildren(.namespaced_map, &children, self.spanFromTokenToNode(tok.span, map_node)) catch return error.OutOfMemory;
    }

    fn parseMetaAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        const metadata = try self.parseFormAst();
        const target = try self.parseFormAst();
        const children = [_]ast.NodeId{ metadata, target };
        return self.tree.appendChildren(.meta, &children, self.spanFromTokenToNode(tok.span, target)) catch return error.OutOfMemory;
    }

    fn parseFnLiteralAst(self: *Parser) ParseError!ast.NodeId {
        const open = self.bump(); // consume '#('
        // '#(' already consumed the opening paren. Parse all forms until ')' and
        // wrap them into a single list node: #(f x y) → body list = (f x y).
        const scratch_start = self.child_stack.items.len;
        errdefer self.child_stack.shrinkRetainingCapacity(scratch_start);

        while (self.current.tag != .rparen) {
            if (self.current.tag == .eof) return self.fail(error.UnterminatedCollection);
            const form = try self.parseFormAst();
            self.child_stack.append(self.allocator, form) catch return error.OutOfMemory;
        }
        const close = self.bump(); // consume ')'
        const span = spanBetween(open.span, close.span);

        // Wrap all body forms into a single list node, then pop them from the scratch stack.
        const body_list = self.tree.appendChildren(.list, self.child_stack.items[scratch_start..], span) catch return error.OutOfMemory;
        self.child_stack.shrinkRetainingCapacity(scratch_start);

        // Walk the body list to collect param info.
        var max_n: u32 = 0;
        var has_percent: bool = false; // bare `%`
        var has_rest: bool = false;
        self.collectFnLiteralArgs(body_list, &max_n, &has_percent, &has_rest);

        // If bare `%` was seen, it counts as position 1.
        if (has_percent and max_n < 1) max_n = 1;

        // Build param symbols and the params vector [%1 %2 ... %N] (or [% ...]).
        // scratch_start == self.child_stack.items.len here since we just shrunk.
        var pi: u32 = 1;
        while (pi <= max_n) : (pi += 1) {
            // Use `%` for position 1 if that's what the body uses, otherwise `%1`.
            const pname: []const u8 = if (pi == 1 and has_percent)
                self.allocator.dupe(u8, "%") catch return error.OutOfMemory
            else
                std.fmt.allocPrint(self.allocator, "%{d}", .{pi}) catch return error.OutOfMemory;
            const sym = self.tree.appendSymbol(pname, span) catch return error.OutOfMemory;
            self.child_stack.append(self.allocator, sym) catch return error.OutOfMemory;
        }
        if (has_rest) {
            const amp = self.tree.appendSymbol(self.allocator.dupe(u8, "&") catch return error.OutOfMemory, span) catch return error.OutOfMemory;
            self.child_stack.append(self.allocator, amp) catch return error.OutOfMemory;
            const rest_sym = self.tree.appendSymbol(self.allocator.dupe(u8, "%&") catch return error.OutOfMemory, span) catch return error.OutOfMemory;
            self.child_stack.append(self.allocator, rest_sym) catch return error.OutOfMemory;
        }
        const params_vec = self.tree.appendChildren(.vector, self.child_stack.items[scratch_start..], span) catch return error.OutOfMemory;
        self.child_stack.shrinkRetainingCapacity(scratch_start);

        // Build (fn params body) list using the scratch area.
        const fn_sym = self.tree.appendSymbol(self.allocator.dupe(u8, "fn") catch return error.OutOfMemory, span) catch return error.OutOfMemory;
        self.child_stack.append(self.allocator, fn_sym) catch return error.OutOfMemory;
        self.child_stack.append(self.allocator, params_vec) catch return error.OutOfMemory;
        self.child_stack.append(self.allocator, body_list) catch return error.OutOfMemory;
        const fn_list = self.tree.appendChildren(.list, self.child_stack.items[scratch_start..], span) catch return error.OutOfMemory;
        self.child_stack.shrinkRetainingCapacity(scratch_start);

        return fn_list;
    }

    fn collectFnLiteralArgs(self: *const Parser, node_id: ast.NodeId, max_n: *u32, has_percent: *bool, has_rest: *bool) void {
        const n = self.tree.node(node_id);
        switch (n.tag) {
            .symbol => {
                const name = self.tree.symbolName(node_id);
                if (std.mem.eql(u8, name, "%")) {
                    has_percent.* = true;
                } else if (std.mem.eql(u8, name, "%&")) {
                    has_rest.* = true;
                } else if (name.len > 1 and name[0] == '%') {
                    if (std.fmt.parseInt(u32, name[1..], 10)) |n_val| {
                        if (n_val > max_n.*) max_n.* = n_val;
                    } else |_| {}
                }
            },
            .list, .vector, .map, .set, .quote, .syntax_quote, .unquote, .unquote_splicing, .deref, .var_quote, .meta => {
                for (self.tree.children(node_id)) |child_id| {
                    self.collectFnLiteralArgs(child_id, max_n, has_percent, has_rest);
                }
            },
            else => {},
        }
    }

    fn lowerNode(self: *Parser, id: ast.NodeId) ParseError!CljVal {
        const n = self.tree.node(id);
        return switch (n.tag) {
            .nil => .nil,
            .boolean => CljVal{ .boolean = self.tree.booleanValue(id) },
            .integer => CljVal{ .integer = self.tree.integerValue(id) },
            .float => CljVal{ .float = self.tree.floatValue(id) },
            .character => CljVal{ .character = self.tree.characterValue(id) },
            .string => CljVal{ .string = self.allocator.dupe(u8, self.tree.stringValue(id)) catch return error.OutOfMemory },
            .regex => CljVal{ .regex = .{ .pattern = self.allocator.dupe(u8, self.tree.regexValue(id)) catch return error.OutOfMemory } },
            .ratio => CljVal{ .ratio = self.tree.ratioValue(id) },
            .big_int => CljVal{ .big_int = self.allocator.dupe(u8, self.tree.bigIntValue(id)) catch return error.OutOfMemory },
            .big_decimal => CljVal{ .big_decimal = self.allocator.dupe(u8, self.tree.bigDecimalValue(id)) catch return error.OutOfMemory },
            .symbol => CljVal{ .symbol = self.allocator.dupe(u8, self.tree.symbolName(id)) catch return error.OutOfMemory },
            .keyword => CljVal{ .keyword = self.allocator.dupe(u8, self.tree.keywordValue(id)) catch return error.OutOfMemory },
            .list => self.lowerList(id),
            .vector => self.lowerVector(id),
            .map => self.lowerMap(id),
            .set => self.lowerSet(id),
            .quote => self.lowerWrapped(id, "quote"),
            .syntax_quote => self.lowerWrapped(id, "syntax-quote"),
            .unquote => self.lowerWrapped(id, "unquote"),
            .unquote_splicing => self.lowerWrapped(id, "unquote-splicing"),
            .deref => self.lowerWrapped(id, "deref"),
            .var_quote => self.lowerWrapped(id, "var"),
            .tagged_literal => self.lowerTaggedLiteral(id),
            // Namespaced maps need *ns*/alias context the reader lacks; they are
            // resolved by the compiler. This datum path (read-string/quote) can't.
            .namespaced_map => error.UnexpectedToken,
            .meta => error.UnexpectedToken,
        };
    }

    /// Resolve a known tagged literal (#inst/#uuid/#local-date) to its constant
    /// CljVal for the read-string / datum path. Unknown tags and invalid known
    /// literals surface UnexpectedToken (records are out of scope here; the
    /// compile path emits a precise diagnostic for `-e`/source loads).
    fn lowerTaggedLiteral(self: *Parser, id: ast.NodeId) ParseError!CljVal {
        const children = self.tree.children(id);
        if (children.len != 2) return error.UnexpectedToken;
        const tag = self.tree.symbolName(children[0]);
        const value_node = children[1];
        if (self.tree.node(value_node).tag != .string) return self.fail(error.UnexpectedToken);
        const value_str = self.tree.stringValue(value_node);
        if (value_mod.tagToCljVal(tag, value_str)) |v| return v;
        return self.fail(error.UnexpectedToken);
    }

    fn lowerList(self: *Parser, id: ast.NodeId) ParseError!CljVal {
        const children = self.tree.children(id);
        if (try self.tryLowerDefWithMeta(children)) |def_form| {
            return def_form;
        }

        var items: std.ArrayListUnmanaged(CljVal) = .empty;
        for (children) |child| {
            const form = try self.lowerNode(child);
            items.append(self.allocator, form) catch return error.OutOfMemory;
        }
        const slice = items.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
        const list = PersistentList.fromSlice(self.allocator, slice) catch return error.OutOfMemory;
        return CljVal{ .list = list };
    }

    fn tryLowerDefWithMeta(self: *Parser, children: []const ast.NodeId) ParseError!?CljVal {
        if (children.len < 2) return null;
        if (self.tree.node(children[0]).tag != .symbol) return null;
        if (!std.mem.eql(u8, self.tree.symbolName(children[0]), "def")) return null;
        if (self.tree.node(children[1]).tag != .meta) return null;

        var meta_map = PersistentHashMap.empty;
        const name_id = try self.collectDefMeta(children[1], &meta_map);
        if (self.tree.node(name_id).tag != .symbol) return error.UnexpectedToken;

        const name_sym = CljVal{ .symbol = self.allocator.dupe(u8, self.tree.symbolName(name_id)) catch return error.OutOfMemory };
        if (children.len > 3) {
            for (children[3..]) |extra_id| {
                if (self.tree.node(extra_id).tag == .meta) return error.UnexpectedToken;
            }
        }
        const val_form: CljVal = if (children.len >= 3)
            try self.lowerNode(children[2])
        else
            .nil;

        var new_items: std.ArrayListUnmanaged(CljVal) = .empty;
        new_items.append(self.allocator, CljVal{ .symbol = "def*" }) catch return error.OutOfMemory;
        new_items.append(self.allocator, name_sym) catch return error.OutOfMemory;
        new_items.append(self.allocator, val_form) catch return error.OutOfMemory;
        new_items.append(self.allocator, CljVal{ .map = meta_map }) catch return error.OutOfMemory;

        const slice = new_items.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
        return CljVal{ .list = PersistentList.fromSlice(self.allocator, slice) catch return error.OutOfMemory };
    }

    fn collectDefMeta(self: *Parser, id: ast.NodeId, meta_map: *PersistentHashMap) ParseError!ast.NodeId {
        var cur = id;
        while (self.tree.node(cur).tag == .meta) {
            const meta_children = self.tree.children(cur);
            if (meta_children.len != 2) return error.UnexpectedToken;

            const key_id = meta_children[0];
            if (self.tree.node(key_id).tag != .keyword) return error.UnexpectedToken;
            const key = self.allocator.dupe(u8, self.tree.keywordValue(key_id)) catch return error.OutOfMemory;
            meta_map.* = meta_map.put(self.allocator, CljVal{ .keyword = key }, CljVal{ .boolean = true }) catch return error.OutOfMemory;

            cur = meta_children[1];
        }
        return cur;
    }

    fn lowerVector(self: *Parser, id: ast.NodeId) ParseError!CljVal {
        var vec = PersistentVector.empty;
        for (self.tree.children(id)) |child| {
            vec = vec.conj(self.allocator, try self.lowerNode(child)) catch return error.OutOfMemory;
        }
        return CljVal{ .vector = vec };
    }

    fn lowerMap(self: *Parser, id: ast.NodeId) ParseError!CljVal {
        var vec = PersistentVector.empty;
        for (self.tree.children(id)) |child| {
            vec = vec.conj(self.allocator, try self.lowerNode(child)) catch return error.OutOfMemory;
        }
        return CljVal{ .map_form = vec };
    }

    fn lowerSet(self: *Parser, id: ast.NodeId) ParseError!CljVal {
        var vec = PersistentVector.empty;
        for (self.tree.children(id)) |child| {
            vec = vec.conj(self.allocator, try self.lowerNode(child)) catch return error.OutOfMemory;
        }
        return CljVal{ .set_form = vec };
    }

    fn lowerWrapped(self: *Parser, id: ast.NodeId, head: []const u8) ParseError!CljVal {
        const children = self.tree.children(id);
        if (children.len != 1) return error.UnexpectedToken;

        var list = PersistentList.empty;
        list = list.conj(self.allocator, try self.lowerNode(children[0])) catch return error.OutOfMemory;
        list = list.conj(self.allocator, CljVal{ .symbol = head }) catch return error.OutOfMemory;
        return CljVal{ .list = list };
    }

    fn spanBetween(start: ast.Span, end: ast.Span) ast.Span {
        return .{
            .start = start.start,
            .end = end.end,
            .start_line = start.start_line,
            .start_col = start.start_col,
            .end_line = end.end_line,
            .end_col = end.end_col,
        };
    }

    fn spanFromTokenToNode(self: *const Parser, start: ast.Span, end_node: ast.NodeId) ast.Span {
        const end = self.tree.node(end_node).span;
        return .{
            .start = start.start,
            .end = end.end,
            .start_line = start.start_line,
            .start_col = start.start_col,
            .end_line = end.end_line,
            .end_col = end.end_col,
        };
    }

    fn spanFromLexerState(source: []const u8, end_pos: u32, tok: Token) ast.Span {
        const len: u32 = @intCast(tok.lexeme.len + @intFromBool(tok.tag == .keyword));
        const start = end_pos - len;
        const end_position = computeEndPosition(source[start..end_pos], tok.line, tok.col);
        return .{
            .start = start,
            .end = end_pos,
            .start_line = tok.line,
            .start_col = tok.col,
            .end_line = end_position.line,
            .end_col = end_position.col,
        };
    }

    fn computeEndPosition(bytes: []const u8, line: u32, col: u32) struct { line: u32, col: u32 } {
        var end_line = line;
        var end_col = col;
        for (bytes) |byte| {
            if (byte == '\n') {
                end_line += 1;
                end_col = 1;
            } else {
                end_col += 1;
            }
        }
        return .{ .line = end_line, .col = end_col };
    }

    fn unescape(allocator: Allocator, raw: []const u8) ![]const u8 {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '\\' and i + 1 < raw.len) {
                i += 1;
                switch (raw[i]) {
                    'n' => try buf.append(allocator, '\n'),
                    't' => try buf.append(allocator, '\t'),
                    'r' => try buf.append(allocator, '\r'),
                    '\\' => try buf.append(allocator, '\\'),
                    '"' => try buf.append(allocator, '"'),
                    else => {
                        try buf.append(allocator, '\\');
                        try buf.append(allocator, raw[i]);
                    },
                }
            } else {
                try buf.append(allocator, raw[i]);
            }
            i += 1;
        }
        return buf.toOwnedSlice(allocator);
    }
};

/// Temporary AST-to-CljVal lowering bridge shared by the parser compatibility
/// API and incremental AST compiler migration.
pub fn lowerAstNodeCompat(allocator: Allocator, tree: *const ast.Ast, id: ast.NodeId) ParseError!CljVal {
    const n = tree.node(id);
    return switch (n.tag) {
        .nil => .nil,
        .boolean => CljVal{ .boolean = tree.booleanValue(id) },
        .integer => CljVal{ .integer = tree.integerValue(id) },
        .float => CljVal{ .float = tree.floatValue(id) },
        .character => CljVal{ .character = tree.characterValue(id) },
        .string => CljVal{ .string = allocator.dupe(u8, tree.stringValue(id)) catch return error.OutOfMemory },
        .regex => CljVal{ .regex = .{ .pattern = allocator.dupe(u8, tree.regexValue(id)) catch return error.OutOfMemory } },
        .ratio => CljVal{ .ratio = tree.ratioValue(id) },
        .big_int => CljVal{ .big_int = allocator.dupe(u8, tree.bigIntValue(id)) catch return error.OutOfMemory },
        .big_decimal => CljVal{ .big_decimal = allocator.dupe(u8, tree.bigDecimalValue(id)) catch return error.OutOfMemory },
        .symbol => CljVal{ .symbol = allocator.dupe(u8, tree.symbolName(id)) catch return error.OutOfMemory },
        .keyword => CljVal{ .keyword = allocator.dupe(u8, tree.keywordValue(id)) catch return error.OutOfMemory },
        .list => lowerListCompat(allocator, tree, id),
        .vector => lowerVectorCompat(allocator, tree, id),
        .map => lowerMapCompat(allocator, tree, id),
        .set => lowerSetCompat(allocator, tree, id),
        .quote => lowerWrappedCompat(allocator, tree, id, "quote"),
        .syntax_quote => lowerWrappedCompat(allocator, tree, id, "syntax-quote"),
        .unquote => lowerWrappedCompat(allocator, tree, id, "unquote"),
        .unquote_splicing => lowerWrappedCompat(allocator, tree, id, "unquote-splicing"),
        .deref => lowerWrappedCompat(allocator, tree, id, "deref"),
        .var_quote => lowerWrappedCompat(allocator, tree, id, "var"),
        .tagged_literal => lowerTaggedLiteralCompat(tree, id),
        .namespaced_map => error.UnexpectedToken, // resolved by the compiler (needs *ns*/alias context)
        .meta => error.UnexpectedToken,
    };
}

fn lowerTaggedLiteralCompat(tree: *const ast.Ast, id: ast.NodeId) ParseError!CljVal {
    const children = tree.children(id);
    if (children.len != 2) return error.UnexpectedToken;
    const tag = tree.symbolName(children[0]);
    const value_node = children[1];
    if (tree.node(value_node).tag != .string) return error.UnexpectedToken;
    const value_str = tree.stringValue(value_node);
    return value_mod.tagToCljVal(tag, value_str) orelse error.UnexpectedToken;
}

fn lowerListCompat(allocator: Allocator, tree: *const ast.Ast, id: ast.NodeId) ParseError!CljVal {
    const children = tree.children(id);
    if (try tryLowerDefWithMetaCompat(allocator, tree, children)) |def_form| {
        return def_form;
    }

    var items: std.ArrayListUnmanaged(CljVal) = .empty;
    for (children) |child| {
        const form = try lowerAstNodeCompat(allocator, tree, child);
        items.append(allocator, form) catch return error.OutOfMemory;
    }
    const slice = items.toOwnedSlice(allocator) catch return error.OutOfMemory;
    const list = PersistentList.fromSlice(allocator, slice) catch return error.OutOfMemory;
    return CljVal{ .list = list };
}

fn tryLowerDefWithMetaCompat(allocator: Allocator, tree: *const ast.Ast, children: []const ast.NodeId) ParseError!?CljVal {
    if (children.len < 2) return null;
    if (tree.node(children[0]).tag != .symbol) return null;
    if (!std.mem.eql(u8, tree.symbolName(children[0]), "def")) return null;
    if (tree.node(children[1]).tag != .meta) return null;

    var meta_map = PersistentHashMap.empty;
    const name_id = try collectDefMetaCompat(allocator, tree, children[1], &meta_map);
    if (tree.node(name_id).tag != .symbol) return error.UnexpectedToken;

    const name_sym = CljVal{ .symbol = allocator.dupe(u8, tree.symbolName(name_id)) catch return error.OutOfMemory };
    if (children.len > 3) return error.UnexpectedToken;
    const val_form: CljVal = if (children.len >= 3)
        try lowerAstNodeCompat(allocator, tree, children[2])
    else
        .nil;

    var new_items: std.ArrayListUnmanaged(CljVal) = .empty;
    new_items.append(allocator, CljVal{ .symbol = "def*" }) catch return error.OutOfMemory;
    new_items.append(allocator, name_sym) catch return error.OutOfMemory;
    new_items.append(allocator, val_form) catch return error.OutOfMemory;
    new_items.append(allocator, CljVal{ .map = meta_map }) catch return error.OutOfMemory;

    const slice = new_items.toOwnedSlice(allocator) catch return error.OutOfMemory;
    return CljVal{ .list = PersistentList.fromSlice(allocator, slice) catch return error.OutOfMemory };
}

fn collectDefMetaCompat(
    allocator: Allocator,
    tree: *const ast.Ast,
    id: ast.NodeId,
    meta_map: *PersistentHashMap,
) ParseError!ast.NodeId {
    var cur = id;
    while (tree.node(cur).tag == .meta) {
        const meta_children = tree.children(cur);
        if (meta_children.len != 2) return error.UnexpectedToken;

        const key_id = meta_children[0];
        if (tree.node(key_id).tag != .keyword) return error.UnexpectedToken;
        const key = allocator.dupe(u8, tree.keywordValue(key_id)) catch return error.OutOfMemory;
        meta_map.* = meta_map.put(allocator, CljVal{ .keyword = key }, CljVal{ .boolean = true }) catch return error.OutOfMemory;

        cur = meta_children[1];
    }
    return cur;
}

fn lowerVectorCompat(allocator: Allocator, tree: *const ast.Ast, id: ast.NodeId) ParseError!CljVal {
    var vec = PersistentVector.empty;
    for (tree.children(id)) |child| {
        vec = vec.conj(allocator, try lowerAstNodeCompat(allocator, tree, child)) catch return error.OutOfMemory;
    }
    return CljVal{ .vector = vec };
}

fn lowerMapCompat(allocator: Allocator, tree: *const ast.Ast, id: ast.NodeId) ParseError!CljVal {
    var vec = PersistentVector.empty;
    for (tree.children(id)) |child| {
        vec = vec.conj(allocator, try lowerAstNodeCompat(allocator, tree, child)) catch return error.OutOfMemory;
    }
    return CljVal{ .map_form = vec };
}

fn lowerSetCompat(allocator: Allocator, tree: *const ast.Ast, id: ast.NodeId) ParseError!CljVal {
    var vec = PersistentVector.empty;
    for (tree.children(id)) |child| {
        vec = vec.conj(allocator, try lowerAstNodeCompat(allocator, tree, child)) catch return error.OutOfMemory;
    }
    return CljVal{ .set_form = vec };
}

fn lowerWrappedCompat(allocator: Allocator, tree: *const ast.Ast, id: ast.NodeId, head: []const u8) ParseError!CljVal {
    const children = tree.children(id);
    if (children.len != 1) return error.UnexpectedToken;

    var list = PersistentList.empty;
    list = list.conj(allocator, try lowerAstNodeCompat(allocator, tree, children[0])) catch return error.OutOfMemory;
    list = list.conj(allocator, CljVal{ .symbol = head }) catch return error.OutOfMemory;
    return CljVal{ .list = list };
}
