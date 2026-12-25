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
    tagged_literal, // #<tag> (e.g. #inst, #uuid, #some.ns.Record) — lexeme includes leading '#'; or #= (`isReadEval`)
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
                    // The JVM reads a form after `##`. The usual `##Inf` is one
                    // token; a `##` alone (`## Inf`, `###_x Inf`) is a prefix
                    // that the parser completes (`isSymbolicPrefix`).
                    if (self.pos >= self.source.len or self.source[self.pos] != '#') self.skipClass(SYMBOL_CHAR);
                    return makeToken(.float, self.source[start..self.pos]);
                }
                // `#^` is the old spelling of `^`.
                if (self.pos < self.source.len and self.source[self.pos] == '^') {
                    _ = self.advance();
                    return makeToken(.meta, "#^");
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
                    self.skipClass(SYMBOL_CHAR);
                    return makeToken(.namespaced_map, self.source[start..self.pos]);
                }
                // `#=` stands before a form of its own, whatever follows it.
                if (self.pos < self.source.len and self.source[self.pos] == '=') {
                    _ = self.advance();
                    return makeToken(.tagged_literal, "#=");
                }
                // Generic tagged literal `#<tag>` (e.g. #inst, #uuid,
                // #some.ns.Record). Must be the LAST '#'-branch so the explicit
                // macros above (#{ #( #? #?@ #" #_ #' ## #^ #: #=) win. Lexeme includes
                // the leading '#'.
                if (self.pos < self.source.len and isSymbolStart(self.source[self.pos]) and unicodeSpaceAt(self.source, self.pos) == 0) {
                    self.skipClass(SYMBOL_CHAR);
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
        comptime if (builtin.target.cpu.arch.endian() != .little) {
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
        // The first character belongs to the literal whatever it is (`\(`,
        // `\;`), a whitespace one of three bytes whole. The other bytes of a
        // multibyte character are symbol chars, as all that follows.
        self.pos += @max(1, unicodeSpaceAt(self.source, self.pos));
        self.skipClass(SYMBOL_CHAR);
        return makeToken(.character, self.source[start..self.pos]);
    }

    fn readKeyword(self: *Lexer) Token {
        var tag: TokenTag = .keyword;
        if (self.pos < self.source.len and self.source[self.pos] == ':') {
            _ = self.advance();
            tag = .auto_keyword;
        }
        const kw_start = self.pos;
        self.skipClass(SYMBOL_CHAR);
        return makeToken(tag, self.source[kw_start..self.pos]);
    }

    /// A number-looking atom is one token, including an invalid suffix. The
    /// parser owns number validation; splitting a typo changes the data. Any
    /// macro character ends it, `#`, `'` and `%` included (`1#_2`).
    fn readNumber(self: *Lexer, start: u32) Token {
        self.skipClass(NUMBER_CHAR);
        const lex = self.source[start..self.pos];
        const sign: usize = @intFromBool(lex[0] == '+' or lex[0] == '-');
        const hex = lex.len >= sign + 2 and lex[sign] == '0' and (lex[sign + 1] == 'x' or lex[sign + 1] == 'X');
        const radix = std.mem.indexOfAny(u8, lex, "rR") != null;
        const float = !hex and !radix and (std.mem.indexOfAny(u8, lex, ".eE") != null or std.mem.endsWith(u8, lex, "M"));
        return makeToken(if (float) .float else .integer, lex);
    }

    fn readSymbol(self: *Lexer, start: u32) Token {
        self.skipClass(SYMBOL_CHAR);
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
            const wide = unicodeSpaceAt(self.source, self.pos);
            if (char_class[c] & WHITESPACE != 0) {
                self.pos += 1;
            } else if (wide != 0) {
                self.pos += wide;
            } else if (c == ';') {
                // line comment: resume at its '\n' (or at end of source)
                self.pos = @intCast(std.mem.indexOfScalarPos(u8, self.source, self.pos, '\n') orelse self.source.len);
            } else {
                break;
            }
        }
    }

    /// Advances over the bytes of class `class`, up to a Unicode whitespace
    /// character. O(bytes).
    inline fn skipClass(self: *Lexer, comptime class: u8) void {
        while (self.pos < self.source.len) : (self.pos += 1) {
            if (char_class[self.source[self.pos]] & class == 0) return;
            if (unicodeSpaceAt(self.source, self.pos) != 0) return;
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

    fn isSymbolStart(c: u8) bool {
        return char_class[c] & SYMBOL_START != 0;
    }
};

pub const SYMBOL_START: u8 = 1;
pub const SYMBOL_CHAR: u8 = 2;
pub const NUMBER_CHAR: u8 = 4;
pub const WHITESPACE: u8 = 8;

/// Per-byte character classes (one load instead of a compare chain), as the
/// JVM's `LispReader` splits tokens.
/// - Whitespace: `Character.isWhitespace` (`\t` to `\r`, 0x1C to 0x1F, space)
///   and `,`. The ones past ASCII are `unicodeSpaceAt`'s.
/// - Symbol char: every byte but whitespace and the terminating macros
///   `"` `;` `@` `^` `` ` `` `~` `(` `)` `[` `]` `{` `}` `\`. So `:`, `|`, control
///   characters and the bytes of non-ASCII characters are in; whether the
///   token is a name is the parser's to say (`parser.isValidToken`).
/// - Symbol start: a symbol char that is no digit, `#`, `'` or `:`.
/// - Number char: a symbol char that is no macro (`#`, `'`, `%`).
pub const char_class: [256]u8 = blk: {
    @setEvalBranchQuota(20_000);
    var t: [256]u8 = @splat(0);
    for (0..256) |i| {
        const c: u8 = @intCast(i);
        if ((c >= '\t' and c <= '\r') or (c >= 0x1C and c <= ' ') or c == ',') {
            t[i] = WHITESPACE;
            continue;
        }
        if (std.mem.indexOfScalar(u8, "\";@^`~()[]{}\\", c) != null) continue;
        t[i] = SYMBOL_CHAR;
        if (std.mem.indexOfScalar(u8, "0123456789#':", c) == null) t[i] |= SYMBOL_START;
        if (std.mem.indexOfScalar(u8, "#'%", c) == null) t[i] |= NUMBER_CHAR;
    }
    break :blk t;
};

/// Length (3) of the Unicode whitespace character that starts at `src[i]`, or
/// 0: the non-ASCII part of `Character.isWhitespace`, all of it three bytes in
/// UTF-8. U+1680, U+2000 to U+200A but the no-break U+2007, U+2028, U+2029,
/// U+205F, U+3000. O(1).
pub inline fn unicodeSpaceAt(src: []const u8, i: usize) u32 {
    if (src[i] < 0xE1 or src[i] > 0xE3 or i + 3 > src.len) return 0;
    return if (isUnicodeSpace(src[i..][0..3])) 3 else 0;
}

/// Whether the three bytes are a Unicode whitespace character. O(1).
pub fn isUnicodeSpace(b: *const [3]u8) bool {
    return switch (b[0]) {
        0xE1 => b[1] == 0x9A and b[2] == 0x80,
        0xE2 => switch (b[1]) {
            0x80 => switch (b[2]) {
                0x80...0x86, 0x88...0x8A, 0xA8, 0xA9 => true,
                else => false,
            },
            0x81 => b[2] == 0x9F,
            else => false,
        },
        0xE3 => b[1] == 0x80 and b[2] == 0x80,
        else => false,
    };
}

/// Whether `lexeme`, a `.tagged_literal`'s, is the `#=` before the form it
/// evaluates.
pub fn isReadEval(lexeme: []const u8) bool {
    return lexeme.len == 2 and lexeme[1] == '=';
}

/// Whether `lexeme` is a `##` that stands before its form (`## Inf`): a
/// `.float` token, and a prefix to the parser.
pub fn isSymbolicPrefix(lexeme: []const u8) bool {
    return lexeme.len == 2 and lexeme[0] == '#' and lexeme[1] == '#';
}
