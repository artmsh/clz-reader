const std = @import("std");
const builtin = @import("builtin");

pub const TokenTag = enum {
    // literals
    integer,
    float,
    character,
    string,
    regex,
    symbol,
    keyword,
    auto_keyword,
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
};

pub const Lexer = struct {
    source: []const u8,
    pos: u32,
    /// First byte of the token most recently returned by `next` (its true
    /// start, before any tag-dependent prefix is stripped for `lexeme`).
    /// Set at the top of `next`, right after comments/whitespace are
    /// skipped; for `.eof` this equals `source.len`.
    tok_start: u32,

    pub fn init(source: []const u8) Lexer {
        return .{ .source = source, .pos = 0, .tok_start = 0 };
    }

    pub fn next(self: *Lexer) Token {
        self.skipWhitespaceAndComments();
        self.tok_start = self.pos;

        if (self.pos >= self.source.len) {
            return makeToken(.eof, "");
        }

        const start = self.pos;
        const ch = self.advance();

        return switch (ch) {
            '(' => makeToken(.lparen, "("),
            ')' => makeToken(.rparen, ")"),
            '[' => makeToken(.lbracket, "["),
            ']' => makeToken(.rbracket, "]"),
            '{' => makeToken(.lbrace, "{"),
            '}' => makeToken(.rbrace, "}"),
            '\'' => makeToken(.quote, "'"),
            '`' => makeToken(.backtick, "`"),
            '~' => {
                if (self.pos < self.source.len and self.source[self.pos] == '@') {
                    _ = self.advance();
                    return makeToken(.splice_unquote, "~@");
                }
                return makeToken(.unquote, "~");
            },
            '@' => makeToken(.deref, "@"),
            '^' => makeToken(.meta, "^"),
            '#' => {
                if (self.pos < self.source.len and self.source[self.pos] == '#') {
                    _ = self.advance();
                    while (self.pos < self.source.len and isSymbolChar(self.source[self.pos])) {
                        _ = self.advance();
                    }
                    return makeToken(.float, self.source[start..self.pos]);
                }
                if (self.pos < self.source.len and self.source[self.pos] == '(') {
                    _ = self.advance();
                    return makeToken(.hash_fn, "#(");
                }
                if (self.pos < self.source.len and self.source[self.pos] == '{') {
                    _ = self.advance();
                    return makeToken(.hash_set, "#{");
                }
                if (self.pos < self.source.len and self.source[self.pos] == '?') {
                    _ = self.advance();
                    if (self.pos < self.source.len and self.source[self.pos] == '@') {
                        _ = self.advance();
                        return makeToken(.hash_cond_splice, "#?@");
                    }
                    return makeToken(.hash_cond, "#?");
                }
                if (self.pos < self.source.len and self.source[self.pos] == '"') {
                    const str_start = self.pos;
                    _ = self.advance();
                    return self.readStringAs(.regex, str_start);
                }
                if (self.pos < self.source.len and self.source[self.pos] == '_') {
                    _ = self.advance();
                    return makeToken(.hash_discard, "#_");
                }
                if (self.pos < self.source.len and self.source[self.pos] == '\'') {
                    _ = self.advance();
                    return makeToken(.var_quote, "#'");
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
                    return makeToken(.namespaced_map, self.source[start..self.pos]);
                }
                // Generic tagged literal `#<tag>` (e.g. #inst, #uuid,
                // #some.ns.Record). Must be the LAST '#'-branch so the explicit
                // macros above (#{ #( #? #?@ #" #_ #' ## #:) win. Lexeme includes
                // the leading '#'.
                if (self.pos < self.source.len and isSymbolStart(self.source[self.pos])) {
                    while (self.pos < self.source.len and isSymbolChar(self.source[self.pos])) {
                        _ = self.advance();
                    }
                    return makeToken(.tagged_literal, self.source[start..self.pos]);
                }
                return makeToken(.err, "#");
            },
            '"' => self.readStringAs(.string, start),
            '\\' => self.readCharacter(start),
            ':' => self.readKeyword(),
            '-' => {
                if (self.pos < self.source.len and isDigit(self.source[self.pos])) {
                    return self.readNumber(start);
                }
                return self.readSymbol(start);
            },
            '+' => {
                if (self.pos < self.source.len and isDigit(self.source[self.pos])) {
                    return self.readNumber(start);
                }
                return self.readSymbol(start);
            },
            else => {
                if (isDigit(ch)) {
                    return self.readNumber(start);
                }
                if (isSymbolStart(ch)) {
                    return self.readSymbol(start);
                }
                return makeToken(.err, self.source[start..self.pos]);
            },
        };
    }

    /// Scans a string or regex body from `pos` (just past the opening quote,
    /// or any later point outside an escape) to its closing quote; `.err`
    /// running to the end if there is none. `start` begins the lexeme.
    pub fn readStringAs(self: *Lexer, tag: TokenTag, start: u32) Token {
        var i: usize = self.pos;
        while (findQuoteOrBackslash(self.source, i)) |j| {
            if (self.source[j] == '"') {
                self.pos = @intCast(j + 1);
                return makeToken(tag, self.source[start..self.pos]);
            }
            i = @min(j + 2, self.source.len); // skip the escaped char
        }
        self.pos = @intCast(self.source.len);
        return makeToken(.err, self.source[start..self.pos]);
    }

    /// Index of the first '"' or '\\' in `src[from..]`, 16 bytes per step.
    fn findQuoteOrBackslash(src: []const u8, from: usize) ?usize {
        comptime if (builtin.cpu.arch.endian() != .little) {
            @compileError("findQuoteOrBackslash: @bitCast(@Vector(N,bool)) assumes lane 0 = LSB (little-endian)");
        };
        const V = @Vector(16, u8);
        var i = from;
        while (i + 16 <= src.len) : (i += 16) {
            const v: V = src[i..][0..16].*;
            // lane 0 = LSB (little-endian; asserted above), so bit i == byte i.
            const quote: u16 = @bitCast(v == @as(V, @splat('"')));
            const bslash: u16 = @bitCast(v == @as(V, @splat('\\')));
            const m = quote | bslash;
            if (m != 0) return i + @ctz(m);
        }
        while (i < src.len) : (i += 1) {
            if (src[i] == '"' or src[i] == '\\') return i;
        }
        return null;
    }

    fn readCharacter(self: *Lexer, start: u32) Token {
        if (self.pos >= self.source.len) {
            return makeToken(.err, self.source[start..self.pos]);
        }
        _ = self.advance(); // always consume the first codepoint (handles delimiter chars like \( \) etc.)
        while (self.pos < self.source.len and !isDelimiter(self.source[self.pos])) {
            _ = self.advance();
        }
        return makeToken(.character, self.source[start..self.pos]);
    }

    fn readKeyword(self: *Lexer) Token {
        var tag: TokenTag = .keyword;
        if (self.pos < self.source.len and self.source[self.pos] == ':') {
            _ = self.advance();
            tag = .auto_keyword;
        }
        const kw_start = self.pos;
        while (self.pos < self.source.len and isSymbolChar(self.source[self.pos])) {
            _ = self.advance();
        }
        return makeToken(tag, self.source[kw_start..self.pos]);
    }

    fn readNumber(self: *Lexer, start: u32) Token {
        var is_float = false;
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (isDigit(c)) {
                self.pos += 1;
            } else if (c == '.' and !is_float) {
                is_float = true;
                self.pos += 1;
            } else if (c == '/') {
                self.pos += 1;
                while (self.pos < self.source.len and isDigit(self.source[self.pos])) {
                    self.pos += 1;
                }
                is_float = false;
                break;
            } else if (c == 'r' or c == 'R') {
                self.pos += 1;
                while (self.pos < self.source.len and isSymbolChar(self.source[self.pos])) {
                    self.pos += 1;
                }
                break;
            } else if ((c == 'x' or c == 'X') and !is_float and isZeroPrefix(self.source[start..self.pos])) {
                // hex literal: 0x10 / -0xFF
                self.pos += 1;
                while (self.pos < self.source.len and std.ascii.isHex(self.source[self.pos])) {
                    self.pos += 1;
                }
                break;
            } else if (c == 'e' or c == 'E') {
                // exponent: 1e5 / 1.5e-3; only if followed by digits (else "1e" lexes as 1 + symbol e)
                var look = self.pos + 1;
                if (look < self.source.len and (self.source[look] == '+' or self.source[look] == '-')) look += 1;
                if (look < self.source.len and isDigit(self.source[look])) {
                    is_float = true;
                    self.pos = look;
                    while (self.pos < self.source.len and isDigit(self.source[self.pos])) {
                        self.pos += 1;
                    }
                }
                break;
            } else if (c == 'N' or c == 'M') {
                self.pos += 1;
                if (c == 'M') is_float = true;
                break;
            } else {
                break;
            }
        }
        const tag: TokenTag = if (is_float) .float else .integer;
        return makeToken(tag, self.source[start..self.pos]);
    }

    fn readSymbol(self: *Lexer, start: u32) Token {
        while (self.pos < self.source.len and isSymbolChar(self.source[self.pos])) {
            self.pos += 1;
        }
        const lexeme = self.source[start..self.pos];
        const tag: TokenTag = switch (lexeme.len) {
            3 => if (std.mem.eql(u8, lexeme, "nil")) .kw_nil else .symbol,
            4 => if (std.mem.eql(u8, lexeme, "true")) .kw_true else .symbol,
            5 => if (std.mem.eql(u8, lexeme, "false")) .kw_false else .symbol,
            else => .symbol,
        };
        return makeToken(tag, lexeme);
    }

    fn skipWhitespaceAndComments(self: *Lexer) void {
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == ',') {
                self.pos += 1;
            } else if (c == ';') {
                // line comment: resume at its '\n' (or at end of source)
                self.pos = @intCast(std.mem.indexOfScalarPos(u8, self.source, self.pos, '\n') orelse self.source.len);
            } else {
                break;
            }
        }
    }

    fn advance(self: *Lexer) u8 {
        const c = self.source[self.pos];
        self.pos += 1;
        return c;
    }

    fn makeToken(tag: TokenTag, lexeme: []const u8) Token {
        return .{ .tag = tag, .lexeme = lexeme };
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
        return char_class[c] & SYMBOL_START != 0;
    }

    fn isSymbolChar(c: u8) bool {
        return char_class[c] & SYMBOL_CHAR != 0;
    }

    fn isDelimiter(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == ',' or
            c == '(' or c == ')' or c == '[' or c == ']' or c == '{' or c == '}';
    }
};

pub const SYMBOL_START: u8 = 1;
pub const SYMBOL_CHAR: u8 = 2;

/// Per-byte character classes for the symbol scanners (one load instead of a
/// compare chain). Symbol start: ASCII letters and `_-+*/!?.=<>&%$`. Symbol
/// char: a symbol start, a digit, `#`, or `'`.
pub const char_class: [256]u8 = blk: {
    @setEvalBranchQuota(10_000);
    var t = [_]u8{0} ** 256;
    for (0..256) |i| {
        const c: u8 = @intCast(i);
        const start = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            std.mem.indexOfScalar(u8, "_-+*/!?.=<>&%$", c) != null;
        if (start) t[i] |= SYMBOL_START | SYMBOL_CHAR;
        if ((c >= '0' and c <= '9') or c == '#' or c == '\'') t[i] |= SYMBOL_CHAR;
    }
    break :blk t;
};
