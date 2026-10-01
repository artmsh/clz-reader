//! Form completeness and top-level form boundaries over stage-1 tokens
//! (clz#480). One tracker answers both questions the reader's callers ask of a
//! growing input: is it balanced / incomplete / invalid (REPL continuation,
//! `clz/bracket-state`), and may a top-level form have just ended (`(read)`,
//! `read-string`: when a parse attempt is worth making).
//!
//! Tokens come from the stage-1 lexer (`Lexer.next`, which `Tape.buildScalar`
//! is made of and `Tape.build` equals), so char literals (`\(`), regexes
//! (`#"("`), dispatch macros and comments are tokenized exactly as the parser
//! sees them. Openers and closers pair by `pairs.closerFor`, the bracket-pair
//! table's rule. The open-bracket stack is unbounded.
//!
//! Incremental: `feed` takes the whole input so far (each call extends the
//! previous one) and lexes only from the first byte not covered by a final
//! token. A token is final when more input cannot change it: it ends before
//! the input does, or it can never extend (a bracket, a closed string, a
//! single-char prefix macro). The one exception is a number directly followed
//! by an open `e`, `e+` or `e-` (`1e` may become `1e5`), which waits with it.
//! An unterminated string or `;` comment resumes where its scan stopped, and
//! a token left open at the end that only grows (`Grow`) is not re-lexed, so
//! feeding byte by byte scans each byte O(1) times. A run of non-ASCII bytes
//! outside a string is one token, so no parse attempt splits a UTF-8
//! sequence.
const std = @import("std");
const Allocator = std.mem.Allocator;
const lexer_mod = @import("lexer.zig");
const pairs = @import("pairs.zig");

const Lexer = lexer_mod.Lexer;
const TokenTag = lexer_mod.TokenTag;

pub const Error = error{ OutOfMemory, SourceTooLarge };

/// A closer that does not close the innermost open bracket. Byte offsets.
pub const Mismatch = struct {
    closer: u32,
    /// Start of the innermost unclosed opener; null when nothing is open.
    opener: ?u32,
};

pub const Status = union(enum) {
    balanced,
    /// Byte offset of the innermost unclosed opener or unterminated string.
    incomplete: u32,
    /// The first bracket error; sticky (more input cannot repair it).
    invalid: Mismatch,

    pub fn mismatch(self: Status) ?Mismatch {
        return switch (self) {
            .invalid => |m| m,
            .balanced, .incomplete => null,
        };
    }
};

pub const Feed = struct {
    status: Status,
    /// A candidate end of a top-level form, for a caller that feeds one byte
    /// at a time and parses the input at each candidate: a depth-0 datum
    /// token (atom, string, closer), dispatch prefix (`#?`, `#?@`, `#:ns`,
    /// `#tag`) or the token after one became final, or a bracket error
    /// appeared. Withheld while the input ends in an open atom, which a
    /// parse would take as complete (`#_1a` before `b`); that atom's own end
    /// is a candidate. Never misses a form end; may fire early (`'x` still
    /// needs its form) — the parser decides.
    boundary: bool,
};

/// Bracket status of `input`. O(n) time, O(depth) space.
pub fn bracketStatus(allocator: Allocator, input: []const u8) Error!Status {
    var t: FormTracker = .{};
    defer t.deinit(allocator);
    return (try t.feed(allocator, input)).status;
}

/// Incremental tracker over a growing input. Owns its open-bracket stack.
pub const FormTracker = struct {
    open: std.ArrayListUnmanaged(Open) = .empty,
    /// Lexing resumes here: every token ending at or before it is final.
    pos: u32 = 0,
    pending: Pending = .none,
    bad: ?Mismatch = null,
    /// What extends the token left open at the input end (it starts at
    /// `pos`) without re-lexing it; null when unknown.
    tail: ?Grow = null,
    /// The last final token was a depth-0 dispatch prefix (`commit`).
    after_dispatch: bool = false,
    /// Input length at the previous `feed` (inputs only grow).
    fed: u32 = 0,
    /// Bytes scanned so far (lexer, string and comment scans): the measure
    /// the linear-work tests bound.
    scanned: u64 = 0,

    const Open = struct { start: u32, closer: TokenTag };

    const Pending = union(enum) {
        none,
        /// Unterminated string or regex starting at `start`; its body scan
        /// resumes at `scan` (one past the input end after a dangling `\`).
        string: struct { start: u32, tag: TokenTag, scan: u32 },
        /// Unterminated `;` comment; the newline search resumes here.
        comment: u32,
    };

    const Tok = struct { tag: TokenTag, start: u32, end: u32 };

    pub fn deinit(self: *FormTracker, allocator: Allocator) void {
        self.open.deinit(allocator);
        self.* = undefined;
    }

    /// Forget all input; keeps the stack's capacity.
    pub fn reset(self: *FormTracker) void {
        self.open.clearRetainingCapacity();
        self.* = .{ .open = self.open };
    }

    pub fn status(self: *const FormTracker) Status {
        if (self.bad) |m| return .{ .invalid = m };
        if (self.pending == .string) return .{ .incomplete = self.pending.string.start };
        if (self.open.getLastOrNull()) |o| return .{ .incomplete = o.start };
        return .balanced;
    }

    /// Advance over `input`, the whole input so far: it must extend the
    /// input of the previous call. O(new bytes + the open token at the end)
    /// time; a string or comment left open is not rescanned.
    pub fn feed(self: *FormTracker, allocator: Allocator, input: []const u8) Error!Feed {
        if (input.len >= std.math.maxInt(u32)) return error.SourceTooLarge;
        const n: u32 = @intCast(input.len);
        std.debug.assert(n >= self.fed);
        const prev = self.fed;
        self.fed = n;
        if (self.bad) |m| return .{ .status = .{ .invalid = m }, .boundary = false };
        // The open token only grew: nothing became final. Keeps a long token
        // fed byte by byte O(1) per byte instead of a re-lex of the token.
        if (self.tail) |g| if (grows(g, input[prev..])) {
            self.scanned += n - prev;
            return .{ .status = self.status(), .boundary = false };
        };
        self.tail = null;
        var fired = false;

        switch (self.pending) {
            .none => {},
            .comment => |from| {
                const nl = std.mem.indexOfScalarPos(u8, input, from, '\n') orelse {
                    self.scanned += n - from;
                    self.pending = .{ .comment = n };
                    return .{ .status = self.status(), .boundary = false };
                };
                self.scanned += nl + 1 - from;
                self.pending = .none;
                self.pos = @intCast(nl + 1);
            },
            .string => |s| {
                // A dangling `\` (scan = old end + 1) escapes the first new byte.
                if (s.scan > n) return .{ .status = self.status(), .boundary = false };
                var lx: Lexer = .{ .source = input, .pos = s.scan, .tok_start = s.start };
                const str_tag = lx.readStringAs(s.tag, s.start).tag;
                self.scanned += lx.pos - s.scan;
                if (str_tag == .err) {
                    self.pending.string.scan = scanResume(input, s.scan);
                    return .{ .status = self.status(), .boundary = false };
                }
                self.pending = .none;
                self.pos = lx.pos;
                fired = try self.commit(allocator, .{ .tag = s.tag, .start = s.start, .end = lx.pos });
            },
        }

        var held: ?Tok = null;
        var open_atom = false;
        while (self.bad == null) {
            var lx: Lexer = .{ .source = input, .pos = self.pos, .tok_start = self.pos };
            const tag = lx.next().tag;
            var t: Tok = .{ .tag = tag, .start = lx.tok_start, .end = lx.pos };
            // A run of non-ASCII bytes outside a string (each its own `.err`
            // token) is one token here: a parse attempt inside a UTF-8
            // sequence would split it across two syntax errors.
            if (tag == .err and input[t.start] >= 0x80) {
                while (t.end < n and input[t.end] >= 0x80) t.end += 1;
            }
            self.scanned += t.end - self.pos;
            if (tag == .eof) {
                if (held) |h| fired = try self.commit(allocator, h) or fired;
                // [pos, n) is whitespace and comments; the last may be open.
                if (openComment(input, self.pos)) self.pending = .{ .comment = n };
                self.pos = n;
                break;
            }
            if (openString(input, t)) |str_tag| {
                if (held) |h| fired = try self.commit(allocator, h) or fired;
                const body: u32 = t.start + @as(u32, if (str_tag == .regex) 2 else 1);
                self.pending = .{ .string = .{ .start = t.start, .tag = str_tag, .scan = scanResume(input, body) } };
                self.pos = t.start;
                break;
            }
            const open_at_end = t.end == n and !finalAtEnd(tag);
            if (held) |h| {
                // `1e` + `5`: the number's exponent lookahead (`e`, an
                // optional sign, a digit) ran past the input end.
                if (open_at_end and h.end == t.start and exponentStart(input[t.start..])) {
                    self.pos = h.start;
                    open_atom = true;
                    break;
                }
                held = null;
                fired = try self.commit(allocator, h) or fired;
            }
            if (open_at_end) {
                self.pos = t.start;
                open_atom = isAtom(tag);
                self.tail = growClass(tag, input[t.start..]);
                break;
            }
            self.pos = t.end;
            if (tag == .integer or tag == .float) {
                held = t;
                continue;
            }
            fired = try self.commit(allocator, t) or fired;
        }
        return .{ .status = self.status(), .boundary = fired and (self.bad != null or !open_atom) };
    }

    /// Applies a final token; returns whether it is a candidate boundary.
    fn commit(self: *FormTracker, allocator: Allocator, t: Tok) Allocator.Error!bool {
        const top_level = self.open.items.len == 0;
        // The token after a depth-0 dispatch prefix is where the parser
        // rejects a bad one (`#:x @{}`, `#?[]`).
        const after_dispatch = self.after_dispatch;
        self.after_dispatch = false;
        switch (t.tag) {
            .lparen, .hash_fn, .lbracket, .lbrace, .hash_set => {
                try self.open.append(allocator, .{ .start = t.start, .closer = pairs.closerFor(t.tag).? });
                return after_dispatch;
            },
            .rparen, .rbracket, .rbrace => {
                const top = self.open.getLastOrNull() orelse {
                    self.bad = .{ .closer = t.start, .opener = null };
                    return true;
                };
                if (top.closer != t.tag) {
                    self.bad = .{ .closer = t.start, .opener = top.start };
                    return true;
                }
                _ = self.open.pop();
                return self.open.items.len == 0;
            },
            .integer, .float, .character, .string, .regex, .symbol, .keyword, .auto_keyword, .kw_nil, .kw_true, .kw_false, .err => return top_level,
            // Dispatch prefixes the parser can reject before their form
            // arrives: `#?` without `:read-cond :allow`, a top-level `#?@`,
            // `#::{}` without a namespace, `#=x`.
            .hash_cond, .hash_cond_splice, .namespaced_map, .tagged_literal => {
                self.after_dispatch = top_level;
                return top_level;
            },
            // The datum a prefix applies to ends later.
            .quote, .deref, .meta, .backtick, .unquote, .splice_unquote, .var_quote, .hash_discard, .eof => return after_dispatch,
        }
    }
};

/// Tokens a parse at the input end would take as complete although more
/// input could extend them.
fn isAtom(tag: TokenTag) bool {
    return switch (tag) {
        .integer, .float, .character, .symbol, .keyword, .auto_keyword, .kw_nil, .kw_true, .kw_false => true,
        // An open string, `\`, `#` or `#?` at the end parses as incomplete.
        .string, .regex, .err, .lparen, .rparen, .lbracket, .rbracket, .lbrace, .rbrace, .quote, .deref, .meta, .hash_set, .hash_fn, .hash_cond, .hash_cond_splice, .hash_discard, .var_quote, .tagged_literal, .namespaced_map, .backtick, .unquote, .splice_unquote, .eof => false,
    };
}

/// The bytes that extend a token open at the input end, as the lexer scans
/// it, so a feed of only such bytes needs no re-lex.
const Grow = enum {
    /// `Lexer` symbol characters: symbols, keywords, tagged literals,
    /// `#:ns`, `##Inf`, radix numbers.
    symbol,
    /// Anything but a `Lexer.isDelimiter` byte: a char literal's body.
    char_body,
    /// Decimal digits: integer, fraction, ratio denominator, exponent.
    digits,
    /// Hex digits after `0x`.
    hex,
    /// Non-ASCII bytes outside a string (one `.err` run).
    high,
};

/// What extends the open token `tok` (it runs to the input end); null when
/// the next byte may end or reshape it in a way `grows` does not model —
/// a re-lex of the token then, which happens O(1) times per token.
fn growClass(tag: TokenTag, tok: []const u8) ?Grow {
    return switch (tag) {
        // A lone `+`/`-` turns into a number before a digit.
        .symbol => if (tok.len == 1 and (tok[0] == '+' or tok[0] == '-')) null else .symbol,
        .keyword, .auto_keyword, .kw_nil, .kw_true, .kw_false, .tagged_literal => .symbol,
        // `#:` may still take a second `:`.
        .namespaced_map => if (tok.len == 2) null else .symbol,
        .character => .char_body,
        .integer, .float => numberGrow(tok),
        .err => if (tok[0] >= 0x80) .high else null,
        .string, .regex, .lparen, .rparen, .lbracket, .rbracket, .lbrace, .rbrace, .quote, .deref, .meta, .hash_set, .hash_fn, .hash_cond, .hash_cond_splice, .hash_discard, .var_quote, .backtick, .unquote, .splice_unquote, .eof => null,
    };
}

/// `Lexer.readNumber`'s continuation of a number lexeme: symbol characters
/// after a radix `r` (and in `##Inf`), hex digits after `0x`, nothing after
/// an `N`/`M` suffix, else digits (a `.`, `/`, `e` or suffix re-lexes).
fn numberGrow(tok: []const u8) ?Grow {
    if (tok[0] == '#') return .symbol;
    if (std.mem.indexOfAny(u8, tok, "rR") != null) return .symbol;
    if (std.mem.indexOfAny(u8, tok, "xX") != null) return .hex;
    return switch (tok[tok.len - 1]) {
        'N', 'M' => null,
        else => .digits,
    };
}

/// True iff every byte of `new` extends a token of class `g`. O(new.len).
fn grows(g: Grow, new: []const u8) bool {
    for (new) |c| {
        const ok = switch (g) {
            .symbol => lexer_mod.char_class[c] & lexer_mod.SYMBOL_CHAR != 0,
            .char_body => switch (c) {
                ' ', '\t', '\r', '\n', ',', '(', ')', '[', ']', '{', '}' => false,
                else => true,
            },
            .digits => c >= '0' and c <= '9',
            .hex => std.ascii.isHex(c),
            .high => c >= 0x80,
        };
        if (!ok) return false;
    }
    return true;
}

/// True iff `tok`, an open token right after a number, may still turn out to
/// be that number's exponent: `e`/`E`, optionally with its sign, and nothing
/// more (any other second byte ends the number's lookahead).
fn exponentStart(tok: []const u8) bool {
    if (tok[0] | 0x20 != 'e') return false;
    return tok.len == 1 or (tok.len == 2 and (tok[1] == '+' or tok[1] == '-'));
}

/// True iff no further input can change a token of this tag that ends at the
/// input end (atoms grow; `~` may become `~@`, `#?` `#?@`, a lone `#` `#(`).
fn finalAtEnd(tag: TokenTag) bool {
    return switch (tag) {
        .lparen, .rparen, .lbracket, .rbracket, .lbrace, .rbrace, .string, .regex, .quote, .deref, .meta, .backtick, .splice_unquote, .hash_set, .hash_fn, .hash_cond_splice, .hash_discard, .var_quote => true,
        .integer, .float, .character, .symbol, .keyword, .auto_keyword, .kw_nil, .kw_true, .kw_false, .unquote, .hash_cond, .tagged_literal, .namespaced_map, .eof, .err => false,
    };
}

/// The tag (`.string`/`.regex`) of an `.err` token that is a string or regex
/// running unterminated to the input end, else null.
fn openString(input: []const u8, t: FormTracker.Tok) ?TokenTag {
    if (t.tag != .err or t.end != input.len) return null;
    if (input[t.start] == '"') return .string;
    if (t.end - t.start > 1 and input[t.start] == '#' and input[t.start + 1] == '"') return .regex;
    return null;
}

/// Where the body scan of a string left open at `input.len` resumes, given
/// that it started at `from`, a unit boundary with no closing quote after it:
/// past the end when the trailing run of `\` is odd (its last one escapes the
/// next byte). The run's first `\` is at a boundary — the byte before it is
/// not a `\`, or is `from - 1`. O(length of the trailing `\` run).
fn scanResume(input: []const u8, from: u32) u32 {
    const n: u32 = @intCast(input.len);
    var k = n;
    while (k > from and input[k - 1] == '\\') k -= 1;
    return n + ((n - k) & 1);
}

/// True iff `input[from..]`, which holds only whitespace and comments, ends
/// inside a `;` comment (one after its last newline).
fn openComment(input: []const u8, from: u32) bool {
    const rest = input[from..];
    const line = if (std.mem.lastIndexOfScalar(u8, rest, '\n')) |i| rest[i + 1 ..] else rest;
    return std.mem.indexOfScalar(u8, line, ';') != null;
}
