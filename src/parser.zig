const std = @import("std");
const Allocator = std.mem.Allocator;
const lexer_mod = @import("lexer.zig");
const Lexer = lexer_mod.Lexer;
const TokenTag = lexer_mod.TokenTag;
const Token = lexer_mod.Token;
const value_mod = @import("../data/value.zig");
const CljVal = value_mod.CljVal;
const PersistentList = value_mod.PersistentList;
const PersistentVector = value_mod.PersistentVector;
const PersistentHashMap = value_mod.PersistentHashMap;

pub const ParseError = error{
    UnexpectedToken,
    UnterminatedCollection,
    OutOfMemory,
};

pub const Parser = struct {
    lexer: Lexer,
    allocator: Allocator,
    current: Token,

    pub fn init(allocator: Allocator, source: []const u8) Parser {
        var lex = Lexer.init(source);
        const first = lex.next();
        return .{
            .lexer = lex,
            .allocator = allocator,
            .current = first,
        };
    }

    fn bump(self: *Parser) Token {
        const prev = self.current;
        self.current = self.lexer.next();
        return prev;
    }

    /// Parse all top-level forms until EOF. Returns slice of CljVals.
    pub fn parseAll(self: *Parser) ParseError![]CljVal {
        var forms: std.ArrayListUnmanaged(CljVal) = .empty;
        while (self.current.tag != .eof) {
            const form = try self.parseForm();
            forms.append(self.allocator, form) catch return error.OutOfMemory;
        }
        return forms.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
    }

    /// Parse a single form.
    pub fn parseForm(self: *Parser) ParseError!CljVal {
        return switch (self.current.tag) {
            .integer => self.parseInteger(),
            .float => self.parseFloat(),
            .string => self.parseString(),
            .symbol => self.parseSymbol(),
            .keyword => self.parseKeyword(),
            .kw_nil => {
                _ = self.bump();
                return .nil;
            },
            .kw_true => {
                _ = self.bump();
                return CljVal{ .boolean = true };
            },
            .kw_false => {
                _ = self.bump();
                return CljVal{ .boolean = false };
            },
            .lparen => self.parseList(),
            .lbracket => self.parseVector(),
            .lbrace => self.parseMap(),
            .hash_set => self.parseSet(),
            .quote => self.parseQuote(),
            .backtick => self.parseWrapped("syntax-quote"),
            .unquote => self.parseWrapped("unquote"),
            .splice_unquote => self.parseWrapped("unquote-splicing"),
            .rparen, .rbracket, .rbrace => error.UnexpectedToken,
            .eof => error.UnexpectedToken,
            .err => error.UnexpectedToken,
            .deref, .meta => error.UnexpectedToken,
        };
    }

    fn parseInteger(self: *Parser) ParseError!CljVal {
        const tok = self.bump();
        const val = std.fmt.parseInt(i64, tok.lexeme, 10) catch return error.UnexpectedToken;
        return CljVal{ .integer = val };
    }

    fn parseFloat(self: *Parser) ParseError!CljVal {
        const tok = self.bump();
        const val = std.fmt.parseFloat(f64, tok.lexeme) catch return error.UnexpectedToken;
        return CljVal{ .float = val };
    }

    fn parseString(self: *Parser) ParseError!CljVal {
        const tok = self.bump();
        // Strip quotes and unescape
        const raw = tok.lexeme[1 .. tok.lexeme.len - 1];
        const unescaped = unescape(self.allocator, raw) catch return error.OutOfMemory;
        return CljVal{ .string = unescaped };
    }

    fn parseSymbol(self: *Parser) ParseError!CljVal {
        const tok = self.bump();
        const name = self.allocator.dupe(u8, tok.lexeme) catch return error.OutOfMemory;
        return CljVal{ .symbol = name };
    }

    fn parseKeyword(self: *Parser) ParseError!CljVal {
        const tok = self.bump();
        const name = self.allocator.dupe(u8, tok.lexeme) catch return error.OutOfMemory;
        return CljVal{ .keyword = name };
    }

    fn parseList(self: *Parser) ParseError!CljVal {
        _ = self.bump(); // consume '('
        var items: std.ArrayListUnmanaged(CljVal) = .empty;
        while (self.current.tag != .rparen) {
            if (self.current.tag == .eof) return error.UnterminatedCollection;

            // After reading the 'def' symbol, handle optional ^:kw meta on the name
            if (items.items.len == 1 and
                items.items[0] == .symbol and
                std.mem.eql(u8, items.items[0].symbol, "def") and
                self.current.tag == .meta)
            {
                return self.finishDefWithMeta();
            }

            const form = try self.parseForm();
            items.append(self.allocator, form) catch return error.OutOfMemory;
        }
        _ = self.bump(); // consume ')'
        const slice = items.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
        const list = PersistentList.fromSlice(self.allocator, slice) catch return error.OutOfMemory;
        return CljVal{ .list = list };
    }

    /// Called from parseList when we see (def ^:kw... sym val).
    /// Consumes the rest of the list and returns (def* sym val {:kw true ...}).
    /// Precondition: current token is .meta ('^').
    fn finishDefWithMeta(self: *Parser) ParseError!CljVal {
        // Collect all stacked ^:keyword annotations
        var meta_keys: std.ArrayListUnmanaged([]const u8) = .empty;
        while (self.current.tag == .meta) {
            _ = self.bump(); // consume '^'
            if (self.current.tag != .keyword) return error.UnexpectedToken;
            const kw_tok = self.bump(); // keyword lexeme has no leading ':'
            const kw = self.allocator.dupe(u8, kw_tok.lexeme) catch return error.OutOfMemory;
            meta_keys.append(self.allocator, kw) catch return error.OutOfMemory;
        }
        // Next must be the var name symbol
        if (self.current.tag != .symbol) return error.UnexpectedToken;
        const name_tok = self.bump();
        const name_sym = CljVal{ .symbol = self.allocator.dupe(u8, name_tok.lexeme) catch return error.OutOfMemory };

        // Optional value form
        const val_form: CljVal = if (self.current.tag != .rparen and self.current.tag != .eof)
            try self.parseForm()
        else
            .nil;

        // Consume any additional forms (extra args; def only takes one value)
        while (self.current.tag != .rparen) {
            if (self.current.tag == .eof) return error.UnterminatedCollection;
            _ = try self.parseForm();
        }
        _ = self.bump(); // consume ')'

        // Build metadata map { "dynamic" => true, ... }
        var meta_map = PersistentHashMap.empty;
        for (meta_keys.items) |kw| {
            meta_map = meta_map.put(self.allocator, CljVal{ .keyword = kw }, CljVal{ .boolean = true }) catch return error.OutOfMemory;
        }

        // Build (def* name val meta-map)
        var new_items: std.ArrayListUnmanaged(CljVal) = .empty;
        new_items.append(self.allocator, CljVal{ .symbol = "def*" }) catch return error.OutOfMemory;
        new_items.append(self.allocator, name_sym) catch return error.OutOfMemory;
        new_items.append(self.allocator, val_form) catch return error.OutOfMemory;
        // Use .map (not .map_form) so the compiler can inspect metadata directly
        // without running it through the standard map-literal evaluation path.
        new_items.append(self.allocator, CljVal{ .map = meta_map }) catch return error.OutOfMemory;

        const slice = new_items.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
        return CljVal{ .list = PersistentList.fromSlice(self.allocator, slice) catch return error.OutOfMemory };
    }

    fn parseVector(self: *Parser) ParseError!CljVal {
        _ = self.bump(); // consume '['
        var vec = PersistentVector.empty;
        while (self.current.tag != .rbracket) {
            if (self.current.tag == .eof) return error.UnterminatedCollection;
            const form = try self.parseForm();
            vec = vec.conj(self.allocator, form) catch return error.OutOfMemory;
        }
        _ = self.bump(); // consume ']'
        return CljVal{ .vector = vec };
    }

    fn parseMap(self: *Parser) ParseError!CljVal {
        _ = self.bump(); // consume '{'
        var vec = PersistentVector.empty;
        while (self.current.tag != .rbrace) {
            if (self.current.tag == .eof) return error.UnterminatedCollection;
            const key = try self.parseForm();
            if (self.current.tag == .eof) return error.UnterminatedCollection;
            const val = try self.parseForm();
            vec = vec.conj(self.allocator, key) catch return error.OutOfMemory;
            vec = vec.conj(self.allocator, val) catch return error.OutOfMemory;
        }
        _ = self.bump(); // consume '}'
        return CljVal{ .map_form = vec };
    }

    fn parseSet(self: *Parser) ParseError!CljVal {
        _ = self.bump(); // consume '#{'
        var vec = PersistentVector.empty;
        while (self.current.tag != .rbrace) {
            if (self.current.tag == .eof) return error.UnterminatedCollection;
            const form = try self.parseForm();
            vec = vec.conj(self.allocator, form) catch return error.OutOfMemory;
        }
        _ = self.bump(); // consume '}'
        return CljVal{ .set_form = vec };
    }

    fn parseQuote(self: *Parser) ParseError!CljVal {
        _ = self.bump(); // consume '\''
        const form = try self.parseForm();
        // Build (quote <form>)
        const quote_sym = CljVal{ .symbol = "quote" };
        var list = PersistentList.empty;
        list = list.conj(self.allocator, form) catch return error.OutOfMemory;
        list = list.conj(self.allocator, quote_sym) catch return error.OutOfMemory;
        return CljVal{ .list = list };
    }

    fn parseWrapped(self: *Parser, head: []const u8) ParseError!CljVal {
        _ = self.bump(); // consume the reader-macro token
        const form = try self.parseForm();
        const head_sym = CljVal{ .symbol = head };
        var list = PersistentList.empty;
        list = list.conj(self.allocator, form) catch return error.OutOfMemory;
        list = list.conj(self.allocator, head_sym) catch return error.OutOfMemory;
        return CljVal{ .list = list };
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
