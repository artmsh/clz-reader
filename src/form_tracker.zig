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
//! Depth-0 prefixes (`'x`, `^m x`, `#tag x`, `#_x`) are counted the way the
//! parser consumes them (`prefixes`): a boundary waits until a prefix chain
//! has the forms it needs, so a chain of k links costs its reader one parse
//! of the chain, not k (clz#552). The count is an explicit stack, never
//! recursion. What the parser can reject before the chain is whole is still
//! found at once: every depth-0 token is in a `probe` span, a few tokens the
//! reader parses on their own (each byte in O(1) spans).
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
const parser = @import("parser.zig");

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
    /// The end of a top-level form, for a caller that feeds one byte at a
    /// time and parses `input[0..end]` at each. It fires when:
    /// - a depth-0 datum (atom, string, closer) became final and no depth-0
    ///   prefix still waits for a form: a top-level form ended, or a
    ///   top-level `#_` dropped its form (the parse then reads nothing, and
    ///   the caller can drop that input);
    /// - a bracket error or a depth-0 `.err` token appeared;
    /// - the input went past the parser's nesting limit (`tooDeep`).
    /// Never misses a form end. It may be a false candidate (a `#?(...)` the
    /// caller did not resolve counts as a form) — the parser decides.
    boundary: bool = false,
    /// The input up to here is final tokens: parse `input[0..end]` at a
    /// boundary, never the token left open after it. A parse would take an
    /// open atom as complete (`#_1a` before `b`), and waiting for it to end
    /// would read past a form that already has (`1` in `1xyz`).
    end: u32,
    /// Depth-0 tokens became final without ending a top-level form:
    /// `input[probe..end]` holds them, cut so that the parser rejects the
    /// input so far iff it rejects this span on its own — a prefix token
    /// alone (`'` in EDN), a dispatch prefix with the token after it (`#:x
    /// @`, `#?[`, `#=x`), a form with the prefixes before it (`^08`). The
    /// caller parses the span and, if that fails, the whole input for the
    /// error. Spans of form ends do not overlap, the others are O(1)
    /// tokens: a chain of k links is O(its bytes) to probe.
    probe: ?u32 = null,
    /// The prefixes waiting for a form where the `probe` span starts: the
    /// parser frames the span is read under, so its parse starts at this
    /// depth and fails at the nesting limit where the whole input would.
    probe_depth: u32 = 0,
    /// A depth-0 `#?(...)` closed and starts here. Whether it reads as a
    /// form or as nothing (no branch matches) is the parser's to say: the
    /// caller parses `input[cond..end]` and calls `resolveCond`. Unresolved,
    /// it counts as a form at the next `feed`.
    cond: ?u32 = null,
    /// `probe_depth` for the `cond` span.
    cond_depth: u32 = 0,
    /// `feedOne` stopped at `end` with input left to lex: handle this
    /// result, then call it again with the same input.
    more: bool = false,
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
    /// Depth-0 prefixes still waiting for a form, innermost last. One byte
    /// per pending prefix; emptied as their forms end (`formEnd`).
    prefixes: std.ArrayListUnmanaged(Prefix) = .empty,
    /// Lexing resumes here: every token ending at or before it is final.
    pos: u32 = 0,
    pending: Pending = .none,
    bad: ?Mismatch = null,
    /// What extends the token left open at the input end (it starts at
    /// `pos`) without re-lexing it; null when unknown.
    tail: ?Grow = null,
    /// The last final token was a depth-0 dispatch prefix (`commit`),
    /// starting at `dispatch_start`.
    after: After = .other,
    dispatch_start: u32 = 0,
    /// End of the last depth-0 form: the next form's probe starts here.
    checked: u32 = 0,
    /// The prefixes left waiting there.
    checked_frames: u32 = 0,
    /// Start of the probe span of the current `feed` (`Feed.probe`), and
    /// the prefixes waiting where it starts (`Feed.probe_depth`).
    probe: ?u32 = null,
    probe_frames: u32 = 0,
    /// A depth-0 `#?(` is open or just closed (`Feed.cond`); it starts
    /// here, with `cond_frames` prefixes waiting before it.
    cond_start: u32 = 0,
    cond_frames: u32 = 0,
    cond_closed: bool = false,
    /// Parser frames of the prefixes just before here, inside a bracket
    /// (`prefixes` holds the depth-0 ones): a lower bound, kept across the
    /// metadata form of a `^` and dropped at any other form.
    inner: u32 = 0,
    /// What the last final token was, where the next one counts differently.
    last: Last = .other,
    /// Open brackets that are no parser frame (`Open.frame`).
    unframed: u32 = 0,
    /// `tooDeep` has reported this input.
    deep: bool = false,
    /// Set in counting mode (`counting`), where `open` and `prefixes` stay
    /// empty and `counts` stands for them.
    counts: ?Counts = null,
    /// Where the last `feed` saw a top-level form end with no prefix left
    /// waiting (the end of its last token), if it did. Tokens after it may
    /// have been applied in the same `feed` (`1[`: the number, then `[`).
    form_end: ?u32 = null,
    /// Input length at the previous `feed` (inputs only grow).
    fed: u32 = 0,
    /// Bytes scanned so far (lexer, string and comment scans): the measure
    /// the linear-work tests bound.
    scanned: u64 = 0,

    const Open = struct {
        start: u32,
        closer: TokenTag,
        /// The list of a depth-0 `#?`.
        cond: bool = false,
        /// False for the `(` of `#?@(`: the parser reads its branches in the
        /// frame of the collection around it.
        frame: bool = true,
        /// `inner` once this bracket closes: it is the metadata form of a
        /// `^` under a bracket, and the chain it is part of goes on.
        chain: u32 = 0,
    };

    /// The depth-0 prefix the last final token was: `#tag`; one that only
    /// an opener may follow (`#:ns`, `#?@`); `#?`, the same, and its `(...)`
    /// is `Feed.cond`.
    const After = enum { other, tag, opener, cond };

    /// The nesting of a form in O(1), for finding where it ends and nothing
    /// else: bracket kinds are not kept (any closer closes), there is no
    /// boundary before the form's end and no nesting limit. Entered with
    /// the form already begun (`counting`).
    const Counts = struct {
        /// Open brackets.
        depth: u64,
        /// Depth-0 prefixes that end the walk of `formEnd` when a form
        /// reaches them: `^` (it then waits for its target) and `#_`. The
        /// other prefixes complete with the form after them, so they need
        /// no count, and a form ends the top-level one once no stop is left.
        stops: u64,
        /// The outermost prefix is a `#_`: its form ends the top-level form.
        bottom_discard: bool,

        /// A form ended at depth 0; true iff the top-level form did.
        fn formEnd(self: *Counts) bool {
            if (self.stops == 0) return true;
            self.stops -= 1;
            return self.stops == 0 and self.bottom_discard;
        }
    };

    const Last = enum {
        other,
        /// `#?@`: its `(` is no frame.
        splice,
        /// A `^` under a bracket: its metadata form comes next.
        inner_meta,
    };

    /// What a depth-0 prefix still needs, as `Parser` reads it.
    const Prefix = enum(u8) {
        /// One form, and the prefix is then a form itself: `'` `` ` `` `~`
        /// `~@` `@` `#'` `#tag` `#:ns` `#?` `#?@`, and `^` once it has its
        /// metadata.
        wrap,
        /// `^`: the metadata form, then the target.
        meta,
        /// `#?`, `#?@`, `#:ns`: as `wrap`, but one parser frame together
        /// with the bracket that must follow.
        fused,
        /// `#_`: one form, and nothing is left of either.
        discard,
    };

    const Pending = union(enum) {
        none,
        /// Unterminated string or regex starting at `start`; its body scan
        /// resumes at `scan` (one past the input end after a dangling `\`).
        string: struct { start: u32, tag: TokenTag, scan: u32 },
        /// Unterminated `;` comment (it starts at `pos`); the newline
        /// search resumes here.
        comment: u32,
    };

    const Tok = struct { tag: TokenTag, start: u32, end: u32 };

    pub fn deinit(self: *FormTracker, allocator: Allocator) void {
        self.open.deinit(allocator);
        self.prefixes.deinit(allocator);
        self.* = undefined;
    }

    /// Forget all input; keeps the stacks' capacity.
    pub fn reset(self: *FormTracker) void {
        self.open.clearRetainingCapacity();
        self.prefixes.clearRetainingCapacity();
        self.* = .{ .open = self.open, .prefixes = self.prefixes };
    }

    /// A tracker in counting mode (`Counts`) that has seen this one's final
    /// tokens and no input after them (`input[0..Feed.end]` of the last
    /// `feed`), with offsets restarting at 0: its next `feed` takes the
    /// input from `Feed.end` on. It owns no memory and never allocates.
    pub fn counting(self: *const FormTracker) FormTracker {
        var stops: u64 = 0;
        for (self.prefixes.items) |p| stops += @intFromBool(p == .meta or p == .discard);
        return .{ .counts = .{
            .depth = self.open.items.len,
            .stops = stops,
            .bottom_discard = self.prefixes.items.len > 0 and self.prefixes.items[0] == .discard,
        } };
    }

    /// Forgets the input no later `feed` reads again and returns its length
    /// k: the caller drops `input[0..k]` and feeds what is left, growing.
    /// What stays is the token open at the end; of a string or comment
    /// left open, nothing (its scan resumes at the next byte). For counting
    /// mode, which keeps no offsets.
    pub fn dropFinal(self: *FormTracker) u32 {
        const k = switch (self.pending) {
            .none => self.pos,
            .string => |s| @min(s.scan, self.fed),
            .comment => |from| @min(from, self.fed),
        };
        switch (self.pending) {
            .none => {},
            .string => |*s| s.* = .{ .start = 0, .tag = s.tag, .scan = s.scan - k },
            .comment => |*from| from.* -= k,
        }
        self.pos = 0;
        self.fed -= k;
        self.form_end = null;
        return k;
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
        return self.feedUpTo(allocator, input, false);
    }

    /// `feed`, but it stops after the first token that sets `boundary`,
    /// `probe` or `cond` (`Feed.more`), so `end` is that token's end and the
    /// caller judges it before any token after it: an error there leaves
    /// what follows unread (`[7]` after `#=x[`, where `[` ends `x`).
    pub fn feedOne(self: *FormTracker, allocator: Allocator, input: []const u8) Error!Feed {
        return self.feedUpTo(allocator, input, true);
    }

    fn feedUpTo(self: *FormTracker, allocator: Allocator, input: []const u8, one: bool) Error!Feed {
        if (input.len >= std.math.maxInt(u32)) return error.SourceTooLarge;
        const n: u32 = @intCast(input.len);
        std.debug.assert(n >= self.fed);
        const prev = self.fed;
        self.fed = n;
        self.probe = null;
        self.form_end = null;
        // A `#?(...)` the caller did not resolve counts as a form.
        const carried = self.cond_closed and self.resolveCond(true);
        if (self.bad) |m| return .{ .status = .{ .invalid = m }, .boundary = carried, .end = self.pos };
        // The open token only grew: nothing became final. Keeps a long token
        // fed byte by byte O(1) per byte instead of a re-lex of the token.
        if (self.tail) |g| if (grows(g, input[prev..])) {
            self.scanned += n - prev;
            return .{ .status = self.status(), .boundary = carried, .end = self.pos };
        };
        self.tail = null;
        var fired = carried;

        switch (self.pending) {
            .none => {},
            .comment => |from| {
                const nl = std.mem.indexOfScalarPos(u8, input, from, '\n') orelse {
                    self.scanned += n - from;
                    self.pending = .{ .comment = n };
                    return .{ .status = self.status(), .boundary = carried, .end = self.pos };
                };
                self.scanned += nl + 1 - from;
                self.pending = .none;
                self.pos = @intCast(nl + 1);
            },
            .string => |s| {
                // A dangling `\` (scan = old end + 1) escapes the first new byte.
                if (s.scan > n) return .{ .status = self.status(), .boundary = carried, .end = self.pos };
                var lx: Lexer = .{ .source = input, .pos = s.scan, .tok_start = s.start };
                const str_tag = lx.readStringAs(s.tag, s.start).tag;
                self.scanned += lx.pos - s.scan;
                if (str_tag == .err) {
                    self.pending.string.scan = scanResume(input, s.scan);
                    return .{ .status = self.status(), .boundary = carried, .end = self.pos };
                }
                self.pending = .none;
                self.pos = lx.pos;
                fired = try self.commit(allocator, .{ .tag = s.tag, .start = s.start, .end = lx.pos });
            },
        }

        var held: ?Tok = null;
        var more = false;
        while (self.bad == null) {
            if (one and (fired or self.probe != null or self.cond_closed)) {
                more = true;
                break;
            }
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
                if (held) |h| {
                    fired = try self.commit(allocator, h) or fired;
                    // `pos` is the number's end: the rest is lexed next call.
                    if (one and (fired or self.probe != null)) {
                        more = true;
                        break;
                    }
                }
                // [pos, n) is whitespace and comments; the last may be open.
                // An open one is not final: `pos` (and so `Feed.end`) stays
                // at its `;`, or a caller dropping `input[0..end]` would
                // cut the comment open and read its text as forms.
                if (openComment(input, self.pos)) |semi| {
                    self.pending = .{ .comment = n };
                    self.pos = semi;
                } else self.pos = n;
                break;
            }
            if (openString(input, t)) |str_tag| {
                if (held) |h| fired = try self.commit(allocator, h) or fired;
                const body: u32 = t.start + @as(u32, if (str_tag == .regex) 2 else 1);
                self.pending = .{ .string = .{ .start = t.start, .tag = str_tag, .scan = scanResume(input, body) } };
                self.pos = t.start;
                break;
            }
            // `~` where only an opener may stand is the error whether or not
            // `@` follows: it is final now, and an `@` after it is the next
            // read's (as on the JVM, and as before clz#552).
            const decided = tag == .unquote and (self.after == .opener or self.after == .cond);
            const open_at_end = t.end == n and !finalAtEnd(tag) and !decided;
            if (held) |h| {
                // `1e` + `5`: the number's exponent lookahead (`e`, an
                // optional sign, a digit) ran past the input end.
                if (open_at_end and h.end == t.start and exponentStart(input[t.start..])) {
                    self.pos = h.start;
                    break;
                }
                held = null;
                fired = try self.commit(allocator, h) or fired;
                if (one and (fired or self.probe != null)) {
                    // `t` is lexed again by the next call.
                    self.pos = h.end;
                    more = true;
                    break;
                }
            }
            if (open_at_end) {
                self.pos = t.start;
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
        return .{
            .status = self.status(),
            .boundary = fired,
            .end = self.pos,
            .probe = self.probe,
            .probe_depth = self.probe_frames,
            .cond = if (self.cond_closed) self.cond_start else null,
            .cond_depth = self.cond_frames,
            .more = more,
        };
    }

    /// Answers `Feed.cond`: the `#?(...)` that just closed read as a form
    /// (`yields`) or as nothing. Returns `Feed.boundary` for it: nothing
    /// waits for a form any more. A `#?` that reads as nothing leaves the
    /// prefixes around it waiting, as `#_x` does.
    pub fn resolveCond(self: *FormTracker, yields: bool) bool {
        std.debug.assert(self.cond_closed);
        self.cond_closed = false;
        // The `#?` itself.
        _ = self.prefixes.pop();
        // `checked` is the end of its `)`.
        const done = if (yields) self.popPrefixes(self.checked) else self.prefixes.items.len == 0;
        self.checked_frames = @intCast(self.prefixes.items.len);
        return done;
    }

    /// Adds `[from, the end of this feed's final tokens)` to the probe
    /// span; `frames` prefixes wait for a form at `from`.
    fn probeFrom(self: *FormTracker, from: u32, frames: u32) void {
        if (self.probe) |p| if (p <= from) return;
        self.probe = from;
        self.probe_frames = frames;
    }

    /// The read of this input failed at the nesting limit (`tooDeep` said
    /// so, or the parser did: `noteDeep`) with the rejected form still going
    /// on: brackets are open or prefixes wait for a form after the last
    /// final token. The caller then skips the rest of the form from this
    /// state (`counting`), so the skip ends where the form does. With
    /// nothing pending the form ended at the failing token and there is
    /// nothing to skip; after a bracket error there is no form end to find.
    pub fn rejectedInside(self: *const FormTracker) bool {
        return self.deep and self.bad == null and (self.open.items.len != 0 or self.prefixes.items.len != 0);
    }

    /// The parser rejected the input so far at the nesting limit. `tooDeep`
    /// is a lower bound (an atom or the inside of a bracket may be the frame
    /// too many), so the parser can be first to say.
    pub fn noteDeep(self: *FormTracker) void {
        self.deep = true;
    }

    /// `commit` in counting mode: true iff the top-level form ended or a
    /// closer came with nothing open.
    fn count(self: *FormTracker, c: *Counts, t: Tok) bool {
        // The form ended earlier in this feed (`1[`: at the number): what
        // follows is the next form's.
        if (self.form_end != null) return false;
        const ended = switch (t.tag) {
            .lparen, .hash_fn, .lbracket, .lbrace, .hash_set => {
                c.depth += 1;
                return false;
            },
            .rparen, .rbracket, .rbrace => blk: {
                if (c.depth == 0) {
                    self.bad = .{ .closer = t.start, .opener = null };
                    return true;
                }
                c.depth -= 1;
                break :blk c.depth == 0 and c.formEnd();
            },
            .integer, .float, .character, .string, .regex, .symbol, .keyword, .auto_keyword, .kw_nil, .kw_true, .kw_false => c.depth == 0 and c.formEnd(),
            .meta, .hash_discard => {
                if (c.depth == 0) c.stops += 1;
                return false;
            },
            .quote, .deref, .backtick, .unquote, .splice_unquote, .var_quote, .hash_cond, .hash_cond_splice, .namespaced_map, .tagged_literal, .err, .eof => false,
        };
        if (ended) self.form_end = t.end;
        return ended;
    }

    /// Applies a final token; returns whether it is a boundary.
    fn commit(self: *FormTracker, allocator: Allocator, t: Tok) Allocator.Error!bool {
        if (self.counts) |*c| return self.count(c, t);
        // A `#?(...)` the caller did not resolve counts as a form.
        const carried = self.cond_closed and self.resolveCond(true);
        return try self.commitToken(allocator, t) or carried;
    }

    fn commitToken(self: *FormTracker, allocator: Allocator, t: Tok) Allocator.Error!bool {
        const top_level = self.open.items.len == 0;
        // The token after a depth-0 dispatch prefix is where the parser
        // rejects a bad one (`#:x @{}`, `#?[]`): probed together with it.
        const after = self.after;
        self.after = .other;
        const alone = if (after == .other) t.start else self.dispatch_start;
        // The prefixes waiting at `alone` (meaningful at depth 0).
        const before: u32 = @intCast(self.prefixes.items.len - @intFromBool(after != .other));
        const inner = self.inner;
        self.inner = 0;
        const last = self.last;
        self.last = .other;
        switch (t.tag) {
            .lparen, .hash_fn, .lbracket, .lbrace, .hash_set => {
                // `#(` is rejected in EDN where it opens.
                if (top_level) self.probeFrom(alone, before);
                if (after == .cond) {
                    self.cond_start = self.dispatch_start;
                    self.cond_frames = before;
                }
                const frame = last != .splice;
                try self.open.append(allocator, .{
                    .start = t.start,
                    .closer = pairs.closerFor(t.tag).?,
                    .cond = after == .cond,
                    .frame = frame,
                    .chain = if (last == .inner_meta) inner else 0,
                });
                if (!frame) self.unframed += 1;
                return self.tooDeep();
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
                if (!top.frame) self.unframed -= 1;
                self.inner = top.chain;
                if (self.open.items.len != 0) return false;
                if (top.cond) {
                    // A form or nothing: the caller's to say (`Feed.cond`).
                    self.cond_closed = true;
                    self.checked = t.end;
                    return false;
                }
                return self.formEnd(t);
            },
            .integer, .float, .character, .string, .regex, .symbol, .keyword, .auto_keyword, .kw_nil, .kw_true, .kw_false => {
                if (!top_level) {
                    if (last == .inner_meta) self.inner = inner;
                    return false;
                }
                return self.formEnd(t);
            },
            // The parser fails here whatever the prefixes before it wait for.
            .err => return top_level,
            // Dispatch prefixes the parser can reject before their form
            // arrives: `#?` without `:read-cond :allow`, a top-level `#?@`,
            // `#=x`; or at the token after them.
            .hash_cond, .hash_cond_splice, .namespaced_map, .tagged_literal => {
                // Only `#tag` is a frame of its own (`Prefix.fused`).
                const fused = t.tag != .tagged_literal;
                if (t.tag == .hash_cond_splice) self.last = .splice;
                if (!top_level) {
                    self.inner = inner + @intFromBool(!fused);
                    return self.tooDeep();
                }
                try self.prefixes.append(allocator, if (fused) .fused else .wrap);
                self.probeFrom(alone, before);
                self.after = switch (t.tag) {
                    .hash_cond => .cond,
                    .tagged_literal => .tag,
                    else => .opener,
                };
                self.dispatch_start = t.start;
                return self.tooDeep();
            },
            // The datum a prefix applies to ends later; EDN rejects these
            // where they stand.
            .quote, .deref, .backtick, .unquote, .splice_unquote, .var_quote, .meta, .hash_discard => {
                if (!top_level) {
                    self.inner = inner + 1;
                    if (t.tag == .meta) self.last = .inner_meta;
                    return self.tooDeep();
                }
                try self.prefixes.append(allocator, switch (t.tag) {
                    .meta => .meta,
                    .hash_discard => .discard,
                    else => .wrap,
                });
                self.probeFrom(alone, before);
                return self.tooDeep();
            },
            .eof => return false,
        }
    }

    /// The depth-0 form ending with token `t`: `popPrefixes`, and while
    /// prefixes still wait, a probe of the form with what came since the
    /// previous one.
    fn formEnd(self: *FormTracker, t: Tok) bool {
        const from = self.checked;
        const frames = self.checked_frames;
        const done = self.popPrefixes(t.end);
        self.checked = t.end;
        self.checked_frames = @intCast(self.prefixes.items.len);
        if (done) return true;
        self.probeFrom(from, frames);
        return false;
    }

    /// True iff the token just applied took the input one past the nesting
    /// `Parser` reads (`parser.MAX_DEPTH`). Counted are the `parseFormAstOpt`
    /// frames open at this token: a bracket, a prefix waiting for its form,
    /// `#?(` and `#:ns{` as one each, the `(` of `#?@(` as none. The count
    /// is a lower bound, never more than the parser's (a prefix under a
    /// bracket counts until the next form that is not its metadata; a
    /// metadata form that is itself a prefix ends the count), so the
    /// parser rejects the input at or before this token. Reporting a boundary here
    /// lets a reader of an endless `(((…` or `'''…` stream fail after
    /// O(MAX_DEPTH) bytes instead of buffering it all. True once per input
    /// (`deep`): the parse it asks for fails, and no later one can differ.
    fn tooDeep(self: *FormTracker) bool {
        if (self.deep) return false;
        const fused = self.prefixes.getLastOrNull() == .fused;
        const frames = self.open.items.len - self.unframed + self.prefixes.items.len - @intFromBool(fused) + self.inner;
        if (frames <= parser.MAX_DEPTH) return false;
        self.deep = true;
        return true;
    }

    /// A form ended at depth 0, at `end`: gives it to the prefixes waiting
    /// for one, innermost first, as `Parser` does (`#_` drops its form and
    /// leaves the prefix around it waiting; `^` takes two). True iff none is
    /// left waiting: a top-level form ended, or a top-level `#_` dropped one.
    /// A loop, not recursion: O(prefixes completed), each popped once.
    fn popPrefixes(self: *FormTracker, end: u32) bool {
        while (self.prefixes.pop()) |p| switch (p) {
            // Completed: the prefix is itself the form its parent waits for.
            .wrap, .fused => {},
            .meta => {
                // Its slot was just freed: no allocation.
                self.prefixes.appendAssumeCapacity(.wrap);
                return false;
            },
            .discard => {
                if (self.prefixes.items.len != 0) return false;
                break;
            },
        };
        self.form_end = end;
        return true;
    }
};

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

/// If `input[from..]`, which holds only whitespace and comments, ends inside
/// a `;` comment (one after its last newline): the offset of its `;`.
fn openComment(input: []const u8, from: u32) ?u32 {
    const line: u32 = if (std.mem.lastIndexOfScalar(u8, input[from..], '\n')) |i| from + @as(u32, @intCast(i)) + 1 else from;
    const semi = std.mem.indexOfScalarPos(u8, input, line, ';') orelse return null;
    return @intCast(semi);
}
