const std = @import("std");

pub const TokenTag = enum {
    // literals
    integer,
    float,
    character,
    string,
    regex,
    symbol,
    keyword,
    // constants
    kw_nil,
    kw_true,
    kw_false,
    // delimiters
    lparen,
    rparen,
    lbracket,
    rbracket,
    lbrace,
    rbrace,
    // reader macros
    quote, // '
    deref, // @
    meta, // ^
    hash_set, // #{
    hash_fn, // #(
    hash_cond, // #?
    hash_cond_splice, // #?@
    hash_discard, // #_
    var_quote, // #'
    tagged_literal, // #<tag> (e.g. #inst, #uuid, #some.ns.Record) — lexeme includes leading '#'
    namespaced_map, // #:ns / #:: / #::alias — lexeme is `#:`+spec; the map `{...}` is a separate token
    backtick, // `
    unquote, // ~
    splice_unquote, // ~@
    // special
    eof,
    err,
};

pub const Token = struct {
    tag: TokenTag,
    lexeme: []const u8,
    line: u32,
    col: u32,
};

pub const Lexer = struct {
    source: []const u8,
    pos: u32,
    line: u32,
    col: u32,

    pub fn init(source: []const u8) Lexer {
        return .{ .source = source, .pos = 0, .line = 1, .col = 1 };
    }

    pub fn next(self: *Lexer) Token {
        self.skipWhitespaceAndComments();

        if (self.pos >= self.source.len) {
            return self.makeToken(.eof, "");
        }

        const start = self.pos;
        const start_line = self.line;
        const start_col = self.col;
        const ch = self.advance();

        return switch (ch) {
            '(' => self.makeTokenAt(.lparen, "(", start_line, start_col),
            ')' => self.makeTokenAt(.rparen, ")", start_line, start_col),
            '[' => self.makeTokenAt(.lbracket, "[", start_line, start_col),
            ']' => self.makeTokenAt(.rbracket, "]", start_line, start_col),
            '{' => self.makeTokenAt(.lbrace, "{", start_line, start_col),
            '}' => self.makeTokenAt(.rbrace, "}", start_line, start_col),
            '\'' => self.makeTokenAt(.quote, "'", start_line, start_col),
            '`' => self.makeTokenAt(.backtick, "`", start_line, start_col),
            '~' => {
                if (self.pos < self.source.len and self.source[self.pos] == '@') {
                    _ = self.advance();
                    return self.makeTokenAt(.splice_unquote, "~@", start_line, start_col);
                }
                return self.makeTokenAt(.unquote, "~", start_line, start_col);
            },
            '@' => self.makeTokenAt(.deref, "@", start_line, start_col),
            '^' => self.makeTokenAt(.meta, "^", start_line, start_col),
            '#' => {
                if (self.pos < self.source.len and self.source[self.pos] == '#') {
                    _ = self.advance();
                    while (self.pos < self.source.len and isSymbolChar(self.source[self.pos])) {
                        _ = self.advance();
                    }
                    return self.makeTokenAt(.float, self.source[start..self.pos], start_line, start_col);
                }
                if (self.pos < self.source.len and self.source[self.pos] == '(') {
                    _ = self.advance();
                    return self.makeTokenAt(.hash_fn, "#(", start_line, start_col);
                }
                if (self.pos < self.source.len and self.source[self.pos] == '{') {
                    _ = self.advance();
                    return self.makeTokenAt(.hash_set, "#{", start_line, start_col);
                }
                if (self.pos < self.source.len and self.source[self.pos] == '?') {
                    _ = self.advance();
                    if (self.pos < self.source.len and self.source[self.pos] == '@') {
                        _ = self.advance();
                        return self.makeTokenAt(.hash_cond_splice, "#?@", start_line, start_col);
                    }
                    return self.makeTokenAt(.hash_cond, "#?", start_line, start_col);
                }
                if (self.pos < self.source.len and self.source[self.pos] == '"') {
                    const str_start = self.pos;
                    _ = self.advance();
                    return self.readStringAs(.regex, str_start, start_line, start_col);
                }
                if (self.pos < self.source.len and self.source[self.pos] == '_') {
                    _ = self.advance();
                    return self.makeTokenAt(.hash_discard, "#_", start_line, start_col);
                }
                if (self.pos < self.source.len and self.source[self.pos] == '\'') {
                    _ = self.advance();
                    return self.makeTokenAt(.var_quote, "#'", start_line, start_col);
                }
                if (self.pos < self.source.len and self.source[self.pos] == ':') {
                    // Namespaced map literal: `#:ns{...}`, `#::{...}` (auto-resolve to
                    // current ns), `#::alias{...}`. Lexeme carries `#:` plus the spec;
                    // the parser/compiler resolve the namespace. Stops at `{`/whitespace
                    // — the map itself is a separate token.
                    _ = self.advance(); // first ':'
                    if (self.pos < self.source.len and self.source[self.pos] == ':') {
                        _ = self.advance(); // second ':' → auto-resolve / alias form
                    }
                    while (self.pos < self.source.len and isSymbolChar(self.source[self.pos])) {
                        _ = self.advance();
                    }
                    return self.makeTokenAt(.namespaced_map, self.source[start..self.pos], start_line, start_col);
                }
                // Generic tagged literal `#<tag>` (e.g. #inst, #uuid,
                // #some.ns.Record). Must be the LAST '#'-branch so the explicit
                // macros above (#{ #( #? #?@ #" #_ #' ## #:) win. Lexeme includes
                // the leading '#'.
                if (self.pos < self.source.len and isSymbolStart(self.source[self.pos])) {
                    while (self.pos < self.source.len and isSymbolChar(self.source[self.pos])) {
                        _ = self.advance();
                    }
                    return self.makeTokenAt(.tagged_literal, self.source[start..self.pos], start_line, start_col);
                }
                return self.makeTokenAt(.err, "#", start_line, start_col);
            },
            '"' => self.readStringAs(.string, start, start_line, start_col),
            '\\' => self.readCharacter(start, start_line, start_col),
            ':' => self.readKeyword(start_line, start_col),
            '-' => {
                if (self.pos < self.source.len and isDigit(self.source[self.pos])) {
                    return self.readNumber(start, start_line, start_col);
                }
                return self.readSymbol(start, start_line, start_col);
            },
            '+' => {
                if (self.pos < self.source.len and isDigit(self.source[self.pos])) {
                    return self.readNumber(start, start_line, start_col);
                }
                return self.readSymbol(start, start_line, start_col);
            },
            else => {
                if (isDigit(ch)) {
                    return self.readNumber(start, start_line, start_col);
                }
                if (isSymbolStart(ch)) {
                    return self.readSymbol(start, start_line, start_col);
                }
                return self.makeTokenAt(.err, self.source[start..self.pos], start_line, start_col);
            },
        };
    }

    fn readStringAs(self: *Lexer, tag: TokenTag, start: u32, start_line: u32, start_col: u32) Token {
        while (self.pos < self.source.len) {
            const c = self.advance();
            if (c == '\\') {
                if (self.pos < self.source.len) _ = self.advance(); // skip escaped char
            } else if (c == '"') {
                return self.makeTokenAt(tag, self.source[start..self.pos], start_line, start_col);
            }
        }
        return self.makeTokenAt(.err, self.source[start..self.pos], start_line, start_col);
    }

    fn readCharacter(self: *Lexer, start: u32, start_line: u32, start_col: u32) Token {
        if (self.pos >= self.source.len) {
            return self.makeTokenAt(.err, self.source[start..self.pos], start_line, start_col);
        }
        _ = self.advance(); // always consume the first codepoint (handles delimiter chars like \( \) etc.)
        while (self.pos < self.source.len and !isDelimiter(self.source[self.pos])) {
            _ = self.advance();
        }
        return self.makeTokenAt(.character, self.source[start..self.pos], start_line, start_col);
    }

    fn readKeyword(self: *Lexer, start_line: u32, start_col: u32) Token {
        // `::name` is the auto-resolved-keyword shorthand. clz has no reader-level
        // ns resolution, so the leading colons are consumed and the keyword is
        // read as its bare name — without this the second ':' terminates the
        // token and `::name` silently lexes as two separate tokens.
        if (self.pos < self.source.len and self.source[self.pos] == ':') {
            _ = self.advance();
        }
        const kw_start = self.pos;
        while (self.pos < self.source.len and isSymbolChar(self.source[self.pos])) {
            _ = self.advance();
        }
        return self.makeTokenAt(.keyword, self.source[kw_start..self.pos], start_line, start_col);
    }

    fn readNumber(self: *Lexer, start: u32, start_line: u32, start_col: u32) Token {
        var is_float = false;
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (isDigit(c)) {
                self.pos += 1;
                self.col += 1;
            } else if (c == '.' and !is_float) {
                is_float = true;
                self.pos += 1;
                self.col += 1;
            } else if (c == '/') {
                self.pos += 1;
                self.col += 1;
                while (self.pos < self.source.len and isDigit(self.source[self.pos])) {
                    self.pos += 1;
                    self.col += 1;
                }
                is_float = false;
                break;
            } else if (c == 'r' or c == 'R') {
                self.pos += 1;
                self.col += 1;
                while (self.pos < self.source.len and isSymbolChar(self.source[self.pos])) {
                    self.pos += 1;
                    self.col += 1;
                }
                break;
            } else if ((c == 'x' or c == 'X') and !is_float and isZeroPrefix(self.source[start..self.pos])) {
                // hex literal: 0x10 / -0xFF
                self.pos += 1;
                self.col += 1;
                while (self.pos < self.source.len and std.ascii.isHex(self.source[self.pos])) {
                    self.pos += 1;
                    self.col += 1;
                }
                break;
            } else if (c == 'e' or c == 'E') {
                // exponent: 1e5 / 1.5e-3; only if followed by digits (else "1e" lexes as 1 + symbol e)
                var look = self.pos + 1;
                if (look < self.source.len and (self.source[look] == '+' or self.source[look] == '-')) look += 1;
                if (look < self.source.len and isDigit(self.source[look])) {
                    is_float = true;
                    while (self.pos < look) {
                        self.pos += 1;
                        self.col += 1;
                    }
                    while (self.pos < self.source.len and isDigit(self.source[self.pos])) {
                        self.pos += 1;
                        self.col += 1;
                    }
                }
                break;
            } else if (c == 'N' or c == 'M') {
                self.pos += 1;
                self.col += 1;
                if (c == 'M') is_float = true;
                break;
            } else {
                break;
            }
        }
        const tag: TokenTag = if (is_float) .float else .integer;
        return self.makeTokenAt(tag, self.source[start..self.pos], start_line, start_col);
    }

    fn readSymbol(self: *Lexer, start: u32, start_line: u32, start_col: u32) Token {
        while (self.pos < self.source.len and isSymbolChar(self.source[self.pos])) {
            self.pos += 1;
            self.col += 1;
        }
        const lexeme = self.source[start..self.pos];
        const tag: TokenTag = if (std.mem.eql(u8, lexeme, "nil"))
            .kw_nil
        else if (std.mem.eql(u8, lexeme, "true"))
            .kw_true
        else if (std.mem.eql(u8, lexeme, "false"))
            .kw_false
        else
            .symbol;
        return self.makeTokenAt(tag, lexeme, start_line, start_col);
    }

    fn skipWhitespaceAndComments(self: *Lexer) void {
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == ',') {
                self.pos += 1;
                self.col += 1;
            } else if (c == '\n') {
                self.pos += 1;
                self.line += 1;
                self.col = 1;
            } else if (c == ';') {
                // line comment
                while (self.pos < self.source.len and self.source[self.pos] != '\n') {
                    self.pos += 1;
                    self.col += 1;
                }
            } else {
                break;
            }
        }
    }

    fn advance(self: *Lexer) u8 {
        const c = self.source[self.pos];
        self.pos += 1;
        if (c == '\n') {
            self.line += 1;
            self.col = 1;
        } else {
            self.col += 1;
        }
        return c;
    }

    fn makeToken(self: *Lexer, tag: TokenTag, lexeme: []const u8) Token {
        return .{ .tag = tag, .lexeme = lexeme, .line = self.line, .col = self.col };
    }

    fn makeTokenAt(_: *Lexer, tag: TokenTag, lexeme: []const u8, line: u32, col: u32) Token {
        return .{ .tag = tag, .lexeme = lexeme, .line = line, .col = col };
    }

    fn isDigit(c: u8) bool {
        return c >= '0' and c <= '9';
    }

    /// Number lexeme consumed so far is exactly a (possibly signed) zero —
    /// the only place a hex `x` marker is valid.
    fn isZeroPrefix(lexeme: []const u8) bool {
        return std.mem.eql(u8, lexeme, "0") or
            std.mem.eql(u8, lexeme, "-0") or std.mem.eql(u8, lexeme, "+0");
    }

    fn isSymbolStart(c: u8) bool {
        return (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            c == '_' or c == '-' or c == '+' or c == '*' or
            c == '/' or c == '!' or c == '?' or c == '.' or
            c == '=' or c == '<' or c == '>' or c == '&' or
            c == '%' or c == '$';
    }

    fn isSymbolChar(c: u8) bool {
        return isSymbolStart(c) or isDigit(c) or c == '#' or c == '\'';
    }

    fn isDelimiter(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == ',' or
            c == '(' or c == ')' or c == '[' or c == ']' or c == '{' or c == '}';
    }
};
