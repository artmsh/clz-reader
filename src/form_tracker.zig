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
//! single-char prefix macro). Numeric-looking atoms also wait for their end:
//! `1e` may become `1e5`, and `1xyz` must be rejected as one number token.
//! An unterminated string or `;` comment resumes where its scan stopped, and
//! a token left open at the end that only grows (`Grow`) is not re-lexed, so
//! feeding byte by byte scans each byte O(1) times. A non-ASCII character
//! outside a string is part of a name, or whitespace that ends one once its
//! last byte is there, so no parse attempt splits a UTF-8 sequence.
const std = @import("std");
const Allocator = std.mem.Allocator;
const lexer_mod = @import("lexer.zig");
const pairs = @import("pairs.zig");
const parser = @import("parser.zig");
const ast = @import("ast.zig");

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
    /// open atom as complete (`#_1a` before `b`).
    end: u32,
    /// Depth-0 tokens became final without ending a top-level form:
    /// `input[probe..end]` holds them, cut so that the parser rejects the
    /// input so far iff it rejects this span on its own — a prefix token
    /// alone (`'` in EDN), a dispatch prefix with the token after it (`#:x
    /// @`, `#?[`), a form with the prefixes before it (`^08`). The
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
    /// What the form the `probe` span ends with must be, and the form the
    /// `cond` span reads as: the caller asks `Role.fits`. Exact after
    /// `feedOne`; after a `feed` of several tokens, the last form's.
    probe_role: Role = .{},
    cond_role: Role = .{},
    /// `feedOne` stopped at `end` with input left to lex: handle this
    /// result, then call it again with the same input.
    more: bool = false,
};

/// What the prefixes before a span make of its last form. The parser rejects
/// a form that is no metadata right after it, and one that takes none, but a
/// span cut after the `^` does not show it whose form it is (`^^:m 1 x`:
/// the span ` 1`).
pub const Role = struct {
    /// The metadata of a `^`.
    metadata: bool = false,
    /// The target of a `^`.
    target: bool = false,
    /// The name of a `##`.
    symbolic: bool = false,
    /// A tagged literal around the form is the metadata or target of a `^`.
    tagged: bool = false,
    /// No form will do: `^'x` has a quoted form for its metadata.
    never: bool = false,

    /// True iff the parser accepts `form`, read by `p`, in this role. O(1)
    /// and the metadata chain on `form`.
    pub fn fits(self: Role, p: *const parser.Parser, form: ast.NodeId) bool {
        if (self.never or (self.tagged and p.opts.tagged_data)) return false;
        if (self.metadata and !p.isMetaForm(form)) return false;
        if (self.target and !p.takesMeta(form)) return false;
        return !self.symbolic or p.symbolicForm(form) != null;
    }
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
    /// Start of the probe span of the current `feed` (`Feed.probe`), the
    /// prefixes waiting where it starts (`Feed.probe_depth`), and what the
    /// form it ends with is to them (`Feed.probe_role`).
    probe: ?u32 = null,
    probe_frames: u32 = 0,
    role: Role = .{},
    /// What the parser behind the tracker reads by. Its `dialect` sets where
    /// a number ends (`parser.numberEnd`), its `max_depth` where the input
    /// is refused (`tooDeep`), its `read_cond` and `features` which branch
    /// of a conditional a skip takes, if any (`counting`). Set before the first `feed`; outlives
    /// `reset`. `features` is borrowed for the tracker's lifetime.
    opts: parser.Options = .{},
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

    /// Recovery nesting: ordinary brackets and prefixes are counts; only
    /// conditional branch selection needs frames. No nesting limit and no
    /// boundary before the rejected form ends. Bracket kinds are not kept.
    const Counts = struct {
        depth: u64 = 0,
        forms: PendingForms = .{},
        /// Only conditionals whose result can end a prefix chain need a
        /// frame. Ordinary bracket nesting and prefix chains remain counts.
        conds: std.ArrayListUnmanaged(Cond) = .empty,

        const Cond = struct {
            depth: u64,
            outer: PendingForms,
            /// What the conditional waits for, as `Parser.parseReaderCondBody`
            /// reads it.
            phase: enum {
                opener,
                feature,
                /// The form of a feature that is not active.
                dropped,
                /// The form of the active feature: what it reads as.
                winner,
                /// Forms after that.
                rest,
            } = .opener,
            /// What it reads as so far: nothing, a form, or a form that is
            /// an active feature to a conditional around it.
            result: Result = .nothing,
        };

        const Result = enum { nothing, form, active };

        const PendingForms = struct {
            stops: u64 = 0,
            started: bool = false,
            bottom_discard: bool = false,

            fn prefix(self: *PendingForms, tag: TokenTag) void {
                if (!self.started) self.bottom_discard = tag == .hash_discard;
                self.started = true;
                if (tag == .meta or tag == .hash_discard) self.stops += 1;
            }

            /// Null means a required form is still missing; otherwise the
            /// optional form completed and the bool says whether it yields.
            fn finish(self: *PendingForms, yields: bool) ?bool {
                if (!yields) return if (self.started) null else false;
                if (self.stops == 0) return true;
                self.stops -= 1;
                return if (self.stops == 0 and self.bottom_discard) false else null;
            }
        };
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
        /// One form, and the prefix is then a form itself, a list of the
        /// two: `'` `~` `~@` `@` `#'`.
        wrap,
        /// As `wrap`; what the form becomes is the caller's to say: `` ` ``
        /// and `#=`.
        caller,
        /// As `wrap`: `#tag`.
        tag,
        /// As `wrap`; the form is a float: `##`.
        symbolic,
        /// `^`: the metadata form, then the target.
        meta,
        /// `^` with its metadata: the target.
        target,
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

    const Tok = struct {
        tag: TokenTag,
        start: u32,
        end: u32,
        active_feature: bool = false,
        /// A `##` before its form (`Lexer` tags it `.float`).
        prefix: bool = false,
        /// A `#=` (`Lexer` tags it `.tagged_literal`).
        eval: bool = false,

        fn of(token: lexer_mod.Token, start: u32, end: u32) Tok {
            return .{
                .tag = token.tag,
                .start = start,
                .end = end,
                .prefix = token.tag == .float and lexer_mod.isSymbolicPrefix(token.lexeme),
                .eval = token.tag == .tagged_literal and lexer_mod.isReadEval(token.lexeme),
            };
        }
    };

    pub fn deinit(self: *FormTracker, allocator: Allocator) void {
        self.open.deinit(allocator);
        self.prefixes.deinit(allocator);
        if (self.counts) |*c| c.conds.deinit(allocator);
        self.* = undefined;
    }

    /// Forget all input; keeps the stacks' capacity.
    pub fn reset(self: *FormTracker) void {
        self.open.clearRetainingCapacity();
        self.prefixes.clearRetainingCapacity();
        self.* = .{ .open = self.open, .prefixes = self.prefixes, .opts = self.opts };
    }

    /// Replays the failed read's final tokens into recovery state. This
    /// preserves which conditional branch yields, including a conditional
    /// already open at the error. `form_end` is set if the rejected form ends
    /// with `input`: the parser can be first to refuse, at the `)` of a
    /// conditional whose `#?` still counted as waiting (`rejectedInside`).
    /// O(input); space O(relevant conditionals), constant for ordinary
    /// bracket nesting and prefix chains.
    pub fn counting(input: []const u8, opts: parser.Options, allocator: Allocator) Allocator.Error!FormTracker {
        var t: FormTracker = .{ .counts = .{}, .opts = opts };
        errdefer t.deinit(allocator);
        var lx = Lexer.init(input);
        while (true) {
            const tok = lx.next();
            if (tok.tag == .eof) break;
            if (tok.tag == .integer or tok.tag == .float) lx.pos = parser.numberEnd(opts.dialect, input, lx.tok_start, lx.pos);
            var applied: Tok = .of(tok, lx.tok_start, lx.pos);
            applied.active_feature = tok.tag == .keyword and opts.isActive(tok.lexeme);
            _ = try t.count(allocator, &t.counts.?, applied);
        }
        return t;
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
    /// time; a string or comment left open is not rescanned. After an error
    /// only `reset` and `deinit` may be called: part of `input` may have been
    /// applied, so the same input fed again can miss a bracket.
    pub fn feed(self: *FormTracker, allocator: Allocator, input: []const u8) Error!Feed {
        return self.feedUpTo(allocator, input, false);
    }

    /// `feed`, but it stops after the first token that sets `boundary`,
    /// `probe` or `cond` (`Feed.more`), so `end` is that token's end and the
    /// caller judges it before any token after it: an error there leaves
    /// what follows unread (`[7]` after `#<x[`, where `[` ends the token).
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
        self.role = .{};
        self.form_end = null;
        // A `#?(...)` the caller did not resolve counts as a form.
        const carried = self.cond_closed and self.resolveCond(true);
        if (self.bad) |m| return .{ .status = .{ .invalid = m }, .boundary = carried, .end = self.pos };
        // The open token only grew: nothing became final. Keeps a long token
        // fed byte by byte O(1) per byte instead of a re-lex of the token.
        if (self.tail) |g| if (grows(g, input, prev)) {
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
            const token = lx.next();
            const tag = token.tag;
            var t: Tok = .of(token, lx.tok_start, lx.pos);
            const is_number = (tag == .integer or tag == .float) and !t.prefix;
            const run_on = is_number and blk: {
                t.end = parser.numberEnd(self.opts.dialect, input, t.start, t.end);
                break :blk t.end != lx.pos;
            };
            t.active_feature = self.counts != null and tag == .keyword and self.opts.isActive(token.lexeme);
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
                if (held) |h| {
                    held = null;
                    fired = try self.commit(allocator, h) or fired;
                    if (one and (fired or self.probe != null)) {
                        self.pos = h.end;
                        more = true;
                        break;
                    }
                }
                const body: u32 = t.start + @as(u32, if (str_tag == .regex) 2 else 1);
                self.pending = .{ .string = .{ .start = t.start, .tag = str_tag, .scan = scanResume(input, body) } };
                self.pos = t.start;
                break;
            }
            // `~` where only an opener may stand is the error whether or not
            // `@` follows: it is final now, and an `@` after it is the next
            // read's (as on the JVM, and as before clz#552).
            const decided = tag == .unquote and (self.after == .opener or self.after == .cond);
            const open_at_end = t.end == n and !finalAtEnd(tag) and !t.eval and !decided;
            if (held) |h| {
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
                self.tail = if (run_on) .run_on else growClass(tag, input[t.start..]);
                break;
            }
            self.pos = t.end;
            if (is_number) {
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
            .probe_role = self.role,
            .cond = if (self.cond_closed) self.cond_start else null,
            .cond_depth = self.cond_frames,
            .cond_role = if (self.cond_closed) roleOf(self.prefixes.items[0..self.cond_frames], self.cond_frames) else .{},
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
    /// final token. The caller then skips the rest of the form, if any, from
    /// this state (`FormSkip.init`), so the skip ends where the form does. With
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
    fn count(self: *FormTracker, allocator: Allocator, c: *Counts, t: Tok) Allocator.Error!bool {
        if (self.form_end != null) return false;
        if (c.conds.getLastOrNull()) |cond| if (cond.phase == .opener and t.tag != .lparen) {
            // A `#?` with no list is an error, and no conditional here.
            c.forms = cond.outer;
            _ = c.conds.pop();
        };
        const level = if (c.conds.getLastOrNull()) |cond| cond.depth else 0;
        if (c.conds.items.len != 0 and c.depth == level) {
            const cond = &c.conds.items[c.conds.items.len - 1];
            if (cond.phase == .opener) {
                c.depth += 1;
                cond.depth = c.depth;
                cond.phase = .feature;
                return false;
            }
            // Any closer closes it, as it does any bracket here.
            if (t.tag == .rparen or t.tag == .rbracket or t.tag == .rbrace) {
                const closed = c.conds.pop().?;
                c.depth -= 1;
                c.forms = closed.outer;
                return self.countFormEnd(c, closed.result, t.end);
            }
        }
        const ended = switch (t.tag) {
            .hash_cond, .hash_cond_splice => {
                if (c.depth != level) return false;
                // Only a conditional that is resolved can read as nothing.
                // Kept as written it is a tag and a list, and refused it is
                // no one's to resolve: a prefix with its form, either way.
                if (self.opts.read_cond != .allow or self.opts.dialect == .edn) {
                    c.forms.prefix(t.tag);
                    return false;
                }
                try c.conds.append(allocator, .{ .depth = c.depth, .outer = c.forms });
                c.forms = .{};
                return false;
            },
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
                break :blk c.depth == level;
            },
            .integer, .float, .character, .string, .regex, .symbol, .keyword, .auto_keyword, .kw_nil, .kw_true, .kw_false => blk: {
                if (t.prefix) {
                    if (c.depth == level) c.forms.prefix(t.tag);
                    return false;
                }
                break :blk c.depth == level;
            },
            .meta, .hash_discard, .quote, .deref, .backtick, .unquote, .splice_unquote, .var_quote, .namespaced_map, .tagged_literal => {
                if (c.depth == level) c.forms.prefix(t.tag);
                return false;
            },
            .err, .eof => false,
        };
        return ended and self.countFormEnd(c, if (t.active_feature) .active else .form, t.end);
    }

    fn countFormEnd(self: *FormTracker, c: *Counts, read: Counts.Result, end: u32) bool {
        const bare = !c.forms.started;
        const yields = c.forms.finish(read != .nothing) orelse return false;
        if (c.conds.items.len != 0) {
            const cond = &c.conds.items[c.conds.items.len - 1];
            c.forms = .{};
            // It still waits for what it waited for.
            if (!yields) return false;
            // A form with a prefix is no keyword.
            const result: Counts.Result = if (bare) read else .form;
            switch (cond.phase) {
                .opener, .rest => {},
                .feature => cond.phase = if (result == .active) .winner else .dropped,
                .dropped => cond.phase = .feature,
                .winner => {
                    cond.result = result;
                    cond.phase = .rest;
                },
            }
            return false;
        }
        self.form_end = end;
        return true;
    }

    /// Applies a final token; returns whether it is a boundary.
    fn commit(self: *FormTracker, allocator: Allocator, t: Tok) Allocator.Error!bool {
        if (self.counts) |*c| return self.count(allocator, c, t);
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
                if (t.prefix) return self.wrapPrefix(allocator, t.tag, top_level, inner, alone, before);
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
            // `#=`; or at the token after them.
            .hash_cond, .hash_cond_splice, .namespaced_map, .tagged_literal => {
                // Only `#tag` is a frame of its own (`Prefix.fused`).
                const fused = t.tag != .tagged_literal;
                if (t.tag == .hash_cond_splice) self.last = .splice;
                if (!top_level) {
                    self.inner = inner + @intFromBool(!fused);
                    return self.tooDeep();
                }
                try self.prefixes.append(allocator, if (fused) .fused else if (t.eval) .caller else .tag);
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
            .quote, .deref, .backtick, .unquote, .splice_unquote, .var_quote, .meta, .hash_discard => return self.wrapPrefix(allocator, t.tag, top_level, inner, alone, before),
            .eof => return false,
        }
    }

    /// `commitToken` for a prefix whose form is all it still needs.
    fn wrapPrefix(self: *FormTracker, allocator: Allocator, tag: TokenTag, top_level: bool, inner: u32, alone: u32, before: u32) Allocator.Error!bool {
        if (!top_level) {
            self.inner = inner + 1;
            if (tag == .meta) self.last = .inner_meta;
            return self.tooDeep();
        }
        try self.prefixes.append(allocator, switch (tag) {
            .meta => .meta,
            .hash_discard => .discard,
            .backtick => .caller,
            .float => .symbolic,
            else => .wrap,
        });
        self.probeFrom(alone, before);
        return self.tooDeep();
    }

    /// The depth-0 form ending with token `t`: `popPrefixes`, and while
    /// prefixes still wait, a probe of the form with what came since the
    /// previous one.
    fn formEnd(self: *FormTracker, t: Tok) bool {
        const from = self.checked;
        const frames = self.checked_frames;
        self.role = roleOf(self.prefixes.items, frames);
        const done = self.popPrefixes(t.end);
        self.checked = t.end;
        self.checked_frames = @intCast(self.prefixes.items.len);
        if (done) return true;
        self.probeFrom(from, frames);
        return false;
    }

    /// True iff the token just applied took the input one past the nesting
    /// `Parser` reads (`Options.max_depth`). Counted are the `parseFormAstOpt`
    /// frames open at this token: a bracket, a prefix waiting for its form,
    /// `#?(` and `#:ns{` as one each, the `(` of `#?@(` as none. The count
    /// is a lower bound, never more than the parser's (a prefix under a
    /// bracket counts until the next form that is not its metadata; a
    /// metadata form that is itself a prefix ends the count), so the
    /// parser rejects the input at or before this token. Reporting a boundary here
    /// lets a reader of an endless `(((…` or `'''…` stream fail after
    /// O(`max_depth`) bytes instead of buffering it all. True once per input
    /// (`deep`): the parse it asks for fails, and no later one can differ.
    fn tooDeep(self: *FormTracker) bool {
        if (self.deep) return false;
        const fused = self.prefixes.getLastOrNull() == .fused;
        const frames = self.open.items.len - self.unframed + self.prefixes.items.len - @intFromBool(fused) + self.inner;
        if (frames <= self.opts.max_depth) return false;
        self.deep = true;
        return true;
    }

    /// The role of a form that ends now with `prefixes` waiting. The span the
    /// form is probed in starts after the first `before` of them; the ones
    /// in it are part of the form the caller reads. O(prefixes completed).
    fn roleOf(prefixes: []const Prefix, before: u32) Role {
        var role: Role = .{};
        // What the prefixes so far have made of the form.
        var node: enum { form, list, caller, tagged, float } = .form;
        var i = prefixes.len;
        while (i > 0) {
            i -= 1;
            const p = prefixes[i];
            if (i < before) switch (p) {
                .wrap => node = .list,
                .caller => node = .caller,
                .tag => node = .tagged,
                .symbolic => {
                    if (node == .form) role.symbolic = true else role.never = true;
                    node = .float;
                },
                .meta, .target => switch (node) {
                    .form => if (p == .meta) {
                        role.metadata = true;
                    } else {
                        role.target = true;
                    },
                    .list => role.never = role.never or p == .meta,
                    .caller => {},
                    .tagged => role.tagged = true,
                    .float => role.never = true,
                },
                // An opener follows these at once: never before the span.
                .fused, .discard => {},
            };
            if (p == .meta or p == .discard) break;
        }
        return role;
    }

    /// A form ended at depth 0, at `end`: gives it to the prefixes waiting
    /// for one, innermost first, as `Parser` does (`#_` drops its form and
    /// leaves the prefix around it waiting; `^` takes two). True iff none is
    /// left waiting: a top-level form ended, or a top-level `#_` dropped one.
    /// A loop, not recursion: O(prefixes completed), each popped once.
    fn popPrefixes(self: *FormTracker, end: u32) bool {
        while (self.prefixes.pop()) |p| switch (p) {
            // Completed: the prefix is itself the form its parent waits for.
            .wrap, .caller, .tag, .symbolic, .target, .fused => {},
            .meta => {
                // Its slot was just freed: no allocation.
                self.prefixes.appendAssumeCapacity(.target);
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
    /// `lexer.SYMBOL_CHAR`: every atom but a number.
    symbol,
    /// `lexer.NUMBER_CHAR`.
    number,
    /// `parser.numberEnd`: an EDN number past a `'` or `%`.
    run_on,
};

/// What extends the open token `tok` (it runs to the input end); null when
/// the next byte may end or reshape it in a way `grows` does not model —
/// a re-lex of the token then, which happens O(1) times per token.
fn growClass(tag: TokenTag, tok: []const u8) ?Grow {
    return switch (tag) {
        // A lone `+`/`-` turns into a number before a digit.
        .symbol => if (tok.len == 1 and (tok[0] == '+' or tok[0] == '-')) null else .symbol,
        .keyword, .auto_keyword, .kw_nil, .kw_true, .kw_false, .tagged_literal, .namespaced_map => .symbol,
        // Whatever follows a lone `\` belongs to it.
        .character => if (tok.len == 1) null else .symbol,
        .integer => .number,
        // A `#` after `##` is the next token's.
        .float => if (lexer_mod.isSymbolicPrefix(tok)) null else if (tok[0] == '#') .symbol else .number,
        .string, .regex, .lparen, .rparen, .lbracket, .rbracket, .lbrace, .rbrace, .quote, .deref, .meta, .hash_set, .hash_fn, .hash_cond, .hash_cond_splice, .hash_discard, .var_quote, .backtick, .unquote, .splice_unquote, .eof, .err => null,
    };
}

/// True iff every byte of `input[prev..]` extends the token of class `g`
/// that ran to `prev`. A Unicode whitespace character ends it, also one
/// begun before `prev`: until its last byte its bytes are a name's.
/// O(input.len - prev).
fn grows(g: Grow, input: []const u8, prev: u32) bool {
    const class = switch (g) {
        .symbol => lexer_mod.SYMBOL_CHAR,
        .number => lexer_mod.NUMBER_CHAR,
        .run_on => lexer_mod.SYMBOL_CHAR,
    };
    for (input[prev..]) |c| if (lexer_mod.char_class[c] & class == 0 or (g == .run_on and c == '#')) return false;
    for (prev -| 2..input.len) |i| if (lexer_mod.unicodeSpaceAt(input, i) != 0) return false;
    return true;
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
pub fn openComment(input: []const u8, from: u32) ?u32 {
    const line: u32 = if (std.mem.lastIndexOfScalar(u8, input[from..], '\n')) |i| from + @as(u32, @intCast(i)) + 1 else from;
    const semi = std.mem.indexOfScalarPos(u8, input, line, ';') orelse return null;
    return @intCast(semi);
}
