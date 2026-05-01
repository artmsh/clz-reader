const std = @import("std");

pub const TokenTag = enum {
    // literals
    integer,
    float,
    string,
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
                // No regex engine: #"pat" parses as the string "pat" — see clz-regex-literal-shim memory.
                if (self.pos < self.source.len and self.source[self.pos] == '"') {
                    const str_start = self.pos;
                    _ = self.advance();
                    return self.readString(str_start, start_line, start_col);
                }
                return self.makeTokenAt(.err, "#", start_line, start_col);
            },
            '"' => self.readString(start, start_line, start_col),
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

    fn readString(self: *Lexer, start: u32, start_line: u32, start_col: u32) Token {
        while (self.pos < self.source.len) {
            const c = self.advance();
            if (c == '\\') {
                if (self.pos < self.source.len) _ = self.advance(); // skip escaped char
            } else if (c == '"') {
                return self.makeTokenAt(.string, self.source[start..self.pos], start_line, start_col);
            }
        }
        return self.makeTokenAt(.err, self.source[start..self.pos], start_line, start_col);
    }

    fn readKeyword(self: *Lexer, start_line: u32, start_col: u32) Token {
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

    fn isSymbolStart(c: u8) bool {
        return (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            c == '_' or c == '-' or c == '+' or c == '*' or
            c == '/' or c == '!' or c == '?' or c == '.' or
            c == '=' or c == '<' or c == '>' or c == '&' or
            c == '%';
    }

    fn isSymbolChar(c: u8) bool {
        return isSymbolStart(c) or isDigit(c) or c == '#' or c == '\'';
    }
};
