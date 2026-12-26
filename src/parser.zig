const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const lexer_mod = @import("lexer.zig");
const Token = lexer_mod.Token;
const tape_mod = @import("tape.zig");
const unpoisoned = @import("unpoisoned.zig");
const dup_keys = @import("dup_keys.zig");

/// Reader conditional features recognized at read time. Source order within a
/// `#?` form determines first-match precedence; this set just tells us which
/// keywords are "active".
const ACTIVE_FEATURES = std.StaticStringMap(void).initComptime(.{
    .{ "clz", {} },
    .{ "clj", {} },
    .{ "default", {} },
});

/// Whether a feature is active for every caller (`Options.isActive`).
pub fn isActiveFeature(keyword_name: []const u8) bool {
    return ACTIVE_FEATURES.has(keyword_name);
}

/// Largest `%N` a `#(...)` literal may name (clz#583). The reader synthesizes
/// one parameter per index up to N, so N must be bounded before that; 20 is
/// the most fixed parameters a JVM `fn*` compiles. `par_parse` plans to the
/// same bound.
pub const MAX_FN_ARG: u32 = 20;
const FN_ARG_TOO_LARGE = std.fmt.comptimePrint("arg literal exceeds %{d}", .{MAX_FN_ARG});
/// `Diagnostic.msg` of a `#(` inside a `#(` and of a symbol of one that
/// starts with `%` and is no parameter, the JVM reader's wording.
pub const NESTED_FN_LITERAL = "Nested #()s are not allowed";
pub const BAD_FN_ARG = "arg literal must be %, %& or %integer";
/// Most bytes of a synthesized parameter name: `rest__4294967295#`.
pub const FN_ARG_NAME_MAX = "rest__".len + 10 + 1;
/// `Diagnostic.msg` of a number token with no value (`08`, `37r1`).
pub const INVALID_NUMBER = "Invalid number";
/// `Diagnostic.msg` of the other atoms with no value, in the JVM reader's
/// words. The comment names the `Detail` each comes with.
pub const INVALID_TOKEN = "Invalid token"; // lexeme
pub const UNKNOWN_SYMBOLIC_VALUE = "Unknown symbolic value"; // lexeme
pub const UNSUPPORTED_ESCAPE = "Unsupported escape character"; // lexeme: `\q`
pub const INVALID_UNICODE_ESCAPE = "Invalid unicode escape"; // lexeme: `\ug`
pub const UNSUPPORTED_CHARACTER = "Unsupported character"; // lexeme
pub const INVALID_UNICODE_CHARACTER = "Invalid unicode character"; // lexeme
pub const INVALID_CHARACTER_CONSTANT = "Invalid character constant: \\u"; // hex
pub const INVALID_DIGIT = "Invalid digit"; // lexeme: the character
pub const OCTAL_RANGE = "Octal escape sequence must be in range [0, 377].";
pub const OCTAL_LENGTH = "Invalid octal escape sequence length"; // decimal
/// Forms the JVM reader rejects by their shape, in its words.
pub const ODD_MAP = "Map literal must contain an even number of forms";
pub const NS_MAP_NO_MAP = "Namespaced map must specify a map";
pub const NS_MAP_NS = "Namespaced map must specify a valid namespace"; // lexeme
pub const TAG_NOT_SYMBOL = "Reader tag must be a symbol";
pub const NO_DISPATCH = "No dispatch macro for"; // lexeme: the character after `#`
pub const META_FORM = "Metadata must be Symbol,Keyword,String,Vector or Map";
pub const META_FORM_EDN = "Metadata must be Symbol,Keyword,String or Map";
pub const META_TARGET = "Metadata can only be applied to IMetas";
pub const COND_ODD = "read-cond requires an even number of forms.";
pub const COND_FEATURE = "Feature should be a keyword"; // lexeme
/// The features no conditional may name.
pub const COND_RESERVED = [_]struct { name: []const u8, msg: []const u8 }{
    .{ .name = "else", .msg = "Feature name :else is reserved." },
    .{ .name = "none", .msg = "Feature name :none is reserved." },
};
pub const COND_NO_LIST = "read-cond body must be a list";
const NO_EDN_REGEX = "#\" not allowed in EDN";
pub const COND_SPLICE_NO_LIST = "Spliced form list in read-cond-splicing must implement java.util.List";
/// A ratio with a zero denominator: the JVM's `ArithmeticException`.
pub const DIVIDE_BY_ZERO = "Divide by zero";
/// By the number of hex digits a string's `\u` has (1 to 3).
pub const UNICODE_LENGTH = [_][]const u8{
    "Invalid character length: 1, should be: 4",
    "Invalid character length: 2, should be: 4",
    "Invalid character length: 3, should be: 4",
};

/// `Diagnostic.msg` of a form nested past `Options.max_depth`. Callers tell
/// this failure from the others by the slice's identity (`msg.ptr`).
pub const TOO_DEEP = "Nesting too deep";

/// N of a `%N` symbol (`%` followed by decimal digits only), saturated at
/// `MAX_FN_ARG + 1` so that any digit count is safe; null for every other
/// symbol (`%`, `%&`, `%x`, `%+1`). O(name).
pub fn fnArgIndex(name: []const u8) ?u32 {
    if (name.len < 2 or name[0] != '%') return null;
    var n: u32 = 0;
    for (name[1..]) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = @min(n * 10 + (c - '0'), MAX_FN_ARG + 1);
    }
    return n;
}

// Grammar: grammar.edn at the package root is the grammar of record
// (executable EDN, scannerless CFG). clz's Earley oracle
// (test/reader_grammar_oracle_test.zig there) checks this parser against it
// on the corpus and fixtures (clz#456). Read-time rewrites done here
// and not expressible in the grammar: #_ discard, #?/#?@ feature selection,
// #(...) → (fn [%...] (...)), map/#? pairing checks.

const SpannedToken = struct {
    token: Token,
    span: ast.Span,
    /// Tape index of this (already-consumed) token, for `failSpanned`'s `diag.pos`.
    index: u32,
};

pub const ParseError = error{
    UnexpectedToken,
    UnterminatedCollection,
    OutOfMemory,
};

/// Grammar dialect. `.source` (default) accepts full clz/Clojure reader syntax;
/// `.edn` rejects source-only syntax (quote/syntax-quote/unquote/deref/var-quote/
/// fn-literal/regex/auto-keyword) per the EDN spec.
pub const Dialect = enum { source, edn };

/// Whether `#?(...)`/`#?@(...)` reader-conditional forms are read (`.allow`,
/// default), rejected outright (`.reject`), or kept unresolved (`.preserve`):
/// a `.tagged_literal` node whose tag is the symbol `?` or `?@` and whose
/// value is the list of everything between the parentheses.
pub const ReadCond = enum { allow, reject, preserve };

/// What `#=form` is: an error (`.reject`, default), or a `.tagged_literal`
/// node of the tag symbol `=` and the form, for the caller to evaluate
/// (`.pass`).
pub const ReadEval = enum { reject, pass };

pub const Options = struct {
    dialect: Dialect = .source,
    read_cond: ReadCond = .allow,
    read_eval: ReadEval = .reject,
    /// Reader-conditional features active besides the built-in ones, without
    /// the leading `:`. Borrowed for the parser's lifetime.
    features: []const []const u8 = &.{},
    /// AST atom payloads (symbols, keywords, unescape-free strings, regexes,
    /// big numbers) alias the source instead of being copied. Only for a
    /// caller that lowers the AST while the source is alive and keeps no AST
    /// slice afterwards, as clz's `read-string` does; its compiler keeps
    /// names, so it parses with the default.
    borrow_source: bool = false,
    /// Most `parseFormAstOpt` frames that may nest (every recursion passes
    /// through it). A form nested deeper fails with "Nesting too deep".
    /// `MAX_DEPTH` by default; `par_parse` caps chunk parsers lower so they
    /// fit a `WorkPool` worker's stack, and a capped chunk falls back to the
    /// sequential parse.
    max_depth: u32 = MAX_DEPTH,
    /// Where the source starts in the text the caller reads: a `#()` at byte
    /// `n` names its parameters `p1__<fn_id_base + n>#`, so a caller that
    /// parses a text in pieces gets the names of one parse over all of it.
    fn_id_base: u32 = 0,
    /// `#tag form` reads as data, as with Clojure's `tagged-literal` for the
    /// reader fn: two with equal tags and forms are a duplicate key, and one
    /// is no metadata and has none. Off by default, for a caller whose reader
    /// fns decide what a tag reads as, which these checks then leave alone.
    tagged_data: bool = false,

    /// Whether the feature `name`, a keyword without its `:`, is active.
    /// O(`features`).
    pub fn isActive(self: *const Options, name: []const u8) bool {
        if (isActiveFeature(name)) return true;
        for (self.features) |f| if (std.mem.eql(u8, f, name)) return true;
        return false;
    }
};

/// `Options.max_depth` unless the caller sets it (clz#540): input nested
/// deeper is a syntax error instead of a stack overflow. One level is one
/// `parseFormAstOpt` frame: a collection, a prefix (`'x`, `@x`, `#_x`,
/// `#tag x`), a `#?(...)`, each `^m` of a metadata chain, and the innermost
/// atom. So 512 nested empty vectors are read, and 512 around a `1` are not.
///
/// Sized for an 8 MiB main thread in a debug build, whose frames are the
/// largest. Every consumer of a value this deep must fit as well: lowering,
/// printing, `=`, and compiling the form. Measured in clz (2026-10): the data
/// consumers still run at twice this depth; the compiler does for plain
/// forms, but overflows between 1.5x and 2x under `when` or syntax-quote and
/// between 1x and 1.25x under `for`.
pub const MAX_DEPTH: u32 = 512;

/// First parse error encountered, with the offending token's lexeme and 1-based
/// source location. `lexeme` aliases the source buffer, so it is only valid while
/// the source outlives the Parser (true on every synchronous compile path).
pub const Diagnostic = struct {
    err: ParseError,
    lexeme: []const u8,
    line: u32,
    col: u32,
    /// Set by `failMsg` (dialect/read-cond violations) and `failMsgAt`
    /// (lowering failures: duplicate key, bad metadata, tags). Contract: any
    /// message reachable from `parseAllAst` is static (it outlives the parser —
    /// `par_parse` copies the diagnostic out of a parser it then deinits).
    /// Only `failMsgAt`, for a caller's lowering, may pass a parser-allocator-
    /// owned message (valid until the parser's `deinit`).
    msg: ?[]const u8 = null,
    /// What completes `msg` (`writeMessage`).
    detail: Detail = .none,
    /// Tape index of the failing token.
    pos: u32 = 0,
    /// The input ends inside the form that failed, and more of it may
    /// complete the form (`Parser.failedAtEnd`).
    at_end: bool = false,

    /// `msg` with what completes it: `Invalid number: 1x`, `Unsupported
    /// escape character: \q`. The JVM reader's wording but for the messages
    /// docs/features.md lists. Nothing if `msg` is null.
    pub fn writeMessage(self: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(self.msg orelse return);
        switch (self.detail) {
            .none => {},
            .lexeme => try w.print(": {s}", .{self.lexeme}),
            .decimal => |n| try w.print(": {d}", .{n}),
            .hex => |n| try w.print("{x}", .{n}),
        }
    }
};

/// What completes a `Diagnostic.msg`.
pub const Detail = union(enum) {
    /// `msg` is whole.
    none,
    /// `msg`, `: ` and `Diagnostic.lexeme`.
    lexeme,
    /// `msg`, `: ` and the number in decimal.
    decimal: u32,
    /// `msg` and the number in lowercase hex.
    hex: u32,
};

/// Why an atom has no value: the fields of the same names in the
/// `Diagnostic`. `part`, if set, is the diagnostic's lexeme in place of the
/// whole atom (a slice of it). `msg` stays null for what the JVM reads and
/// clz cannot hold (a lone surrogate in a string).
pub const Fault = struct {
    msg: ?[]const u8 = null,
    detail: Detail = .none,
    part: ?[]const u8 = null,
    /// The atom ends inside an escape, which more of it may complete.
    cut: bool = false,
};

/// Whole-source parses this process has started: each `Parser.parseAllAst`,
/// plus each parallel `par_parse.parseAllAstPar` that did not fall back to it.
/// A test/debug hook (clz#565): clz's `CLZ_CACHE_DEBUG` reports how many of
/// these a script run spent on its own source. Lock-free, `.monotonic`: a counter
/// nothing synchronizes on.
pub var whole_parses: std.atomic.Value(u32) = .init(0);

/// Where a parse picks up after a reader that read every token before that
/// point without error (clz's `direct.zig`, which builds values straight from
/// the tape) and could not go on.
/// `Parser.firstErrorAt` looks for the parser's own error there, so a read
/// that fails late does not parse the whole tape again to say so (clz#587).
pub const Resume = union(enum) {
    /// The form starting at token `tok`, entered with `depth` frames open.
    form: struct { tok: u32, depth: u32 },
    /// The `}` closing a map literal that holds an odd number of forms.
    odd_map: u32,
    /// Two keys of one map literal, by their first tokens: `again` is the
    /// first key in source order that reads as a value equal to an earlier
    /// key's, `first` is that key. `depth`: frames open where a key starts.
    /// `ns`: the namespace of the `#:ns{}` map they are keys of.
    repeat: struct { first: u32, again: u32, depth: u32, ns: ?[]const u8 = null },
};

pub const Parser = struct {
    /// Stage-1 product. Owned iff `owns_tape`; see `init` / `initFromTape`.
    tape: tape_mod.Tape,
    owns_tape: bool,
    /// Tape index of `current`.
    pos: u32,
    /// Advanced only by `bump`, which consumes tokens in tape order.
    line_cursor: tape_mod.LineCursor,
    /// The tree's allocator: nodes, side tables and owned atoms, all of which
    /// outlive the parse in the returned `ast.Ast`.
    allocator: Allocator,
    /// Transient parse state freed by `deinit` (`child_stack`); see ADR 0002.
    scratch: Allocator,
    /// Tag of the token at `pos`. Its lexeme and span are materialized only
    /// when `bump` consumes it (or `fail` reports it).
    current: struct { tag: lexer_mod.TokenTag },
    tree: ast.Ast,
    child_stack: std.ArrayListUnmanaged(ast.NodeId),
    /// True while the body of a `#(` is parsed: a `#(` there is an error.
    in_fn_literal: bool = false,
    /// The parameters that body has named so far (`isFnArg`): the largest
    /// `%N`, and whether `%&` is one.
    fn_max: u32 = 0,
    fn_rest: bool = false,
    /// A `#(` or a `%…` symbol was read, which are errors or not by whether
    /// they stand in a `#()` (`firstErrorAt`).
    fn_dependent: bool = false,
    /// Set by the first `fail()` call. Deepest failing frame wins because outer
    /// frames only propagate via `try`; they never call `fail()` themselves.
    diag: ?Diagnostic = null,
    opts: Options,
    /// `parseFormAstOpt` frames currently on the stack (see `Options.max_depth`).
    depth: u32 = 0,
    /// Where `parseReaderCondSplice` puts the one node it answers under
    /// `ReadCond.preserve`; valid until its next call.
    preserved: [1]ast.NodeId = undefined,
    /// Hashes of the sets and maps of `tree` compared as keys, in `scratch`.
    key_hashes: dup_keys.Memo = .empty,

    /// Build the token tape (stage 1) in `allocator` and position on its first
    /// token. The parser owns the tape; `deinit` frees it. One allocator for
    /// the tree and the scratch: for callers whose allocator dies with the
    /// parse (an arena freed right after).
    pub fn init(allocator: Allocator, source: []const u8, opts: Options) tape_mod.BuildError!Parser {
        var t = try tape_mod.Tape.build(allocator, source);
        errdefer t.deinit(allocator);
        var p = try initFromTape(allocator, allocator, t, opts);
        p.owns_tape = true;
        return p;
    }

    /// Parse over a caller-built tape (the stage boundary). Borrows `t`: the
    /// caller keeps it alive for the parser's lifetime and frees it. Reserves
    /// one AST node and child id (in `allocator`) and stack slot (in
    /// `scratch`) per token, so parsing never grows them (every node but a
    /// few `#()` synthetics consumes a token). The reservations are
    /// unpoisoned: in safe builds the memset cost more than the parse fills
    /// (clz#489).
    pub fn initFromTape(allocator: Allocator, scratch: Allocator, t: tape_mod.Tape, opts: Options) Allocator.Error!Parser {
        return initAt(allocator, scratch, t, opts, 0, .{}, t.len());
    }

    /// A parser positioned at tape index `lo` with its line cursor seeded
    /// there, reserving exactly `cap` nodes / child ids / stack slots, all in
    /// `allocator`. Pair with `parseRangeAst(hi)`.
    pub fn initRange(allocator: Allocator, t: tape_mod.Tape, opts: Options, lo: u32, cap: u32) Allocator.Error!Parser {
        return initAt(allocator, allocator, t, opts, lo, tape_mod.LineCursor.at(t.newlines, t.starts[lo]), cap);
    }

    fn initAt(allocator: Allocator, scratch: Allocator, t: tape_mod.Tape, opts: Options, lo: u32, cursor: tape_mod.LineCursor, cap: u32) Allocator.Error!Parser {
        var p: Parser = .{
            .tape = t,
            .owns_tape = false,
            .pos = lo,
            .line_cursor = cursor,
            .allocator = allocator,
            .scratch = scratch,
            .current = undefined,
            .tree = ast.Ast.init(allocator),
            .child_stack = .empty,
            .opts = opts,
        };
        errdefer p.deinit();
        try unpoisoned.reserve(allocator, ast.Node, &p.tree.nodes, cap);
        try unpoisoned.reserve(allocator, ast.NodeId, &p.tree.child_ids, cap);
        try unpoisoned.reserve(scratch, ast.NodeId, &p.child_stack, cap);
        p.load();
        return p;
    }

    /// Top-level forms from `pos` up to tape index `hi`, which must be a
    /// top-level boundary: a form running past `hi` is `error.UnexpectedToken`
    /// (the caller falls back to a sequential parse).
    pub fn parseRangeAst(self: *Parser, hi: u32) ParseError!ast.Ast {
        while (self.pos < hi) {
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
        if (self.pos != hi) return error.UnexpectedToken;
        const result = self.tree;
        self.tree = ast.Ast.init(self.allocator);
        self.key_hashes.clearRetainingCapacity();
        return result;
    }

    /// Test oracle for the chunker: tape index at the start of every
    /// top-level loop iteration of `parseAllAst` (the legal split points),
    /// plus the final eof index.
    pub fn topLevelBoundaries(self: *Parser, out: *std.ArrayListUnmanaged(u32)) ParseError!void {
        while (self.current.tag != .eof) {
            out.append(self.allocator, self.pos) catch return error.OutOfMemory;
            if (self.current.tag == .hash_cond_splice) {
                _ = try self.parseReaderCondSplice();
                continue;
            }
            _ = try self.parseFormAstOpt();
        }
        out.append(self.allocator, self.pos) catch return error.OutOfMemory;
    }

    fn load(self: *Parser) void {
        self.current = .{ .tag = self.tape.tags[self.pos] };
    }

    /// Looks for the error a parse of the whole tape reports first, given
    /// that it reports none before `at`: true with `diag` set as that parse
    /// sets it. False when the parser finds nothing wrong there (the reader
    /// that stopped saw what only lowering rejects, or reads less than the
    /// parser does), or cannot tell without the forms around `at`: a `#?@`
    /// belongs to one, and `#(` and `%x` are errors inside a `#()` alone.
    /// The whole tape is then parsed, by another parser.
    /// Call on a parser of the whole tape that has parsed nothing. O(the
    /// form at `at`); O(1) for `.odd_map`, O(the two keys) for `.repeat`.
    pub fn firstErrorAt(self: *Parser, at: Resume) Allocator.Error!bool {
        self.resumeAt(at) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnexpectedToken, error.UnterminatedCollection => {
                if (!self.fn_dependent) return true;
                self.diag = null;
            },
        };
        return false;
    }

    fn resumeAt(self: *Parser, at: Resume) ParseError!void {
        switch (at) {
            .form => |f| {
                self.seek(f.tok, f.depth);
                if (self.current.tag == .hash_cond_splice and self.opts.read_cond == .allow and self.opts.dialect == .source) return;
                _ = try self.parseFormAstOpt();
            },
            .odd_map => |close| {
                self.seek(close, 0);
                return self.failOddMap(self.bump());
            },
            // `parseMapAst`'s check over these two keys alone. A form the
            // check finds repeated reads as an equal value, so no key before
            // `again` repeats a form: if `again` does, it is the first, the
            // one that check reports over all the keys. If it does not, the
            // keys after it are unknown.
            .repeat => |r| {
                var keys: [2]ast.NodeId = undefined;
                for (&keys, [_]u32{ r.first, r.again }) |*key, tok| {
                    self.seek(tok, r.depth);
                    // A key the other reader read is one form, without an
                    // error. If it is not, nothing is known here.
                    const form: ?ast.NodeId = self.parseFormAstOpt() catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.UnexpectedToken, error.UnterminatedCollection => null,
                    };
                    key.* = form orelse {
                        self.diag = null;
                        return;
                    };
                }
                try self.rejectDuplicateKey(&keys, 1, r.ns);
            },
        }
    }

    /// Moves to token `tok`, as if the tokens before it had been consumed
    /// inside `depth` open frames.
    fn seek(self: *Parser, tok: u32, depth: u32) void {
        self.pos = tok;
        self.load();
        self.depth = depth;
        self.line_cursor = tape_mod.LineCursor.at(self.tape.newlines, self.tape.starts[tok]);
    }

    /// Record a parse diagnostic for the current token and return the error.
    /// First call wins, so the innermost failing frame is reported.
    fn fail(self: *Parser, err: ParseError) ParseError {
        if (self.diag == null) {
            // A copy: `pos` is at or past every offset the cursor has seen,
            // and `bump` must still find the real cursor where it left it.
            var cur = self.line_cursor;
            const at = cur.lineCol(self.tape.newlines, self.tape.starts[self.pos]);
            const tag = self.current.tag;
            self.diag = .{
                .err = err,
                .lexeme = self.tape.lexeme(self.pos),
                .line = at.line,
                .col = at.col,
                .pos = self.pos,
                .at_end = tag == .eof or (tag == .err and self.tape.ends[self.pos] == self.tape.source.len),
            };
        }
        return err;
    }

    /// Like `fail`, but sets `diag.msg` to a fixed diagnostic string (dialect /
    /// read-cond violations). `msg` must be a static string: `failMsg` is
    /// reachable from `parseAllAst`, whose diagnostic outlives the parser
    /// (see `Diagnostic.msg`).
    fn failMsg(self: *Parser, msg: []const u8) ParseError {
        const first = self.diag == null;
        const err = self.fail(error.UnexpectedToken);
        if (first) {
            self.diag.?.msg = msg;
            self.diag.?.at_end = false;
        }
        return err;
    }

    /// `failMsg`, where the current token is the wrong one; at the end of
    /// the input nothing is wrong yet, only missing, and no message says so.
    fn failUnlessEof(self: *Parser, msg: []const u8) ParseError {
        return if (self.current.tag == .eof) self.fail(error.UnexpectedToken) else self.failMsg(msg);
    }

    /// The failure at an `.err` token: an open string, regex or character, or
    /// a `#` that dispatches on nothing. A string left open after an escape
    /// that no more of it completes fails as the closed string does, and so
    /// does an open regex in EDN.
    fn failErrToken(self: *Parser) ParseError {
        const start = self.tape.starts[self.pos];
        if (self.opts.dialect == .edn and std.mem.startsWith(u8, self.tape.source[start..], "#\"")) return self.failMsg(NO_EDN_REGEX);
        if (self.tape.source[start] == '"') {
            var fault: Fault = .{};
            if (unescapeFault(self.opts.dialect, self.scratch, self.tape.source[start + 1 .. self.tape.ends[self.pos]], &fault)) |text| {
                self.scratch.free(text);
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadEscape => if (!fault.cut) return self.failAtom(self.bump(), fault),
            }
        }
        return self.fail(error.UnexpectedToken);
    }

    /// Like `failMsg`, but at a source `span` (a lowering failure found after
    /// the form was parsed, e.g. a duplicate key). First failure wins.
    pub fn failMsgAt(self: *Parser, span: ast.Span, msg: []const u8) ParseError {
        if (self.diag == null) {
            // Tape index of the token starting the span.
            const pos = std.sort.lowerBound(u32, self.tape.starts, span.start, orderU32);
            self.diag = .{
                .err = error.UnexpectedToken,
                .lexeme = self.tape.source[span.start..span.end],
                .line = span.start_line,
                .col = span.start_col,
                .msg = msg,
                .pos = @intCast(pos),
            };
        }
        return error.UnexpectedToken;
    }

    /// `failMsgAt` for a message that names the source text at `span`
    /// (`Detail.lexeme`).
    fn failNaming(self: *Parser, span: ast.Span, msg: []const u8) ParseError {
        const first = self.diag == null;
        const err = self.failMsgAt(span, msg);
        if (first) self.diag.?.detail = .lexeme;
        return err;
    }

    /// The failure of the consumed atom `tok` that `fault` describes.
    fn failAtom(self: *Parser, tok: SpannedToken, fault: Fault) ParseError {
        const first = self.diag == null;
        const err = self.failSpanned(error.UnexpectedToken, tok);
        if (first) {
            const d = &self.diag.?;
            // All of the atom: a keyword token's lexeme has no `:`.
            d.lexeme = fault.part orelse self.tape.source[tok.span.start..tok.span.end];
            d.msg = fault.msg;
            d.detail = fault.detail;
        }
        return err;
    }

    fn orderU32(a: u32, b: u32) std.math.Order {
        return std.math.order(a, b);
    }

    /// Like `fail`, but for an already-consumed token whose span is held in `tok`
    /// (`current` has moved past it).
    fn failSpanned(self: *Parser, err: ParseError, tok: SpannedToken) ParseError {
        if (self.diag == null) {
            self.diag = .{
                .err = err,
                .lexeme = tok.token.lexeme,
                .line = tok.span.start_line,
                .col = tok.span.start_col,
                .pos = tok.index,
            };
        }
        return err;
    }

    /// Releases parser-owned AST and scratch storage. A tree handed out by
    /// `parseAllAst`/`parseRangeAst` is the caller's and outlives `deinit`.
    /// The parser must not parse after `deinit`.
    pub fn deinit(self: *Parser) void {
        if (self.owns_tape) {
            self.tape.deinit(self.allocator);
            self.owns_tape = false;
        }
        self.tree.deinit();
        self.key_hashes.deinit(self.scratch);
        self.key_hashes = .empty;
        unpoisoned.deinitList(self.scratch, ast.NodeId, &self.child_stack);
        self.tree = ast.Ast.init(self.allocator);
    }

    inline fn bump(self: *Parser) SpannedToken {
        const i = self.pos;
        // The tape ends in exactly one `.eof`; stay on it, as the lexer did.
        if (self.current.tag != .eof) self.pos += 1;
        self.load();
        return .{
            .token = .{ .tag = self.tape.tags[i], .lexeme = self.tape.lexeme(i) },
            .span = self.tape.span(i, &self.line_cursor),
            .index = i,
        };
    }

    /// True iff the last failed parse failed at the end of the input, or at a
    /// token open there (a string, a regex, a lone `#`), and more input may
    /// complete the form: it was truncated rather than malformed. Valid only
    /// after a `ParseError`.
    pub fn failedAtEnd(self: *const Parser) bool {
        return if (self.diag) |d| d.at_end else false;
    }

    /// Byte end of the last token consumed by `bump` (0 if none consumed yet).
    /// `pos` indexes the next *unconsumed* token, so the last consumed one is
    /// at `pos - 1`.
    pub fn consumedEnd(self: *const Parser) u32 {
        return if (self.pos == 0) 0 else self.tape.ends[self.pos - 1];
    }

    /// Parse all top-level forms until EOF. Returns a source AST.
    pub fn parseAllAst(self: *Parser) ParseError!ast.Ast {
        _ = whole_parses.fetchAdd(1, .monotonic);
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
        self.key_hashes.clearRetainingCapacity();
        return result;
    }

    /// Parse a single form. Returns null iff the input was a reader-conditional
    /// form (`#?(...)`) whose branches did not match any active feature —
    /// meaning the form is read, but contributes nothing to the stream.
    ///
    /// Callers that require a concrete form (wrapper reads after ' ~ ~@ ^,
    /// map values, etc.) should call `parseFormAst` instead.
    pub fn parseFormAstOpt(self: *Parser) ParseError!?ast.NodeId {
        if (self.depth >= self.opts.max_depth) return self.failMsg(TOO_DEEP);
        self.depth += 1;
        defer self.depth -= 1;
        if (self.opts.dialect == .edn) switch (self.current.tag) {
            .quote => return self.failMsg("' not allowed in EDN"),
            .backtick => return self.failMsg("` not allowed in EDN"),
            .unquote => return self.failMsg("~ not allowed in EDN"),
            .splice_unquote => return self.failMsg("~@ not allowed in EDN"),
            .deref => return self.failMsg("@ not allowed in EDN"),
            .var_quote => return self.failMsg("#' not allowed in EDN"),
            .hash_fn => return self.failMsg("#( not allowed in EDN"),
            .regex => return self.failMsg(NO_EDN_REGEX),
            .auto_keyword => return self.failMsg("Invalid token: ::"),
            .namespaced_map => if (std.mem.startsWith(u8, self.tape.lexeme(self.pos), "#::")) return self.failMsg("Invalid token: ::"),
            else => {},
        };
        return switch (self.current.tag) {
            .integer => @as(?ast.NodeId, try self.parseIntegerAst()),
            .float => @as(?ast.NodeId, try self.parseFloatAst()),
            .character => @as(?ast.NodeId, try self.parseCharacterAst()),
            .string => @as(?ast.NodeId, try self.parseStringAst()),
            .regex => @as(?ast.NodeId, try self.parseRegexAst()),
            .symbol => @as(?ast.NodeId, try self.parseSymbolAst()),
            .keyword => @as(?ast.NodeId, try self.parseKeywordAst()),
            .auto_keyword => @as(?ast.NodeId, try self.parseKeywordAst()),
            .kw_nil => @as(?ast.NodeId, try self.parseNilAst()),
            .kw_true => @as(?ast.NodeId, try self.parseBooleanAst(true)),
            .kw_false => @as(?ast.NodeId, try self.parseBooleanAst(false)),
            .lparen => @as(?ast.NodeId, try self.parseListAst()),
            .lbracket => @as(?ast.NodeId, try self.parseVectorAst()),
            .lbrace => @as(?ast.NodeId, try self.parseMapAst(null)),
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
            .hash_cond_splice => if (self.opts.read_cond == .reject or self.opts.dialect == .edn)
                self.failMsg("Conditional read not allowed")
            else if (self.opts.read_cond == .preserve)
                @as(?ast.NodeId, try self.parsePreservedCond("?@"))
            else
                self.fail(error.UnexpectedToken),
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
            .err => self.failErrToken(),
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

    /// The body of a `#?(...)` or `#?@(...)`, as the JVM's
    /// `readCondDelimited` reads it: features, each with a form that is
    /// dropped, up to the first active one; the form of that one, which is
    /// the answer; then forms that are read and dropped, no features among
    /// them. `#_` and conditionals that yield nothing are skipped wherever
    /// a feature or a form is expected. Null if no feature is active.
    /// Precondition: the opening '(' has been consumed.
    fn parseReaderCondBody(self: *Parser) ParseError!?ast.NodeId {
        const winner = while (try self.nextInCond()) |feature| {
            const active = try self.featureActive(feature);
            const form = try self.nextInCond() orelse {
                if (active) return self.failMsg(COND_ODD);
                break null;
            };
            if (active) break form;
        } else null;
        while (try self.nextInCond()) |_| {}
        _ = self.bump(); // consume ')'
        return winner;
    }

    /// The next form of a conditional's body; null at its `)`.
    fn nextInCond(self: *Parser) ParseError!?ast.NodeId {
        while (self.current.tag != .rparen) {
            // Checked before a level is taken: the `)` still to come needs none.
            if (self.current.tag == .eof) return self.fail(error.UnexpectedToken);
            if (try self.parseFormAstOpt()) |id| return id;
        }
        return null;
    }

    /// Whether `feature`, a form read where a feature is expected, is an
    /// active one. A qualified keyword is active only if `Options.features`
    /// has it, and a `::k` never: what it stands for is the caller's to say.
    fn featureActive(self: *Parser, feature: ast.NodeId) ParseError!bool {
        const n = self.tree.node(feature);
        switch (n.tag) {
            .keyword => {},
            .auto_keyword => return false,
            else => return self.failNaming(n.span, COND_FEATURE),
        }
        const name = self.tree.keywordValue(feature);
        for (COND_RESERVED) |reserved| if (std.mem.eql(u8, name, reserved.name)) return self.failMsgAt(n.span, reserved.msg);
        return self.opts.isActive(name);
    }

    /// `#?(...)` or `#?@(...)` kept as written (`ReadCond.preserve`): a
    /// `.tagged_literal` of the symbol `tag` and the list of the forms inside.
    /// Precondition: the current token is the `#?` / `#?@`.
    fn parsePreservedCond(self: *Parser, tag: []const u8) ParseError!ast.NodeId {
        const tok = self.bump();
        const tag_node = self.tree.appendSymbol(try self.atom(tag), tok.span) catch return error.OutOfMemory;
        if (self.current.tag != .lparen) return self.failUnlessEof(COND_NO_LIST);
        const body = try self.parseListAst();
        const children = [_]ast.NodeId{ tag_node, body };
        return self.tree.appendChildren(.tagged_literal, &children, self.spanFromTokenToNode(tok.span, body)) catch return error.OutOfMemory;
    }

    /// Read `#?@(:kw coll ...)`. Returns the winning branch's child NodeIds
    /// (slice view into parser's AST child_ids table — do not hold across
    /// further parse calls that mutate the tree). Empty slice if no branch
    /// matched. Winning branch MUST be a list or vector. Under
    /// `ReadCond.preserve` it is the one preserved node instead.
    pub fn parseReaderCondSplice(self: *Parser) ParseError![]const ast.NodeId {
        if (self.opts.read_cond == .reject or self.opts.dialect == .edn) return self.failMsg("Conditional read not allowed");
        if (self.opts.read_cond == .preserve) {
            self.preserved[0] = try self.parsePreservedCond("?@");
            return &self.preserved;
        }
        _ = self.bump(); // consume .hash_cond_splice
        if (self.current.tag != .lparen) return self.failUnlessEof(COND_NO_LIST);
        _ = self.bump(); // consume '('
        const winner = try self.parseReaderCondBody();
        if (winner) |id| {
            const list = dup_keys.target(&self.tree, id);
            switch (self.tree.node(list).tag) {
                .list, .vector => return self.tree.children(list),
                else => return self.failMsgAt(self.tree.node(id).span, COND_SPLICE_NO_LIST),
            }
        }
        return &[_]ast.NodeId{};
    }

    /// Read `#?(:kw form ...)`. Returns the winning form's NodeId or null.
    fn parseReaderCond(self: *Parser) ParseError!?ast.NodeId {
        if (self.opts.read_cond == .reject or self.opts.dialect == .edn) return self.failMsg("Conditional read not allowed");
        if (self.opts.read_cond == .preserve) return try self.parsePreservedCond("?");
        _ = self.bump(); // consume .hash_cond
        if (self.current.tag != .lparen) return self.failUnlessEof(COND_NO_LIST);
        _ = self.bump(); // consume '('
        return self.parseReaderCondBody();
    }

    /// Append the next form (or spliced forms) to `child_stack`. Handles
    /// `#?@` splice inline; skips non-matching `#?` forms silently.
    fn appendFormOrSpliceToStack(self: *Parser) ParseError!void {
        if (self.current.tag == .hash_cond_splice) {
            const spliced = try self.parseReaderCondSplice();
            for (spliced) |c| self.child_stack.append(self.scratch, c) catch return error.OutOfMemory;
        } else if (try self.parseFormAstOpt()) |form| {
            self.child_stack.append(self.scratch, form) catch return error.OutOfMemory;
        }
    }

    fn parseIntegerAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        try self.rejectRunOn(tok);
        const id = switch (decodeInteger(tok.token.lexeme)) {
            .integer => |v| self.tree.appendInteger(v, tok.span),
            .big_int => |raw| self.tree.appendBigInt(try self.atom(raw), tok.span),
            .big_int_mag => |m| self.tree.appendBigInt(try self.owned(m.format(self.allocator) catch return error.OutOfMemory), tok.span),
            .ratio => |r| self.tree.appendRatio(r, tok.span),
            .invalid => return self.failAtom(tok, invalidInteger(tok.token.lexeme)),
        };
        return id catch return error.OutOfMemory;
    }

    fn parseFloatAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        if (lexer_mod.isSymbolicPrefix(tok.token.lexeme)) return self.parseSymbolicValue(tok);
        try self.rejectRunOn(tok);
        const id = switch (decodeFloat(tok.token.lexeme)) {
            .float => |v| self.tree.appendFloat(v, tok.span),
            .big_decimal => |raw| self.tree.appendBigDecimal(try self.atom(raw), tok.span),
            .invalid => return self.failAtom(tok, invalidFloat(tok.token.lexeme)),
        };
        return id catch return error.OutOfMemory;
    }

    /// Fails at a number that EDN reads on past the token (`numberEnd`).
    fn rejectRunOn(self: *Parser, tok: SpannedToken) ParseError!void {
        const src = self.tape.source;
        const end = numberEnd(self.opts.dialect, src, tok.span.start, tok.span.end);
        if (end == tok.span.end) return;
        return self.failAtom(tok, .{ .msg = INVALID_NUMBER, .detail = .lexeme, .part = src[tok.span.start..end] });
    }

    /// What `##` before `form` stands for, if `form` is one of its names;
    /// metadata on the name does not count. O(1) and that metadata.
    pub fn symbolicForm(self: *const Parser, form: ast.NodeId) ?f64 {
        const name = dup_keys.target(&self.tree, form);
        return if (self.tree.node(name).tag == .symbol) symbolicValue(self.tree.symbolName(name)) else null;
    }

    /// The rest of a `##` that stands before its form: `## Inf`, or with
    /// comments and discards between them, as the JVM reads any `##`.
    fn parseSymbolicValue(self: *Parser, tok: SpannedToken) ParseError!ast.NodeId {
        const form = try self.parseFormAst();
        const span = self.spanFromTokenToNode(tok.span, form);
        const value = self.symbolicForm(form) orelse {
            const is_name = self.tree.node(dup_keys.target(&self.tree, form)).tag == .symbol;
            return self.failNaming(span, if (is_name) UNKNOWN_SYMBOLIC_VALUE else INVALID_TOKEN);
        };
        return self.tree.appendFloat(value, span) catch return error.OutOfMemory;
    }

    fn parseCharacterAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        var fault: Fault = .{};
        const ch = characterOf(tok.token.lexeme, &fault) orelse return self.failAtom(tok, fault);
        return self.tree.appendCharacter(ch, tok.span) catch return error.OutOfMemory;
    }

    fn parseStringAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        // Strip quotes and unescape once into the AST string side table.
        const raw = stringBody(tok.token.lexeme);
        var fault: Fault = .{};
        const value = if (std.mem.indexOfScalar(u8, raw, '\\') == null)
            try self.atom(raw)
        else
            try self.owned(unescapeFault(self.opts.dialect, self.allocator, raw, &fault) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadEscape => return self.failAtom(tok, fault),
            });
        return self.tree.appendString(value, tok.span) catch return error.OutOfMemory;
    }

    fn parseRegexAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        // Regex literal content is RAW: backslashes (\d, \(, \r?\n) are part of the
        // pattern, not string escapes. Keep the source verbatim — no unescape.
        const pattern = try self.atom(stringBody(tok.token.lexeme));
        return self.tree.appendRegex(pattern, tok.span) catch return error.OutOfMemory;
    }

    fn parseSymbolAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        if (!try self.isFnArg(tok, tok.token.lexeme) and !isValidIn(self.opts.dialect, tok.token.lexeme)) return self.failAtom(tok, .{ .msg = INVALID_TOKEN, .detail = .lexeme });
        const name = try self.atom(tok.token.lexeme);
        return self.tree.appendSymbol(name, tok.span) catch return error.OutOfMemory;
    }

    fn parseKeywordAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        if (!isValidToken(self.tape.source[tok.span.start..tok.span.end])) return self.failAtom(tok, .{ .msg = INVALID_TOKEN, .detail = .lexeme });
        const name = try self.atom(tok.token.lexeme);
        return switch (tok.token.tag) {
            .keyword => self.tree.appendKeyword(name, tok.span),
            .auto_keyword => self.tree.appendAutoKeyword(name, tok.span),
            else => unreachable,
        } catch return error.OutOfMemory;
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
                const new_head = self.tree.appendSymbol("clz/sentinel", self.tree.node(head).span) catch return error.OutOfMemory;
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

    /// `ns`: the namespace of a `#:ns{}` map, for its duplicate check.
    fn parseMapAst(self: *Parser, ns: ?[]const u8) ParseError!ast.NodeId {
        const open = self.bump(); // consume '{'
        const child_start = self.child_stack.items.len;
        errdefer self.child_stack.shrinkRetainingCapacity(child_start);
        // Collect a flat form list, same as parseSetAst: appendFormOrSpliceToStack
        // pushes zero items for a #_ discard or non-matching #? (whether the
        // discard is a single form or a chained #_#_ that itself swallows two
        // forms), and zero-or-more items for a #?@ splice. Reading key/value as
        // two separate calls here previously mis-paired chained #_#_ discards,
        // which clj-kondo's config.clj uses to drop a whole key+value pair.
        while (self.current.tag != .rbrace) {
            if (self.current.tag == .eof) return self.fail(error.UnterminatedCollection);
            try self.appendFormOrSpliceToStack();
        }
        const close = self.bump(); // consume '}'
        const count = self.child_stack.items.len - child_start;
        if (count % 2 != 0) return self.failOddMap(close);
        try self.rejectDuplicateKey(self.child_stack.items[child_start..], 2, ns);
        const id = self.tree.appendChildren(.map, self.child_stack.items[child_start..], spanBetween(open.span, close.span)) catch return error.OutOfMemory;
        self.child_stack.shrinkRetainingCapacity(child_start);
        return id;
    }

    /// A map literal with an odd number of forms fails at its `close` brace.
    fn failOddMap(self: *Parser, close: SpannedToken) ParseError {
        const first = self.diag == null;
        const err = self.failSpanned(error.UnexpectedToken, close);
        if (first) self.diag.?.msg = ODD_MAP;
        return err;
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
        try self.rejectDuplicateKey(self.child_stack.items[child_start..], 1, null);
        const id = self.tree.appendChildren(.set, self.child_stack.items[child_start..], spanBetween(open.span, close.span)) catch return error.OutOfMemory;
        self.child_stack.shrinkRetainingCapacity(child_start);
        return id;
    }

    /// Fails at the first key of a `{}` / `#{}` literal that repeats an
    /// earlier one (`dup_keys`); every `stride`-th of `items` is a key.
    fn rejectDuplicateKey(self: *Parser, items: []const ast.NodeId, stride: usize, ns: ?[]const u8) ParseError!void {
        const opts: dup_keys.Options = .{ .tagged_data = self.opts.tagged_data, .fn_args = self.in_fn_literal };
        const dup = (dup_keys.firstDuplicate(&self.tree, items, stride, ns, opts, &self.key_hashes, self.scratch) catch return error.OutOfMemory) orelse return;
        return self.failNaming(self.tree.node(dup).span, dup_keys.MESSAGE);
    }

    fn parseWrapperAst(self: *Parser, tag: ast.NodeTag) ParseError!ast.NodeId {
        const tok = self.bump();
        const child = try self.parseFormAst();
        const children = [_]ast.NodeId{child};
        return self.tree.appendChildren(tag, &children, self.spanFromTokenToNode(tok.span, child)) catch return error.OutOfMemory;
    }

    fn parseTaggedLiteralAst(self: *Parser) ParseError!ast.NodeId {
        // `#=` is the JVM's read-eval dispatch; the lexer reads it as a tag.
        const eval = lexer_mod.isReadEval(self.tape.lexeme(self.pos));
        if (eval and (self.opts.read_eval == .reject or self.opts.dialect == .edn)) return self.failMsg("#= not supported");
        const tok = self.bump(); // consume `#<tag>` (lexeme includes leading '#')
        const tag_name = tok.token.lexeme[1..]; // strip '#'
        if (!eval) try self.checkTag(tok, tag_name);
        const tag_node = self.tree.appendSymbol(try self.atom(tag_name), tok.span) catch return error.OutOfMemory;
        // Require a following form; a dangling `#foo` at EOF/terminator fails
        // cleanly via parseFormAst.
        const value = try self.parseFormAst();
        const children = [_]ast.NodeId{ tag_node, value };
        return self.tree.appendChildren(.tagged_literal, &children, self.spanFromTokenToNode(tok.span, value)) catch return error.OutOfMemory;
    }

    /// Fails if `tag_name`, the text of `tok` after its `#`, is no tag.
    fn checkTag(self: *Parser, tok: SpannedToken, tag_name: []const u8) ParseError!void {
        // Never tags: `#!` starts a comment on the JVM and `#<` is what it
        // prints for an object that has no reader syntax.
        const reserved = switch (self.opts.dialect) {
            .source => tag_name[0] == '!' or tag_name[0] == '<',
            .edn => tag_name[0] < 0x80 and !std.ascii.isAlphabetic(tag_name[0]),
        };
        if (reserved) return self.failAtom(tok, .{ .msg = NO_DISPATCH, .detail = .lexeme, .part = tag_name[0..1] });
        if (readsAsAtom(tag_name)) return self.failAtom(tok, .{ .msg = TAG_NOT_SYMBOL });
        if (try self.isFnArg(tok, tag_name)) return;
        if (!isValidIn(self.opts.dialect, tag_name)) return self.failAtom(tok, .{ .msg = INVALID_TOKEN, .detail = .lexeme, .part = tag_name });
    }

    fn parseNamespacedMapAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump(); // consume `#:...` (lexeme includes leading '#')
        const spec = tok.token.lexeme[1..]; // strip '#'; keeps leading ':' (":ns" / "::" / "::alias")
        const spec_node = self.tree.appendSymbol(try self.atom(spec), tok.span) catch return error.OutOfMemory;
        // A map literal must follow. Resolving the namespace and qualifying the
        // keys is the caller's.
        if (self.current.tag != .lbrace) return self.failUnlessEof(NS_MAP_NO_MAP);
        if (invalidMapNs(spec)) |name| return self.failAtom(tok, .{ .msg = NS_MAP_NS, .detail = .lexeme, .part = name });
        const map_node = try self.parseMapAst(dup_keys.specNs(spec));
        const children = [_]ast.NodeId{ spec_node, map_node };
        return self.tree.appendChildren(.namespaced_map, &children, self.spanFromTokenToNode(tok.span, map_node)) catch return error.OutOfMemory;
    }

    fn parseMetaAst(self: *Parser) ParseError!ast.NodeId {
        const tok = self.bump();
        const metadata = try self.parseFormAst();
        if (!self.isMetaForm(metadata)) return self.failMsgAt(self.tree.node(metadata).span, if (self.opts.dialect == .edn) META_FORM_EDN else META_FORM);
        const target = try self.parseFormAst();
        if (!self.takesMeta(target)) return self.failMsgAt(self.tree.node(target).span, META_TARGET);
        const children = [_]ast.NodeId{ metadata, target };
        return self.tree.appendChildren(.meta, &children, self.spanFromTokenToNode(tok.span, target)) catch return error.OutOfMemory;
    }

    /// Whether `^id x` can be: `id` reads as a symbol, keyword, string, map or
    /// (not in EDN) vector, or as what only the caller knows.
    pub fn isMetaForm(self: *const Parser, id: ast.NodeId) bool {
        return switch (self.tree.node(dup_keys.target(&self.tree, id)).tag) {
            .symbol, .keyword, .auto_keyword, .string, .map, .namespaced_map => true,
            .vector => self.opts.dialect != .edn,
            .tagged_literal => self.callerReads(dup_keys.target(&self.tree, id)),
            .syntax_quote => true,
            .nil, .boolean, .integer, .float, .character, .ratio, .big_int, .big_decimal, .regex, .list, .set, .quote, .unquote, .unquote_splicing, .deref, .var_quote => false,
            .meta => unreachable, // `target`
        };
    }

    /// Whether `id` reads as a value that can have metadata (a symbol or
    /// collection), or as what only the caller knows.
    pub fn takesMeta(self: *const Parser, id: ast.NodeId) bool {
        return switch (self.tree.node(id).tag) {
            // Checked when its own `^` was.
            .meta => true,
            .symbol, .list, .vector, .map, .set, .namespaced_map, .quote, .unquote, .unquote_splicing, .deref, .var_quote => true,
            .tagged_literal => self.callerReads(id),
            .syntax_quote => true,
            .nil, .boolean, .integer, .float, .character, .string, .ratio, .big_int, .big_decimal, .regex, .keyword, .auto_keyword => false,
        };
    }

    /// Whether only the caller knows what the tagged literal `id` reads as:
    /// it applies a reader function, or evaluates a `#=form`.
    fn callerReads(self: *const Parser, id: ast.NodeId) bool {
        return !self.opts.tagged_data or std.mem.eql(u8, self.tree.symbolName(self.tree.children(id)[0]), "=");
    }

    /// `#(f % %2 %&)` as the JVM reader hands it on:
    /// `(fn* [p1__N# p2__N# & rest__N#] (f p1__N# p2__N# rest__N#))`. `%` and
    /// `%1` are one parameter. N is the byte offset of the literal's `#`, so
    /// no two literals of a source share a name and a parse is repeatable;
    /// the JVM draws N from a process-wide counter.
    fn parseFnLiteralAst(self: *Parser) ParseError!ast.NodeId {
        const open = self.bump(); // consume '#('
        self.fn_dependent = true;
        if (self.in_fn_literal) return self.failMsgAt(open.span, NESTED_FN_LITERAL);
        self.in_fn_literal = true;
        defer self.in_fn_literal = false;
        self.fn_max = 0;
        self.fn_rest = false;
        // '#(' already consumed the opening paren. Parse all forms until ')' and
        // wrap them into a single list node: #(f x y) → body list = (f x y).
        const scratch_start = self.child_stack.items.len;
        errdefer self.child_stack.shrinkRetainingCapacity(scratch_start);

        while (self.current.tag != .rparen) {
            if (self.current.tag == .eof) return self.fail(error.UnterminatedCollection);
            try self.appendFormOrSpliceToStack();
        }
        const close = self.bump(); // consume ')'
        const span = spanBetween(open.span, close.span);

        // Wrap all body forms into a single list node, then pop them from the scratch stack.
        const body_list = self.tree.appendChildren(.list, self.child_stack.items[scratch_start..], span) catch return error.OutOfMemory;
        self.child_stack.shrinkRetainingCapacity(scratch_start);

        // `max_n` <= MAX_FN_ARG: a larger `%N` failed where it was read.
        const max_n = self.fn_max;
        const has_rest = self.fn_rest;

        // Slot 0 is the rest parameter's name, slot N the Nth parameter's.
        var names: [MAX_FN_ARG + 1][]const u8 = undefined;
        var pi: u32 = 1;
        const id = self.opts.fn_id_base +% open.span.start;
        while (pi <= max_n) : (pi += 1) names[pi] = try self.fnArgName(pi, id);
        if (has_rest) names[0] = try self.fnArgName(0, id);
        self.renameFnLiteralArgs(body_list, &names);

        // The params vector [p1 p2 ... & rest].
        // scratch_start == self.child_stack.items.len here since we just shrunk.
        for (names[1 .. max_n + 1]) |pname| {
            const sym = self.tree.appendSymbol(pname, span) catch return error.OutOfMemory;
            self.child_stack.append(self.scratch, sym) catch return error.OutOfMemory;
        }
        if (has_rest) {
            const amp = self.tree.appendSymbol("&", span) catch return error.OutOfMemory;
            self.child_stack.append(self.scratch, amp) catch return error.OutOfMemory;
            const rest_sym = self.tree.appendSymbol(names[0], span) catch return error.OutOfMemory;
            self.child_stack.append(self.scratch, rest_sym) catch return error.OutOfMemory;
        }
        const params_vec = self.tree.appendChildren(.vector, self.child_stack.items[scratch_start..], span) catch return error.OutOfMemory;
        self.child_stack.shrinkRetainingCapacity(scratch_start);

        // Build (fn* params body) list using the scratch area.
        const fn_sym = self.tree.appendSymbol("fn*", span) catch return error.OutOfMemory;
        self.child_stack.append(self.scratch, fn_sym) catch return error.OutOfMemory;
        self.child_stack.append(self.scratch, params_vec) catch return error.OutOfMemory;
        self.child_stack.append(self.scratch, body_list) catch return error.OutOfMemory;
        const fn_list = self.tree.appendChildren(.list, self.child_stack.items[scratch_start..], span) catch return error.OutOfMemory;
        self.child_stack.shrinkRetainingCapacity(scratch_start);

        return fn_list;
    }

    /// The name of parameter `index` (0: the rest parameter) of the literal
    /// `id` (`Options.fn_id_base` plus the offset of its `#`): `p2__17#`,
    /// `rest__17#`. Owned by the tree;
    /// at most `FN_ARG_NAME_MAX` bytes.
    fn fnArgName(self: *Parser, index: u32, id: u32) ParseError![]const u8 {
        var buf: [FN_ARG_NAME_MAX]u8 = undefined;
        const name = (if (index == 0)
            std.fmt.bufPrint(&buf, "rest__{d}#", .{id})
        else
            std.fmt.bufPrint(&buf, "p{d}__{d}#", .{ index, id })) catch unreachable; // FN_ARG_NAME_MAX fits both
        return self.owned(self.allocator.dupe(u8, name) catch return error.OutOfMemory);
    }

    /// Which parameter the symbol `name`, which starts with `%`, stands for
    /// inside a `#()`: 0 for `%&`, N for `%N`, 1 for `%`; null for any other.
    fn fnArgSlot(name: []const u8) ?u32 {
        if (std.mem.eql(u8, name, "%")) return 1;
        if (std.mem.eql(u8, name, "%&")) return 0;
        // `%0`, and `%01`, which the JVM reads as a number it then refuses.
        if (name.len > 1 and name[1] == '0') return null;
        return fnArgIndex(name);
    }

    /// Whether the symbol `name`, read as (part of) `tok`, is a parameter of
    /// a `#()` around it, which counts it; fails at a `%…` that is none. A
    /// parameter counts where it is read, as on the JVM: one in a form that
    /// is dropped (`#_%2`, a branch not taken) too.
    fn isFnArg(self: *Parser, tok: SpannedToken, name: []const u8) ParseError!bool {
        if (name[0] != '%') return false;
        self.fn_dependent = true;
        if (!self.in_fn_literal) return false;
        const slot = fnArgSlot(name) orelse return self.failAtom(tok, .{ .msg = BAD_FN_ARG, .part = name });
        if (slot > MAX_FN_ARG) return self.failAtom(tok, .{ .msg = FN_ARG_TOO_LARGE, .part = name });
        if (slot == 0) self.fn_rest = true else self.fn_max = @max(self.fn_max, slot);
        return true;
    }

    /// Gives every arg literal `isFnArg` accepted the name of
    /// its parameter. O(nodes of the body).
    fn renameFnLiteralArgs(self: *Parser, node_id: ast.NodeId, names: *const [MAX_FN_ARG + 1][]const u8) void {
        const n = self.tree.node(node_id);
        switch (n.tag) {
            .symbol => {
                const name = self.tree.symbolName(node_id);
                if (name.len == 0 or name[0] != '%') return;
                if (fnArgSlot(name)) |slot| self.tree.symbols.items[n.payload] = names[slot];
            },
            .list, .vector, .map, .set, .quote, .syntax_quote, .unquote, .unquote_splicing, .deref, .var_quote, .meta, .namespaced_map, .tagged_literal => {
                for (self.tree.children(node_id)) |child_id| self.renameFnLiteralArgs(child_id, names);
            },
            .nil, .boolean, .integer, .float, .character, .string, .ratio, .big_int, .big_decimal, .regex, .keyword, .auto_keyword => {},
        }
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

    /// `raw` (a source slice) as an AST atom payload: borrowed, or copied and
    /// owned by the tree (see `Options.borrow_source`).
    fn atom(self: *Parser, raw: []const u8) ParseError![]const u8 {
        if (self.opts.borrow_source) return raw;
        return self.owned(self.allocator.dupe(u8, raw) catch return error.OutOfMemory);
    }

    /// Hands a freshly allocated payload to the tree, which frees it on deinit.
    fn owned(self: *Parser, fresh: []const u8) ParseError![]const u8 {
        self.tree.own(fresh) catch {
            self.allocator.free(fresh);
            return error.OutOfMemory;
        };
        return fresh;
    }

    /// `unescapeIn` in the source dialect.
    pub fn unescape(allocator: Allocator, raw: []const u8) error{ OutOfMemory, BadEscape }![]const u8 {
        return unescapeIn(.source, allocator, raw);
    }

    /// `unescapeFault` for a caller that only needs to know there is no
    /// value, such as clz's `direct.zig` (clz#466).
    pub fn unescapeIn(dialect: Dialect, allocator: Allocator, raw: []const u8) error{ OutOfMemory, BadEscape }![]const u8 {
        var fault: Fault = .{};
        return unescapeFault(dialect, allocator, raw, &fault);
    }

    /// Decodes a string literal's body (`stringBody`) as the JVM reader
    /// does: `\n`-style escapes, `\uXXXX` (surrogate pairs joined) and octal
    /// `\0` to `\377`. `BadEscape` sets `fault`: any other escape, a `\u`
    /// without four hex digits, a one or two digit octal escape not followed
    /// by whitespace or a macro character of `dialect`, and, clz's own, a lone surrogate
    /// half (the JVM keeps it; UTF-8 has no encoding for it). O(raw).
    pub fn unescapeFault(dialect: Dialect, allocator: Allocator, raw: []const u8, fault: *Fault) error{ OutOfMemory, BadEscape }![]const u8 {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(allocator);
        // An escape is never shorter than what it stands for.
        try buf.ensureTotalCapacityPrecise(allocator, raw.len);
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] != '\\' or i + 1 == raw.len) {
                buf.appendAssumeCapacity(raw[i]);
                i += 1;
                continue;
            }
            const esc = i;
            i += 1;
            switch (raw[i]) {
                'n' => buf.appendAssumeCapacity('\n'),
                't' => buf.appendAssumeCapacity('\t'),
                'r' => buf.appendAssumeCapacity('\r'),
                '\\' => buf.appendAssumeCapacity('\\'),
                '"' => buf.appendAssumeCapacity('"'),
                'b' => buf.appendAssumeCapacity(0x08),
                'f' => buf.appendAssumeCapacity(0x0c),
                'u' => {
                    var cp: u21 = try stringHex4(dialect, raw, i + 1, fault);
                    i += 4;
                    // A high surrogate must pair with an immediately following
                    // `\uDC00`-`\uDFFF`; lone halves (either order) are rejected.
                    if (cp >= 0xDC00 and cp <= 0xDFFF) return error.BadEscape;
                    if (cp >= 0xD800 and cp <= 0xDBFF) {
                        const next = raw[i + 1 ..];
                        fault.cut = next.len == 0 or (next.len == 1 and next[0] == '\\');
                        if (next.len < 2 or next[0] != '\\' or next[1] != 'u') return error.BadEscape;
                        const lo = try stringHex4(dialect, raw, i + 3, fault);
                        if (lo < 0xDC00 or lo > 0xDFFF) return error.BadEscape;
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                        i += 6;
                    }
                    var enc: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &enc) catch return error.BadEscape;
                    buf.appendSliceAssumeCapacity(enc[0..n]);
                },
                '0'...'9' => {
                    // Up to three octal digits; fewer end at whitespace, a
                    // macro character or the closing quote.
                    var value: u32 = 0;
                    var n: usize = 0;
                    while (n < 3) : (n += 1) {
                        const at = i + n;
                        if (n > 0 and (at == raw.len or endsEscape(dialect, raw, at))) break;
                        if (raw[at] < '0' or raw[at] > '7') {
                            fault.* = .{ .msg = INVALID_DIGIT, .detail = .lexeme, .part = charAt(raw, at) };
                            return error.BadEscape;
                        }
                        value = value * 8 + (raw[at] - '0');
                    }
                    if (value > 0o377) {
                        fault.* = .{ .msg = OCTAL_RANGE };
                        return error.BadEscape;
                    }
                    i += n - 1;
                    // `\200` and up are two bytes of UTF-8 for the four of the escape.
                    var enc: [2]u8 = undefined;
                    const len = std.unicode.utf8Encode(@intCast(value), &enc) catch unreachable; // value <= 0xFF
                    buf.appendSliceAssumeCapacity(enc[0..len]);
                },
                else => {
                    fault.* = .{ .msg = UNSUPPORTED_ESCAPE, .detail = .lexeme, .part = raw[esc .. i + charAt(raw, i).len] };
                    return error.BadEscape;
                },
            }
            i += 1;
        }
        return buf.toOwnedSlice(allocator) catch return error.OutOfMemory;
    }

    /// The four hex digits of a string's `\u` at `raw[at..]`, or `BadEscape`
    /// with the JVM's `fault` for what is there in their place.
    fn stringHex4(dialect: Dialect, raw: []const u8, at: usize, fault: *Fault) error{BadEscape}!u16 {
        var value: u16 = 0;
        var n: usize = 0;
        while (n < 4) : (n += 1) {
            const i = at + n;
            if (i < raw.len and std.ascii.isHex(raw[i])) {
                value = value * 16 + (std.fmt.charToDigit(raw[i], 16) catch unreachable); // isHex
                continue;
            }
            fault.* = if (n == 0)
                // The JVM names the closing quote when the string ends here.
                .{ .msg = INVALID_UNICODE_ESCAPE, .detail = .lexeme, .part = if (i < raw.len) raw[at - 2 .. i + charAt(raw, i).len] else "\\u\"" }
            else if (i == raw.len or endsEscape(dialect, raw, i))
                .{ .msg = UNICODE_LENGTH[n - 1] }
            else
                .{ .msg = INVALID_DIGIT, .detail = .lexeme, .part = charAt(raw, i) };
            fault.cut = i == raw.len;
            return error.BadEscape;
        }
        return value;
    }

    /// The UTF-8 sequence that starts at `raw[at]` (one byte if it is none).
    fn charAt(raw: []const u8, at: usize) []const u8 {
        const len = std.unicode.utf8ByteSequenceLength(raw[at]) catch 1;
        return raw[at..@min(raw.len, at + len)];
    }

    /// Whether the character at `raw[at]` ends a short escape in a string: the
    /// whitespace and macro characters of the JVM's reader of `dialect`.
    fn endsEscape(dialect: Dialect, raw: []const u8, at: usize) bool {
        const c = raw[at];
        return switch (c) {
            '"', ';', '^', '(', ')', '[', ']', '{', '}', '\\', '#' => true,
            '\'', '@', '`', '~', '%' => dialect == .source,
            else => lexer_mod.char_class[c] & lexer_mod.WHITESPACE != 0 or lexer_mod.unicodeSpaceAt(raw, at) != 0,
        };
    }
};

// --- Atom decoders (clz#466) ------------------------------------------------
// Token lexeme → literal value, shared by the AST parser above and clz's direct
// value reader (`direct.zig`), so both read every atom identically. Pure: no
// allocation; a big-number payload is a slice of the lexeme (or, for a ratio
// that reduced to an integer outside i64, a magnitude the caller formats).

/// An `.integer` token's value.
pub const IntLiteral = union(enum) {
    integer: i64,
    /// Decimal digits as written, without a leading `+` and the `N`: of
    /// `123N` (`-0N` is `0`) or a literal that overflows an i64.
    big_int: []const u8,
    /// A ratio that reduced to an integer outside i64.
    big_int_mag: BigMag,
    ratio: ast.Ratio,
    invalid,
};

pub const BigMag = struct {
    negative: bool,
    mag: u128,

    /// Decimal text in `allocator`.
    pub fn format(self: BigMag, allocator: Allocator) Allocator.Error![]u8 {
        return std.fmt.allocPrint(allocator, "{s}{d}", .{ if (self.negative) "-" else "", self.mag });
    }
};

/// Decodes an `.integer` lexeme: hex (`0x10`, `-0xFF`), radix (`2r101`),
/// ratio (`3/4`, reduced; integral → integer), octal (`017` is 15), `N` big
/// ints, decimal. An i64 overflow becomes a big int. Decimal digits have no
/// bound; the magnitude in any other radix is below 2^128, or the literal is
/// invalid. O(lexeme).
///
/// A leading zero is the JVM reader's (`LispReader.intPattern`): more digits
/// after it are octal, so `08` and `018` are invalid, and a radix prefix has
/// none (`08r17`). A ratio's two sides, floats and `M` decimals stay decimal
/// (`08/2` is 4, `08.5` is 8.5).
pub fn decodeInteger(lex: []const u8) IntLiteral {
    hex: {
        // 0x10 / -0xFF / 0xFFN, with at most 128 bits of magnitude.
        const negate = lex.len > 0 and lex[0] == '-';
        const sign_off: usize = if (negate or (lex.len > 0 and lex[0] == '+')) 1 else 0;
        if (lex.len < sign_off + 3 or lex[sign_off] != '0') break :hex;
        if (lex[sign_off + 1] != 'x' and lex[sign_off + 1] != 'X') break :hex;
        const big = std.mem.endsWith(u8, lex, "N");
        const digits = lex[sign_off + 2 .. lex.len - @intFromBool(big)];
        if (digits.len == 0) return .invalid;
        for (digits) |c| if (!std.ascii.isHex(c)) return .invalid;
        const mag = std.fmt.parseInt(u128, digits, 16) catch return .invalid;
        return integerMagnitude(mag, negate, big);
    }
    if (std.mem.indexOfAny(u8, lex, "rR")) |radix_marker| {
        const negate = lex.len > 0 and lex[0] == '-';
        const sign_off: usize = if (negate or (lex.len > 0 and lex[0] == '+')) 1 else 0;
        const prefix = lex[sign_off..radix_marker];
        if (prefix.len == 0 or prefix[0] == '0') return .invalid;
        for (prefix) |c| if (c < '0' or c > '9') return .invalid;
        const radix = std.fmt.parseInt(u8, prefix, 10) catch return .invalid;
        if (radix < 2 or radix > 36) return .invalid;
        const digits = lex[radix_marker + 1 ..];
        if (digits.len == 0) return .invalid;
        for (digits) |c| _ = std.fmt.charToDigit(c, radix) catch return .invalid;
        const mag = std.fmt.parseInt(u128, digits, radix) catch return .invalid;
        return integerMagnitude(mag, negate, false);
    }
    if (std.mem.indexOfScalar(u8, lex, '/')) |slash| {
        const lhs = lex[0..slash];
        const rhs = lex[slash + 1 ..];
        if (lhs.len == 0 or rhs.len == 0) return .invalid;
        const sign: usize = @intFromBool(lhs[0] == '+' or lhs[0] == '-');
        if (lhs.len == sign) return .invalid;
        for (lhs[sign..]) |c| if (c < '0' or c > '9') return .invalid;
        for (rhs) |c| if (c < '0' or c > '9') return .invalid;
        const n = std.fmt.parseInt(i128, lhs, 10) catch return .invalid;
        const d = std.fmt.parseInt(u128, rhs, 10) catch return .invalid;
        if (d == 0) return .invalid;
        // n == 0 short-circuits before gcd: gcd(0, d) == d, and d can be up to
        // maxInt(u128) (e.g. 2^127), which does not fit i128 — never feed it to
        // an unchecked cast.
        if (n == 0) return .{ .integer = 0 };
        const negate = n < 0;
        // Magnitude math stays in u128 throughout; sign is reapplied only at the
        // end, with a checked path for the i128-min edge case (2^127 has no
        // positive i128 representation but *is* -minInt(i128)).
        const mag: u128 = @abs(n);
        const g: u128 = std.math.gcd(mag, d);
        const rmag: u128 = mag / g;
        const rd: u128 = d / g;
        const i128_min_mag: u128 = @as(u128, 1) << 127;
        if (rd == 1) {
            if (!negate) {
                if (std.math.cast(i64, rmag)) |iv| return .{ .integer = iv };
                return .{ .big_int_mag = .{ .negative = false, .mag = rmag } };
            }
            if (rmag <= @as(u128, std.math.maxInt(i64))) return .{ .integer = -@as(i64, @intCast(rmag)) };
            return .{ .big_int_mag = .{ .negative = true, .mag = rmag } };
        }
        // rmag <= mag <= maxInt(i128) (mag came from an i128 in the first place),
        // so the only value that cannot go through a plain @intCast to i128 is a
        // negated 2^127 — which is exactly minInt(i128).
        const rn: i128 = if (!negate)
            @intCast(rmag)
        else if (rmag == i128_min_mag)
            std.math.minInt(i128)
        else
            -@as(i128, @intCast(rmag));
        return .{ .ratio = .{ .numerator = rn, .denominator = rd } };
    }
    const big = std.mem.endsWith(u8, lex, "N");
    {
        const negate = lex.len > 0 and lex[0] == '-';
        const sign_off: usize = if (negate or (lex.len > 0 and lex[0] == '+')) 1 else 0;
        const digits = lex[sign_off .. lex.len - @intFromBool(big)];
        if (digits.len == 0) return .invalid;
        for (digits) |c| if (c < '0' or c > '9') return .invalid;
        if (digits.len > 1 and digits[0] == '0') return decodeOctal(digits[1..], negate, big);
    }
    // Decimal text without a `+`, and zero without a sign.
    const unsigned = if (lex[0] == '+') lex[1..] else lex;
    if (big) {
        const raw = unsigned[0 .. unsigned.len - 1];
        return .{ .big_int = if (std.mem.eql(u8, raw, "-0")) "0" else raw };
    }
    if (std.fmt.parseInt(i64, lex, 10)) |val| {
        return .{ .integer = val };
    } else |err| switch (err) {
        error.Overflow => return .{ .big_int = unsigned },
        else => return .invalid,
    }
}

/// The octal digits after a literal's leading zero. Up to 128 bits (42
/// digits; the JVM has no bound): a longer literal is invalid. O(digits).
fn decodeOctal(digits: []const u8, negate: bool, big: bool) IntLiteral {
    var mag: u128 = 0;
    for (digits) |c| {
        if (c < '0' or c > '7') return .invalid;
        if (mag >> 125 != 0) return .invalid;
        mag = mag << 3 | (c - '0');
    }
    return integerMagnitude(mag, negate, big);
}

/// Converts a checked magnitude without overflowing at -2^63. O(1).
fn integerMagnitude(mag: u128, negate: bool, big: bool) IntLiteral {
    // -2^63 has no positive i64, so the sign is applied in i128.
    const I64_MIN_MAG: u128 = 1 << 63;
    if (!big and mag <= I64_MIN_MAG) {
        const signed: i128 = if (negate) -@as(i128, @intCast(mag)) else @intCast(mag);
        if (std.math.cast(i64, signed)) |v| return .{ .integer = v };
    }
    return .{ .big_int_mag = .{ .negative = negate and mag != 0, .mag = mag } };
}

/// A `.float` token's value.
pub const FloatLiteral = union(enum) {
    float: f64,
    /// `1.5M` without the `M` and a leading `+`.
    big_decimal: []const u8,
    invalid,
};

/// Decodes a `.float` lexeme (`##NaN`, `##Inf`, `##-Inf`, `M` big decimals,
/// IEEE doubles). O(lexeme).
pub fn decodeFloat(lex: []const u8) FloatLiteral {
    // A lone `##` has no value here: its form is the next one.
    if (std.mem.startsWith(u8, lex, "##")) return if (symbolicValue(lex[2..])) |v| .{ .float = v } else .invalid;
    if (std.mem.endsWith(u8, lex, "M")) {
        var raw = lex[0 .. lex.len - 1];
        if (raw.len > 0 and raw[0] == '+') raw = raw[1..];
        if (!decimalShape(raw) or !scaleFits(raw)) return .invalid;
        return .{ .big_decimal = raw };
    }
    if (!decimalShape(lex)) return .invalid;
    return .{ .float = std.fmt.parseFloat(f64, lex) catch return .invalid };
}

/// What `##name` stands for. O(1).
pub fn symbolicValue(name: []const u8) ?f64 {
    if (std.mem.eql(u8, name, "NaN")) return std.math.nan(f64);
    if (std.mem.eql(u8, name, "Inf")) return std.math.inf(f64);
    if (std.mem.eql(u8, name, "-Inf")) return -std.math.inf(f64);
    return null;
}

/// Where the number token `source[start..end]` ends to a reader of
/// `dialect`. The lexer ends it at `'` and `%`, macros of the source
/// dialect (`1'a` is `1` and `'a`) but ordinary characters in EDN: a number
/// that goes on there is invalid. `start` is not a `##`'s. O(1) unless it
/// goes on.
pub fn numberEnd(dialect: Dialect, source: []const u8, start: u32, end: u32) u32 {
    if (dialect != .edn or end >= source.len or (source[end] != '\'' and source[end] != '%')) return end;
    if (source[start] == '#') return end;
    var e = end;
    while (e < source.len and source[e] != '#' and lexer_mod.char_class[source[e]] & lexer_mod.SYMBOL_CHAR != 0 and
        lexer_mod.unicodeSpaceAt(source, e) == 0) e += 1;
    return e;
}

/// The decimal grammar shared by floats and M literals. O(bytes), O(1)
/// space; validates without imposing a double's precision on an M literal.
fn decimalShape(raw: []const u8) bool {
    if (raw.len == 0) return false;
    var i: usize = @intFromBool(raw[0] == '+' or raw[0] == '-');
    const start = i;
    while (i < raw.len and std.ascii.isDigit(raw[i])) : (i += 1) {}
    if (i == start) return false;
    if (i < raw.len and raw[i] == '.') {
        i += 1;
        while (i < raw.len and std.ascii.isDigit(raw[i])) : (i += 1) {}
    }
    if (i < raw.len and (raw[i] == 'e' or raw[i] == 'E')) {
        i += 1;
        if (i < raw.len and (raw[i] == '+' or raw[i] == '-')) i += 1;
        const exponent = i;
        while (i < raw.len and std.ascii.isDigit(raw[i])) : (i += 1) {}
        if (i == exponent) return false;
    }
    return i == raw.len;
}

/// Whether the scale of the decimal `raw` (`decimalShape` holds), its digits
/// after the point less its exponent, is one a `java.math.BigDecimal` has: a
/// 32-bit int. O(bytes).
fn scaleFits(raw: []const u8) bool {
    const e = std.mem.indexOfAny(u8, raw, "eE") orelse return true;
    const point = std.mem.indexOfScalar(u8, raw[0..e], '.') orelse e - 1;
    const exponent = std.fmt.parseInt(i64, raw[e + 1 ..], 10) catch return false;
    return std.math.cast(i32, @as(i128, e - 1 - point) - exponent) != null;
}

/// `characterOf` for a caller that only needs to know there is no value.
pub fn decodeCharacter(lex: []const u8) ?u21 {
    var fault: Fault = .{};
    return characterOf(lex, &fault);
}

/// Decodes a `.character` lexeme as the JVM reader does: one character
/// (`\a`; one past U+FFFF is two of the JVM's, and unsupported), a name (`\newline`), `\uXXXX` (no surrogate half), octal `\o0` to
/// `\o377`. Null sets `fault`. O(1).
pub fn characterOf(lex: []const u8, fault: *Fault) ?u21 {
    const name = lex[1..];
    if (name.len == 1 and name[0] < 0x80) return name[0];
    if (name.len == 2 or name.len == 3) {
        const len = std.unicode.utf8ByteSequenceLength(name[0]) catch 0;
        if (len == name.len) if (std.unicode.utf8Decode(name)) |cp| return cp else |_| {};
    }
    if (std.mem.eql(u8, name, "newline")) return '\n';
    if (std.mem.eql(u8, name, "space")) return ' ';
    if (std.mem.eql(u8, name, "tab")) return '\t';
    if (std.mem.eql(u8, name, "return")) return '\r';
    if (std.mem.eql(u8, name, "backspace")) return 0x08;
    if (std.mem.eql(u8, name, "formfeed")) return 0x0c;
    if (name.len > 1 and name[0] == 'u') {
        if (name.len != 5) {
            fault.* = .{ .msg = INVALID_UNICODE_CHARACTER, .detail = .lexeme };
            return null;
        }
        const cp = digitsOf(name[1..], 16, fault) orelse return null;
        if (cp >= 0xD800 and cp <= 0xDFFF) {
            fault.* = .{ .msg = INVALID_CHARACTER_CONSTANT, .detail = .{ .hex = cp } };
            return null;
        }
        return cp;
    }
    if (name.len > 1 and name[0] == 'o') {
        if (name.len > 4) {
            fault.* = .{ .msg = OCTAL_LENGTH, .detail = .{ .decimal = @intCast(@min(name.len - 1, std.math.maxInt(u32))) } };
            return null;
        }
        const cp = digitsOf(name[1..], 8, fault) orelse return null;
        if (cp > 0o377) {
            fault.* = .{ .msg = OCTAL_RANGE };
            return null;
        }
        return cp;
    }
    fault.* = .{ .msg = UNSUPPORTED_CHARACTER, .detail = .lexeme };
    return null;
}

/// `digits` (at most four) read in `base`; null names the first that is no
/// digit of it in `fault`.
fn digitsOf(digits: []const u8, base: u8, fault: *Fault) ?u21 {
    var value: u21 = 0;
    for (digits, 0..) |c, i| {
        const d = std.fmt.charToDigit(c, base) catch {
            const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
            fault.* = .{ .msg = INVALID_DIGIT, .detail = .lexeme, .part = digits[i..@min(digits.len, i + len)] };
            return null;
        };
        value = value * base + d;
    }
    return value;
}

/// What an `.integer` lexeme that is no number is: a ratio over zero (the
/// JVM divides to reduce it), or a malformed number.
fn invalidInteger(lex: []const u8) Fault {
    const malformed: Fault = .{ .msg = INVALID_NUMBER, .detail = .lexeme };
    const slash = std.mem.indexOfScalar(u8, lex, '/') orelse return malformed;
    const sign = @intFromBool(lex[0] == '+' or lex[0] == '-');
    const num = lex[sign..slash];
    const den = lex[slash + 1 ..];
    if (num.len == 0 or den.len == 0) return malformed;
    for (num) |c| if (!std.ascii.isDigit(c)) return malformed;
    for (den) |c| if (c != '0') return malformed;
    return .{ .msg = DIVIDE_BY_ZERO };
}

/// What a `.float` lexeme that is no number is: a `##` name the reader has
/// no value for, or a malformed number.
fn invalidFloat(lex: []const u8) Fault {
    if (!std.mem.startsWith(u8, lex, "##")) return .{ .msg = INVALID_NUMBER, .detail = .lexeme };
    const name = lex[2..];
    const sign = @intFromBool(name.len > 0 and (name[0] == '+' or name[0] == '-'));
    // `##1`: the JVM reads a number there, and it wants a symbol.
    const number = name.len > sign and std.ascii.isDigit(name[sign]);
    if (number) return .{ .msg = INVALID_TOKEN, .detail = .lexeme };
    // The name is read first, as any symbol is.
    if (!isValidToken(name)) return .{ .msg = INVALID_TOKEN, .detail = .lexeme, .part = name };
    return .{ .msg = UNKNOWN_SYMBOLIC_VALUE, .detail = .lexeme };
}

/// Whether the symbol or keyword `s` (a keyword with its colons) is one to
/// the JVM reader: `LispReader.matchSymbol`, without the namespace lookup of
/// `::alias/name`. The two patterns are matched as `java.util.regex` does,
/// first match first, because what is rejected after depends on which
/// match it was. Bytes that are no UTF-8 are in no name (the JVM never sees
/// them). O(s).
pub fn isValidToken(s: []const u8) bool {
    return isValidIn(.source, s);
}

/// `isValidToken` in `dialect`: `clojure.edn` has no array symbols.
pub fn isValidIn(dialect: Dialect, s: []const u8) bool {
    if (isPlainName(s)) return true;
    if (!std.unicode.utf8ValidateSlice(s)) return false;
    // symbolPat `[:]?([\D&&[^/]].*/)?(/|[\D&&[^/]][^/]*)`: the optional
    // colon is tried taken, then not.
    const taken = if (s.len > 0 and s[0] == ':') symbolParts(s[1..]) else null;
    if (taken orelse symbolParts(s)) |parts| {
        if (parts.ns) |ns| if (std.mem.endsWith(u8, ns, ":/")) return false;
        if (std.mem.endsWith(u8, parts.name, ":")) return false;
        return s.len < 2 or std.mem.indexOf(u8, s[1..], "::") == null;
    }
    // arraySymbolPat `([\D&&[^/:]].*)/([1-9])`: `String/2`.
    return dialect == .source and s.len >= 3 and s[s.len - 2] == '/' and s[s.len - 1] >= '1' and s[s.len - 1] <= '9' and
        isNameStart(s[0]) and s[0] != ':' and !hasLineEnd(s);
}

/// Whether `s` is an ASCII name with no slash and no colon but a leading
/// one, as most are: all the rules below hold, checked in one pass.
fn isPlainName(s: []const u8) bool {
    const name = s[@intFromBool(s.len > 1 and s[0] == ':')..];
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (c >= 0x80 or c == '/' or c == ':') return false;
    return true;
}

/// Whether `s`, the text after a `#`, is a number, `nil`, `true` or `false`
/// where the JVM wants a tag symbol.
fn readsAsAtom(s: []const u8) bool {
    if (s.len > 1 and (s[0] == '+' or s[0] == '-') and std.ascii.isDigit(s[1])) return true;
    return std.mem.eql(u8, s, "nil") or std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "false");
}

/// U+0085 past the first character: a line end to `java.util.regex`, which
/// the `.` of the name patterns does not match, so no namespace has one.
fn hasLineEnd(s: []const u8) bool {
    return (std.mem.lastIndexOf(u8, s, "\xC2\x85") orelse 0) > 0;
}

/// `[\D&&[^/]]`.
fn isNameStart(c: u8) bool {
    return !std.ascii.isDigit(c) and c != '/';
}

const SymbolParts = struct { ns: ?[]const u8, name: []const u8 };

/// The match of `([\D&&[^/]].*/)?(/|[\D&&[^/]][^/]*)` over all of `rest`:
/// group 1 (with its slash) and group 2.
fn symbolParts(rest: []const u8) ?SymbolParts {
    const parts = splitName(rest) orelse return null;
    return if (parts.ns != null and hasLineEnd(parts.ns.?)) null else parts;
}

fn splitName(rest: []const u8) ?SymbolParts {
    if (rest.len == 0) return null;
    const last = std.mem.lastIndexOfScalar(u8, rest, '/') orelse
        return if (isNameStart(rest[0])) .{ .ns = null, .name = rest } else null;
    if (last + 1 < rest.len) {
        // Greedy group 1 ends at the last slash; an earlier one would leave
        // a slash in the name.
        if (last == 0 or !isNameStart(rest[0]) or !isNameStart(rest[last + 1])) return null;
        return .{ .ns = rest[0 .. last + 1], .name = rest[last + 1 ..] };
    }
    // The name is the final slash.
    if (rest.len == 1) return .{ .ns = null, .name = rest };
    if (rest.len >= 3 and rest[rest.len - 2] == '/' and isNameStart(rest[0])) return .{ .ns = rest[0 .. rest.len - 1], .name = rest[rest.len - 1 ..] };
    return null;
}

/// The part of a `#:ns{}` map's `:ns`, `::` or `::alias` that is no
/// namespace: one that is missing, no symbol or itself qualified. Null if
/// the spec is good; whether an alias exists is the caller's to say.
pub fn invalidMapNs(spec: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, spec, "::")) return null;
    const name = spec[if (std.mem.startsWith(u8, spec, "::")) 2 else 1..];
    const bad = name.len == 0 or lexer_mod.char_class[name[0]] & lexer_mod.SYMBOL_START == 0 or readsAsAtom(name) or
        std.mem.indexOfScalar(u8, name, '/') != null or !isValidToken(name);
    return if (bad) name else null;
}

/// A `.string` lexeme between its quotes, still escaped (see `Parser.unescape`).
pub fn stringBody(lex: []const u8) []const u8 {
    return lex[1 .. lex.len - 1];
}
