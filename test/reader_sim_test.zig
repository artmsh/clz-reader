//! Seeded, model-based simulation of the reader.
//!
//! A generator writes a random program and, from the requirements alone, the
//! tree it must read as: kinds, values, byte spans. The program is then
//! parsed in several ways and compared:
//!   - the tree, node by node, with line and column counted by hand;
//!   - the same with `borrow_source`, and where the names point;
//!   - in `.edn` when it holds no source-only syntax;
//!   - each root alone with `fn_id_base`, which must give the same names;
//!   - `nodeStartingAt` for every byte of every root;
//!   - cut short after a token or inside a string: read when nothing is
//!     open, else an error with `failedAtEnd()`.
//! Half of the cases hold one fault at a random place, with the message,
//! place and lexeme the requirements give it; `firstErrorAt` finds the same
//! one, or says that it cannot know.
//!
//! A failure prints its seed and case. The model was held against Clojure
//! 1.12.8 with 75,000 programs of this generator.
const std = @import("std");
const reader = @import("clz_reader");
const ast = reader.ast;
const Parser = reader.parser.Parser;
const Options = reader.parser.Options;
const A = std.mem.Allocator;
const Out = std.ArrayListUnmanaged(u8);

/// What the reader must make of one form.
const Model = struct {
    kind: ast.NodeTag,
    start: u32,
    end: u32,
    text: []const u8 = "",
    kids: []const *Model = &.{},
};

const Atom = struct { []const u8, ast.NodeTag, []const u8 };
const ATOMS = [_]Atom{
    .{ "nil", .nil, "nil" },                                        .{ "true", .boolean, "true" },                                  .{ "false", .boolean, "false" },
    .{ "0", .integer, "I0" },                                       .{ "-0", .integer, "I0" },                                      .{ "42", .integer, "I42" },
    .{ "+7", .integer, "I7" },                                      .{ "0x1F", .integer, "I31" },                                   .{ "-0xff", .integer, "I-255" },
    .{ "017", .integer, "I15" },                                    .{ "2r101", .integer, "I5" },                                   .{ "36rZz", .integer, "I1295" },
    .{ "6/3", .integer, "I2" },                                     .{ "-4/2", .integer, "I-2" },                                   .{ "0/5", .integer, "I0" },
    .{ "9223372036854775807", .integer, "I9223372036854775807" },   .{ "-9223372036854775808", .integer, "I-9223372036854775808" }, .{ "9223372036854775808", .big_int, "B9223372036854775808" },
    .{ "-9223372036854775809", .big_int, "B-9223372036854775809" }, .{ "1N", .big_int, "B1" },                                      .{ "-0N", .big_int, "B0" },
    .{ "0x1FN", .big_int, "B31" },                                  .{ "0xFFFFFFFFFFFFFFFF", .big_int, "B18446744073709551615" },   .{ "36rZZZZZZZZZZZZZ", .big_int, "B170581728179578208255" },
    .{ "+12N", .big_int, "B12" },                                   .{ "017N", .big_int, "B15" },                                   .{ "1/2", .ratio, "R1/2" },
    .{ "6/4", .ratio, "R3/2" },                                     .{ "-2/4", .ratio, "R-1/2" },                                   .{ "+1/3", .ratio, "R1/3" },
    .{ "1.5", .float, "F3ff8000000000000" },                        .{ "1.e3", .float, "F408f400000000000" },                       .{ "-0.0", .float, "F8000000000000000" },
    .{ "1e400", .float, "F7ff0000000000000" },                      .{ "08.5", .float, "F4021000000000000" },                       .{ "##Inf", .float, "F7ff0000000000000" },
    .{ "##-Inf", .float, "Ffff0000000000000" },                     .{ "##NaN", .float, "FNaN" },                                   .{ "## Inf", .float, "F7ff0000000000000" },
    .{ "## #_x\n-Inf", .float, "Ffff0000000000000" },               .{ "## ^:m NaN", .float, "FNaN" },                              .{ "1.50M", .big_decimal, "M1.50" },
    .{ "+2M", .big_decimal, "M2" },                                 .{ "1E3M", .big_decimal, "M1E3" },                              .{ "\\a", .character, "C97" },
    .{ "\\newline", .character, "C10" },                            .{ "\\space", .character, "C32" },                              .{ "\\(", .character, "C40" },
    .{ "\\;", .character, "C59" },                                  .{ "\\\"", .character, "C34" },                                 .{ "\\\\", .character, "C92" },
    .{ "\\é", .character, "C233" },
    .{ "\\中", .character, "C20013" },
    .{ "\\o101", .character, "C65" },                               .{ "\\,", .character, "C44" },                                  .{ "\\" ++ "u0041", .character, "C65" },
    .{ "\"s\"", .string, "Ss" },                                    .{ "\"\"", .string, "S" },                                      .{ "\"a\\nb\"", .string, "Sa\nb" },
    .{ "\"é 😀\"", .string, "Sé 😀" },
    .{ "\"l1\nl2\r\n\"", .string, "Sl1\nl2\r\n" },                  .{ "\"; ( [\"", .string, "S; ( [" },                            .{ "\"\\\"q\\\" \\\\\"", .string, "S\"q\" \\" },
    .{ "\"\\101\\0\"", .string, "SA\x00" },
    .{ "\"\\" ++ "u00e9\"", .string, "Sé" },
    .{ "a", .symbol, "Ya" },                                        .{ "foo.bar/baz", .symbol, "Yfoo.bar/baz" },                    .{ "+", .symbol, "Y+" },
    .{ "-", .symbol, "Y-" },                                        .{ "/", .symbol, "Y/" },                                        .{ "a'b", .symbol, "Ya'b" },
    .{ "x#_y", .symbol, "Yx#_y" },                                  .{ "ns//", .symbol, "Yns//" },
    .{ "café", .symbol, "Ycafé" },
    .{ "a:b", .symbol, "Ya:b" },
    .{ "名前", .symbol, "Y名前" },
    .{ "->x%", .symbol, "Y->x%" },                                  .{ "nil?", .symbol, "Ynil?" },                                  .{ ":a", .keyword, "Ka" },
    .{ ":a/b", .keyword, "Ka/b" },                                  .{ ":a:b", .keyword, "Ka:b" },                                  .{ ":http://x.y/z", .keyword, "Khttp://x.y/z" },
    .{ ":1", .keyword, "K1" },
    .{ ":é", .keyword, "Ké" },
    .{ ":nil", .keyword, "Knil" },
};
const SOURCE_ATOMS = [_]Atom{
    .{ "::k", .auto_keyword, "Ak" },   .{ "::al/k", .auto_keyword, "Aal/k" },
    .{ "#\"\\d+\"", .regex, "X\\d+" }, .{ "#\"a\\\"b\"", .regex, "Xa\\\"b" },
    .{ "#\"(\n[\"", .regex, "X(\n[" },
};

/// A malformed form with what the reader must say of it. `at` and `lex` are
/// where in `src` the diagnostic stands and what it names.
const Fault = struct { src: []const u8, msg: []const u8, at: u32 = 0, lex: ?[]const u8 = null, source_only: bool = false };
const FAULTS = [_]Fault{
    .{ .src = "1x", .msg = "Invalid number: 1x", .lex = "1x" },
    .{ .src = "-08", .msg = "Invalid number: -08", .lex = "-08" },
    .{ .src = "1/2/3", .msg = "Invalid number: 1/2/3", .lex = "1/2/3" },
    .{ .src = "1/0", .msg = "Divide by zero" },
    .{ .src = "1e99999999999M", .msg = "Invalid number: 1e99999999999M", .lex = "1e99999999999M" },
    .{ .src = "a/", .msg = "Invalid token: a/", .lex = "a/" },
    .{ .src = ":a/1", .msg = "Invalid token: :a/1", .lex = ":a/1" },
    .{ .src = "é::b", .msg = "Invalid token: é::b", .lex = "é::b" },
    .{ .src = "\\zz", .msg = "Unsupported character: \\zz", .lex = "\\zz" },
    .{ .src = "\"a\n é \\q\"", .msg = "Unsupported escape character: \\q", .lex = "\\q" },
    .{ .src = "\"\\18\"", .msg = "Invalid digit: 8", .lex = "8" },
    .{ .src = "##Foo", .msg = "Unknown symbolic value: ##Foo", .lex = "##Foo" },
    .{ .src = "^:a 1", .msg = "Metadata can only be applied to IMetas", .at = 4 },
    .{ .src = "^a ^b\n:c", .msg = "Metadata can only be applied to IMetas", .at = 6 },
    .{ .src = "#1 a", .msg = "" },
    .{ .src = "{:a}", .msg = "Map literal must contain an even number of forms", .at = 3, .lex = "}" },
    .{ .src = "{:a 1\n #_ :b :c}", .msg = "Map literal must contain an even number of forms", .at = 15, .lex = "}" },
    .{ .src = "#:n [1]", .msg = "Namespaced map must specify a map", .at = 4 },
    .{ .src = "#:n/m{:a 1}", .msg = "Namespaced map must specify a valid namespace: n/m", .lex = "n/m" },
    .{ .src = "#_)", .msg = "", .at = 2, .lex = ")" },
    .{ .src = "#t]", .msg = "", .at = 2, .lex = "]" },
    .{ .src = "^:a}", .msg = "", .at = 3, .lex = "}" },
    .{ .src = "#=(+ 1 2)", .msg = "#= not supported" },
    .{ .src = "^1 a", .msg = "Metadata must be Symbol,Keyword,String,Vector or Map", .at = 1, .source_only = true },
    .{ .src = "^(a) b", .msg = "Metadata must be Symbol,Keyword,String,Vector or Map", .at = 1, .source_only = true },
    .{ .src = "::a/", .msg = "Invalid token: ::a/", .lex = "::a/", .source_only = true },
    .{ .src = "#?(:clj)", .msg = "read-cond requires an even number of forms.", .at = 7, .source_only = true },
    .{ .src = "#?(:cljs 1 2 3)", .msg = "Feature should be a keyword: 2", .at = 11, .lex = "2", .source_only = true },
    .{ .src = "#?[:clj 1]", .msg = "read-cond body must be a list", .at = 2, .source_only = true },
};
/// Inside `#()` only, and outside only.
const ARG_FAULTS = [_]Fault{
    .{ .src = "%x", .msg = "arg literal must be %, %& or %integer" },
    .{ .src = "%0", .msg = "arg literal must be %, %& or %integer" },
    .{ .src = "%21", .msg = "arg literal exceeds %20" },
    .{ .src = "#(g)", .msg = "Nested #()s are not allowed" },
    .{ .src = "#(g #(h))", .msg = "Nested #()s are not allowed" },
};
const FN_FAULTS = [_]Fault{
    .{ .src = "#(f %x)", .msg = "arg literal must be %, %& or %integer", .at = 4 },
    .{ .src = "#(f [#(g)])", .msg = "Nested #()s are not allowed", .at = 5 },
    .{ .src = "#(f #{% %1})", .msg = "Duplicate key: %1", .at = 8, .lex = "%1" },
};
/// Pairs of keys that are equal in Clojure.
const EQUAL = [_][2][]const u8{
    .{ "1", "1N" },               .{ "0x10", "16" },       .{ "1.0M", "1.00M" },               .{ "[1]", "(1)" },
    .{ "a", "^:m a" },            .{ "#{1 2}", "#{2 1}" }, .{ "{:a 1 :b 2}", "{:b 2 :a 1N}" }, .{ "\\a", "\\o141" },
    .{ "\"a\"", "\"\\141\"" },    .{ "nil", "nil" },       .{ "[a #_b]", "(a)" },              .{ "##Inf", "## Inf" },
    .{ "6/4", "3/2" },
    .{ ":é", ":é" },
    .{ "[[1] {}]", "([1N] {})" },
};
const EQUAL_SOURCE = [_][2][]const u8{ .{ "'x", "(quote x)" }, .{ "@x", "(clojure.core/deref x)" }, .{ "::a", "::a" } };

const Expected = struct { msg: []const u8, at: u32, lex: ?[]const u8, form: u32, root: u32, in_fn: bool, splice: bool = false, first: ?u32 = null };
const Cut = struct { at: u32, open: bool };
/// The text one round of the generator wrote at top level, and its roots.
const Piece = struct { start: u32, end: u32, first: usize, count: usize, exact: bool };

pub const Stats = struct {
    cases: u64 = 0,
    faults: u64 = 0,
    cuts: u64 = 0,
    resumed: u64 = 0,
    edn: u64 = 0,
    gaps: std.EnumArray(Gap, u64) = .initFill(0),
};
const Gap = enum { none, space, comma, line, crlf, tab, wide, comment, discard, discards, empty_cond };

const Gen = struct {
    a: A,
    r: std.Random,
    edn: bool,
    stats: *Stats,
    src: Out = .empty,
    /// The last token was one that more name characters would extend.
    glue: enum { no, number, name } = .no,
    depth: u32 = 0,
    max_nest: u32,
    unique: u32 = 0,
    in_fn: bool = false,
    fn_max: u32 = 0,
    fn_rest: bool = false,
    fn_at: u32 = 0,
    open: u32 = 0,
    cuts: std.ArrayListUnmanaged(Cut) = .empty,
    /// Forms until the fault goes in.
    until_fault: ?u32 = null,
    pieces: std.ArrayListUnmanaged(Piece) = .empty,
    fault: ?Expected = null,
    root: u32 = 0,
    /// The bracket that would close the innermost collection; 0 at top level.
    closer: u8 = 0,

    const Error = error{OutOfMemory};

    fn here(g: *Gen) u32 {
        return @intCast(g.src.items.len);
    }
    fn chance(g: *Gen, percent: u32) bool {
        return g.r.uintLessThan(u32, 100) < percent;
    }
    /// Writes a token, with a space first where it would join the last one.
    fn token(g: *Gen, s: []const u8, glue: @TypeOf(g.glue)) Error!u32 {
        const joins = switch (s[0]) {
            '"', ';', '@', '^', '(', ')', '[', ']', '{', '}', '`', '~', '\\' => false,
            '#', '\'', '%' => g.glue == .name or (g.glue == .number and g.edn and s[0] != '#'),
            else => g.glue != .no,
        };
        // A tilde before an at sign would be one token.
        const splices = s[0] == '@' and std.mem.endsWith(u8, g.src.items, "~");
        if (joins or splices) try g.src.append(g.a, if (g.chance(80)) ' ' else '\n');
        const at = g.here();
        try g.src.appendSlice(g.a, s);
        g.glue = glue;
        return at;
    }
    fn cut(g: *Gen) Error!void {
        try g.cuts.append(g.a, .{ .at = g.here(), .open = g.open > 0 });
    }
    fn space(g: *Gen, s: []const u8) Error!void {
        try g.src.appendSlice(g.a, s);
        g.glue = .no;
    }
    /// Whitespace and comments only.
    fn blank(g: *Gen) Error!void {
        const gap: Gap = switch (g.r.uintLessThan(u32, 16)) {
            0...3 => .none,
            4...8 => .space,
            9 => .comma,
            10, 11 => .line,
            12 => .crlf,
            13 => .tab,
            14 => .wide,
            else => .comment,
        };
        g.stats.gaps.getPtr(gap).* += 1;
        switch (gap) {
            .space => try g.space(" "),
            .comma => try g.space(" , "),
            .line => try g.space("\n  "),
            .crlf => try g.space("\r\n"),
            .tab => try g.space("\t"),
            .wide => try g.space("\u{2003}\u{3000}"),
            .comment => try g.space("; é ) ] \" #_ \\ \r x\n"),
            else => {},
        }
    }
    /// What may stand between two forms, or between a prefix and its form.
    fn between(g: *Gen) Error!void {
        try g.blank();
        if (g.max_nest <= g.depth or !g.chance(9)) return;
        g.open += 1;
        switch (g.r.uintLessThan(u32, if (g.edn) 2 else 3)) {
            0 => {
                g.stats.gaps.getPtr(.discard).* += 1;
                _ = try g.token("#_", .no);
                try g.between();
                _ = try g.form();
                g.open -= 1;
            },
            1 => {
                g.stats.gaps.getPtr(.discards).* += 1;
                _ = try g.token("#_", .no);
                g.open += 1;
                try g.blank();
                _ = try g.token("#_", .no);
                try g.blank();
                _ = try g.form();
                try g.cut();
                g.open -= 1;
                try g.between();
                _ = try g.form();
                g.open -= 1;
            },
            else => {
                g.stats.gaps.getPtr(.empty_cond).* += 1;
                _ = try g.token("#?", .no);
                _ = try g.token("(", .no);
                const outer = g.closer;
                g.closer = ')';
                try g.losers(true);
                _ = try g.token(")", .no);
                g.closer = outer;
                g.open -= 1;
            },
        }
        try g.blank();
        try g.cut();
    }
    /// Branches no feature picks. `last`: the conditional ends after them, so
    /// one more feature may stand there without a form.
    fn losers(g: *Gen, last: bool) Error!void {
        for (0..g.r.uintLessThan(u32, 3)) |_| {
            try g.between();
            try g.feature(false);
            try g.between();
            _ = try g.form();
        }
        if (last and g.chance(15)) {
            try g.between();
            try g.feature(false);
        }
        try g.between();
    }
    fn feature(g: *Gen, active: bool) Error!void {
        const names: []const []const u8 = if (!active)
            &.{ ":cljs", ":cljr", ":bb", "::clj", ":a/clj" }
        else
            &.{ ":clj", ":clz", ":default" };
        const name = g.pick([]const u8, names);
        // A feature is a form, so a conditional can give it.
        if (!g.chance(5)) {
            _ = try g.token(name, .name);
            return;
        }
        _ = try g.token("#?", .no);
        _ = try g.token("(", .no);
        _ = try g.token(":clj", .name);
        _ = try g.token(name, .name);
        _ = try g.token(")", .no);
    }
    /// What stands after the active branch: any forms, in pairs or not.
    fn rest(g: *Gen) Error!void {
        for (0..g.r.uintLessThan(u32, 4)) |_| {
            try g.between();
            if (g.chance(50)) try g.feature(g.r.boolean()) else _ = try g.form();
        }
        try g.between();
    }
    fn node(g: *Gen, kind: ast.NodeTag, start: u32, end: u32, text: []const u8, kids: []const *Model) Error!*Model {
        const m = try g.a.create(Model);
        m.* = .{ .kind = kind, .start = start, .end = end, .text = text, .kids = kids };
        return m;
    }
    fn atomOf(g: *Gen, x: Atom) Error!*Model {
        const at = try g.token(x[0], switch (x[1]) {
            .string, .regex => .no,
            .integer, .big_int, .ratio, .big_decimal => .number,
            .float => if (x[0][0] == '#') .name else .number,
            else => .name,
        });
        if (x[1] == .string or x[1] == .regex) try g.cuts.append(g.a, .{ .at = g.r.intRangeLessThan(u32, at + 1, g.here()), .open = true });
        return g.node(x[1], at, g.here(), x[2], &.{});
    }
    fn atom(g: *Gen) Error!*Model {
        if (!g.edn and g.chance(8)) return g.atomOf(SOURCE_ATOMS[g.r.uintLessThan(usize, SOURCE_ATOMS.len)]);
        if (g.in_fn and g.chance(30)) return g.arg();
        return g.atomOf(ATOMS[g.r.uintLessThan(usize, ATOMS.len)]);
    }
    fn arg(g: *Gen) Error!*Model {
        const n = g.r.uintLessThan(u32, 6);
        const text, const slot: u32 = switch (n) {
            0 => .{ "%&", 0 },
            1, 2 => .{ "%", 1 },
            3 => .{ "%1", 1 },
            4 => .{ "%3", 3 },
            else => .{ "%20", 20 },
        };
        const at = try g.token(text, .name);
        if (slot == 0) g.fn_rest = true;
        g.fn_max = @max(g.fn_max, slot);
        return g.node(.symbol, at, g.here(), try g.param(slot), &.{});
    }
    fn param(g: *Gen, slot: u32) Error![]const u8 {
        return if (slot == 0) std.fmt.allocPrint(g.a, "Yrest__{d}#", .{g.fn_at}) else std.fmt.allocPrint(g.a, "Yp{d}__{d}#", .{ slot, g.fn_at });
    }
    /// A key unlike every other of the program.
    fn key(g: *Gen) Error!*Model {
        if (g.faultDue()) return g.putFault();
        g.unique += 1;
        const n = g.unique + 1000;
        const a = g.a;
        switch (g.r.uintLessThan(u32, 7)) {
            0 => return g.atomOf(.{ try std.fmt.allocPrint(a, "u{d}", .{n}), .symbol, try std.fmt.allocPrint(a, "Yu{d}", .{n}) }),
            1, 2 => return g.atomOf(.{ try std.fmt.allocPrint(a, ":u{d}", .{n}), .keyword, try std.fmt.allocPrint(a, "Ku{d}", .{n}) }),
            3 => return g.atomOf(.{ try std.fmt.allocPrint(a, "{d}", .{n}), .integer, try std.fmt.allocPrint(a, "I{d}", .{n}) }),
            4 => return g.atomOf(.{ try std.fmt.allocPrint(a, "\"{d}\"", .{n}), .string, try std.fmt.allocPrint(a, "S{d}", .{n}) }),
            else => {
                if (g.depth >= g.max_nest) return g.atomOf(.{ try std.fmt.allocPrint(a, ":w{d}", .{n}), .keyword, try std.fmt.allocPrint(a, "Kw{d}", .{n}) });
                g.depth += 1;
                defer g.depth -= 1;
                const at = try g.token("[", .no);
                g.open += 1;
                const outer = g.closer;
                g.closer = ']';
                defer g.closer = outer;
                try g.between();
                var kids: std.ArrayListUnmanaged(*Model) = .empty;
                try kids.append(a, try g.atomOf(.{ try std.fmt.allocPrint(a, "{d}N", .{n}), .big_int, try std.fmt.allocPrint(a, "B{d}", .{n}) }));
                try g.between();
                if (g.chance(50)) try kids.append(a, try g.form());
                try g.between();
                _ = try g.token("]", .no);
                g.open -= 1;
                return g.node(.vector, at, g.here(), "", kids.items);
            },
        }
    }
    fn faultDue(g: *Gen) bool {
        const n = g.until_fault orelse return false;
        g.until_fault = if (n == 0) null else n - 1;
        return n == 0;
    }
    fn pick(g: *Gen, comptime T: type, xs: []const T) T {
        return xs[g.r.uintLessThan(usize, xs.len)];
    }
    fn putFault(g: *Gen) Error!*Model {
        if (g.glue != .no) try g.space(" ");
        const at = g.here();
        const roll = g.r.uintLessThan(u32, 100);
        if (roll < 25) return g.putDuplicate();
        if (roll < 32) {
            // A closer of the wrong kind, or one too many.
            const c = g.pick([]const u8, &.{ ")", "]", "}" });
            if (g.closer != c[0]) {
                _ = try g.token(c, .no);
                g.fault = .{ .msg = "", .at = at, .lex = c, .form = at, .root = g.root, .in_fn = g.in_fn };
                return g.node(.nil, at, g.here(), "nil", &.{});
            }
        }
        const f = blk: {
            if (!g.edn and roll < 45) {
                if (!g.in_fn) break :blk g.pick(Fault, &FN_FAULTS);
                break :blk g.pick(Fault, &ARG_FAULTS);
            }
            while (true) {
                const f = g.pick(Fault, &FAULTS);
                if (!f.source_only or !g.edn) break :blk f;
            }
        };
        _ = try g.token(f.src, .name);
        g.fault = .{ .msg = f.msg, .at = at + f.at, .lex = f.lex, .form = at, .root = g.root, .in_fn = g.in_fn };
        return g.node(.nil, at, g.here(), "nil", &.{});
    }
    /// A set, map or namespaced map with one repeated key among many.
    fn putDuplicate(g: *Gen) Error!*Model {
        const pair = if (!g.edn and g.chance(20)) g.pick([2][]const u8, &EQUAL_SOURCE) else g.pick([2][]const u8, &EQUAL);
        const swap = g.r.boolean();
        const first = if (swap) pair[1] else pair[0];
        const again = if (swap) pair[0] else pair[1];
        const map = g.r.boolean();
        const n = g.pick(u32, &.{ 0, 1, 2, 5, 28, 29, 30, 31, 32, 33, 60, 125, 126, 127, 128, 129 });
        const i = g.r.uintAtMost(u32, n);
        const j = g.r.intRangeAtMost(u32, i, n);
        const at = g.here();
        try g.space(if (map) "{" else "#{");
        var hit: u32 = 0;
        var was: u32 = 0;
        for (0..n + 1) |k| {
            if (k == i) {
                was = g.here();
                try g.space(first);
                try g.space(if (map) " 0 " else " ");
            }
            if (k == j) {
                hit = g.here();
                try g.space(again);
                try g.space(if (map) " 0\n" else "\n");
            }
            if (k < n) {
                switch (k % 3) {
                    0 => try g.src.print(g.a, ":d{d} ", .{k}),
                    1 => try g.src.print(g.a, "[d{d}] ", .{k}),
                    else => try g.src.print(g.a, "\"d{d}\" ", .{k}),
                }
                if (map) try g.space("0 ");
            }
        }
        try g.space("}");
        g.fault = .{ .msg = try std.fmt.allocPrint(g.a, "Duplicate key: {s}", .{again}), .at = hit, .lex = again, .form = at, .root = g.root, .in_fn = g.in_fn, .first = was };
        return g.node(.nil, at, g.here(), "nil", &.{});
    }
    /// The forms of a collection; a map`s come in pairs. `#?@' splices.
    fn items(g: *Gen, out: *std.ArrayListUnmanaged(*Model), kind: enum { seq, set, map }, count: u32) Error!void {
        for (0..count) |_| {
            try g.between();
            if (!g.edn and g.until_fault == 0 and g.chance(10)) {
                g.until_fault = null;
                const at = try g.token("#?@{:clj 1}", .no);
                g.fault = .{ .msg = "read-cond body must be a list", .at = at + 3, .lex = null, .form = at, .root = g.root, .in_fn = g.in_fn, .splice = true };
                continue;
            }
            if (!g.edn and g.depth < g.max_nest and g.chance(6)) {
                _ = try g.token("#?@", .no);
                g.open += 1;
                try g.blank();
                const outer = g.closer;
                g.closer = ')';
                _ = try g.token("(", .no);
                const active = g.chance(75);
                try g.losers(!active);
                if (active) {
                    try g.feature(true);
                    try g.between();
                    const vec = g.r.boolean();
                    _ = try g.token(if (vec) "[" else "(", .no);
                    g.closer = if (vec) ']' else ')';
                    g.depth += 1;
                    try g.items(out, kind, g.r.uintLessThan(u32, 3));
                    g.depth -= 1;
                    try g.between();
                    _ = try g.token(if (vec) "]" else ")", .no);
                    g.closer = ')';
                    try g.rest();
                }
                _ = try g.token(")", .no);
                g.closer = outer;
                g.open -= 1;
                continue;
            }
            defer if (g.open > 0) g.cut() catch {};
            switch (kind) {
                .seq => try out.append(g.a, try g.form()),
                .set => try out.append(g.a, try g.key()),
                .map => {
                    try out.append(g.a, try g.key());
                    try g.between();
                    try out.append(g.a, try g.form());
                },
            }
        }
        try g.between();
    }
    fn collection(g: *Gen, tag: ast.NodeTag, opener: []const u8, close: []const u8) Error!*Model {
        const at = try g.token(opener, .no);
        g.open += 1;
        try g.cut();
        const outer = g.closer;
        g.closer = close[0];
        var kids: std.ArrayListUnmanaged(*Model) = .empty;
        try g.items(&kids, switch (tag) {
            .set => .set,
            .map => .map,
            else => .seq,
        }, g.r.uintLessThan(u32, 5));
        _ = try g.token(close, .no);
        g.closer = outer;
        g.open -= 1;
        return g.node(tag, at, g.here(), "", kids.items);
    }
    /// A prefix and the form it takes.
    fn prefix(g: *Gen, tag: ast.NodeTag, s: []const u8) Error!*Model {
        const at = try g.token(s, .no);
        g.open += 1;
        try g.cut();
        try g.between();
        const kid = try g.form();
        g.open -= 1;
        return g.node(tag, at, kid.end, "", try g.a.dupe(*Model, &.{kid}));
    }
    fn fnLiteral(g: *Gen) Error!*Model {
        const at = try g.token("#(", .no);
        g.open += 1;
        g.in_fn = true;
        g.fn_max = 0;
        g.fn_rest = false;
        g.fn_at = at;
        const outer = g.closer;
        g.closer = ')';
        var kids: std.ArrayListUnmanaged(*Model) = .empty;
        try g.items(&kids, .seq, g.r.uintLessThan(u32, 5));
        _ = try g.token(")", .no);
        g.closer = outer;
        g.open -= 1;
        g.in_fn = false;
        const end = g.here();
        var params: std.ArrayListUnmanaged(*Model) = .empty;
        for (1..g.fn_max + 1) |i| try params.append(g.a, try g.node(.symbol, at, end, try g.param(@intCast(i)), &.{}));
        if (g.fn_rest) {
            try params.append(g.a, try g.node(.symbol, at, end, "Y&", &.{}));
            try params.append(g.a, try g.node(.symbol, at, end, try g.param(0), &.{}));
        }
        return g.node(.list, at, end, "", try g.a.dupe(*Model, &.{
            try g.node(.symbol, at, end, "Yfn*", &.{}),
            try g.node(.vector, at, end, "", params.items),
            try g.node(.list, at, end, "", kids.items),
        }));
    }
    fn conditional(g: *Gen) Error!*Model {
        _ = try g.token("#?", .no);
        g.open += 1;
        try g.cut();
        try g.blank();
        const outer = g.closer;
        g.closer = ')';
        _ = try g.token("(", .no);
        try g.losers(false);
        try g.feature(true);
        try g.cut();
        try g.between();
        const kid = try g.form();
        try g.rest();
        _ = try g.token(")", .no);
        g.closer = outer;
        g.open -= 1;
        return kid;
    }
    fn metadata(g: *Gen) Error!*Model {
        const at = try g.token(if (g.chance(80)) "^" else "#^", .no);
        g.open += 1;
        try g.cut();
        try g.between();
        const meta = switch (g.r.uintLessThan(u32, if (g.edn) 4 else 5)) {
            0 => try g.atomOf(.{ ":m", .keyword, "Km" }),
            1 => try g.atomOf(.{ "T", .symbol, "YT" }),
            2 => try g.atomOf(.{ "\"T\"", .string, "ST" }),
            3 => try g.collection(.map, "{", "}"),
            else => try g.collection(.vector, "[", "]"),
        };
        try g.between();
        const target = switch (g.r.uintLessThan(u32, if (g.edn) 5 else 7)) {
            0 => try g.atomOf(.{ "x", .symbol, "Yx" }),
            1 => try g.collection(.list, "(", ")"),
            2 => try g.collection(.vector, "[", "]"),
            3 => try g.collection(.map, "{", "}"),
            4 => if (g.depth < g.max_nest) try g.nested(metadata) else try g.collection(.set, "#{", "}"),
            5 => try g.prefix(.quote, "'"),
            else => if (g.in_fn) try g.prefix(.deref, "@") else try g.fnLiteral(),
        };
        g.open -= 1;
        return g.node(.meta, at, target.end, "", try g.a.dupe(*Model, &.{ meta, target }));
    }
    fn nested(g: *Gen, f: *const fn (*Gen) Error!*Model) Error!*Model {
        g.depth += 1;
        defer g.depth -= 1;
        return f(g);
    }
    fn tagged(g: *Gen) Error!*Model {
        const name = g.pick([]const u8, &.{ "inst", "my/tag", "a.B", "é" });
        const at = try g.token(try std.fmt.allocPrint(g.a, "#{s}", .{name}), .name);
        const tag = try g.node(.symbol, at, g.here(), try std.fmt.allocPrint(g.a, "Y{s}", .{name}), &.{});
        g.open += 1;
        try g.cut();
        try g.between();
        const kid = try g.form();
        g.open -= 1;
        return g.node(.tagged_literal, at, kid.end, "", try g.a.dupe(*Model, &.{ tag, kid }));
    }
    fn namespaced(g: *Gen) Error!*Model {
        const name = if (g.edn) g.pick([]const u8, &.{ ":n", ":a.b" }) else g.pick([]const u8, &.{ ":n", ":a.b", "::", "::al" });
        const at = try g.token(try std.fmt.allocPrint(g.a, "#{s}", .{name}), .name);
        const spec = try g.node(.symbol, at, g.here(), try std.fmt.allocPrint(g.a, "Y{s}", .{name}), &.{});
        g.open += 1;
        try g.cut();
        try g.blank();
        const map = try g.collection(.map, "{", "}");
        g.open -= 1;
        return g.node(.namespaced_map, at, map.end, "", try g.a.dupe(*Model, &.{ spec, map }));
    }
    fn form(g: *Gen) Error!*Model {
        if (g.faultDue()) return g.putFault();
        if (g.depth >= g.max_nest) return g.atom();
        g.depth += 1;
        defer g.depth -= 1;
        return switch (g.r.uintLessThan(u32, if (g.edn) 60 else 100)) {
            0...21 => g.atom(),
            22...29 => g.collection(.list, "(", ")"),
            30...36 => g.collection(.vector, "[", "]"),
            37...42 => g.collection(.map, "{", "}"),
            43...46 => g.collection(.set, "#{", "}"),
            47...51 => g.metadata(),
            52...55 => g.tagged(),
            56...59 => g.namespaced(),
            60...64 => g.prefix(.quote, "'"),
            65...68 => g.prefix(.syntax_quote, "`"),
            69...71 => g.prefix(.unquote, "~"),
            72...74 => g.prefix(.unquote_splicing, "~@"),
            75...78 => g.prefix(.deref, "@"),
            79...81 => g.prefix(.var_quote, "#'"),
            82...90 => if (g.in_fn) g.atom() else g.fnLiteral(),
            else => g.conditional(),
        };
    }
    fn program(g: *Gen, roots: u32) Error![]const *Model {
        var out: std.ArrayListUnmanaged(*Model) = .empty;
        if (g.chance(5)) try g.space("\u{2028}");
        for (0..roots) |_| {
            g.root = g.here();
            const n = out.items.len;
            const several = g.until_fault == null and g.fault == null and g.chance(20);
            if (several) {
                try g.items(&out, .seq, 1);
            } else {
                try g.blank();
                if (g.glue != .no) try g.space(" ");
                g.root = g.here();
                try out.append(g.a, try g.form());
            }
            std.debug.assert(g.open == 0);
            try g.cut();
            try g.pieces.append(g.a, .{ .start = g.root, .end = g.here(), .first = n, .count = out.items.len - n, .exact = !several });
        }
        try g.blank();
        return out.items;
    }
};

/// Line and column of a byte, counted from the start of the source.
fn lineCol(src: []const u8, at: u32) [2]u32 {
    var line: u32 = 1;
    var col: u32 = 1;
    for (src[0..at]) |c| {
        if (c == '\n') {
            line += 1;
            col = 1;
        } else col += 1;
    }
    return .{ line, col };
}
fn valueText(a: A, t: *const ast.Ast, id: ast.NodeId) ![]const u8 {
    return switch (t.node(id).tag) {
        .nil => "nil",
        .boolean => if (t.booleanValue(id)) "true" else "false",
        .integer => std.fmt.allocPrint(a, "I{d}", .{t.integerValue(id)}),
        .big_int => std.fmt.allocPrint(a, "B{s}", .{t.bigIntValue(id)}),
        .big_decimal => std.fmt.allocPrint(a, "M{s}", .{t.bigDecimalValue(id)}),
        .ratio => std.fmt.allocPrint(a, "R{d}/{d}", .{ t.ratioValue(id).numerator, t.ratioValue(id).denominator }),
        .float => if (std.math.isNan(t.floatValue(id))) "FNaN" else std.fmt.allocPrint(a, "F{x:0>16}", .{@as(u64, @bitCast(t.floatValue(id)))}),
        .character => std.fmt.allocPrint(a, "C{d}", .{t.characterValue(id)}),
        .string => std.fmt.allocPrint(a, "S{s}", .{t.stringValue(id)}),
        .regex => std.fmt.allocPrint(a, "X{s}", .{t.regexValue(id)}),
        .symbol => std.fmt.allocPrint(a, "Y{s}", .{t.symbolName(id)}),
        .keyword => std.fmt.allocPrint(a, "K{s}", .{t.keywordValue(id)}),
        .auto_keyword => std.fmt.allocPrint(a, "A{s}", .{t.keywordValue(id)}),
        else => "",
    };
}

const Check = struct {
    a: A,
    src: []const u8,
    what: []const u8 = "",

    fn fail(c: *Check, comptime fmt: []const u8, args: anytype) error{ Mismatch, OutOfMemory } {
        c.what = try std.fmt.allocPrint(c.a, fmt, args);
        return error.Mismatch;
    }
    /// `base` is where the parsed piece begins in the source of the model.
    fn tree(c: *Check, t: *const ast.Ast, id: ast.NodeId, m: *const Model, base: u32, how: []const u8) error{ Mismatch, OutOfMemory }!void {
        const n = t.node(id);
        if (n.tag != m.kind) return c.fail("kind {s}|{t}, expected {t} at {d}", .{ how, n.tag, m.kind, m.start });
        if (n.span.start + base != m.start or n.span.end + base != m.end)
            return c.fail("span {s} {t}|{d}-{d}, expected {d}-{d}", .{ how, m.kind, n.span.start + base, n.span.end + base, m.start, m.end });
        if (base == 0) {
            const s = lineCol(c.src, m.start);
            const e = lineCol(c.src, m.end);
            if (n.span.start_line != s[0] or n.span.start_col != s[1] or n.span.end_line != e[0] or n.span.end_col != e[1])
                return c.fail("line {s} {t}|{d}:{d}-{d}:{d}, expected {d}:{d}-{d}:{d}", .{ how, m.kind, n.span.start_line, n.span.start_col, n.span.end_line, n.span.end_col, s[0], s[1], e[0], e[1] });
        }
        const kids: []const ast.NodeId = switch (ast.payloadTable(n.tag)) {
            .ranges => t.children(id),
            else => &.{},
        };
        if (kids.len != m.kids.len) return c.fail("children {s} {t}|{d}, expected {d} at {d}", .{ how, m.kind, kids.len, m.kids.len, m.start });
        if (m.text.len > 0) {
            const got = try valueText(c.a, t, id);
            if (!std.mem.eql(u8, got, m.text)) return c.fail("value {s} {t}|{s}, expected {s}", .{ how, m.kind, got, m.text });
        }
        for (kids, m.kids) |k, mk| try c.tree(t, k, mk, base, how);
    }
    fn all(c: *Check, roots: []const *Model, opts: Options, how: []const u8) !void {
        var p = try Parser.init(c.a, c.src, opts);
        const t = p.parseAllAst() catch |e| {
            const d = p.diag orelse return c.fail("error {s}|{t} without a diagnostic", .{ how, e });
            return c.fail("error {s}|{t} {s} at {d}:{d} {s}", .{ how, e, d.msg orelse "-", d.line, d.col, d.lexeme[0..@min(30, d.lexeme.len)] });
        };
        if (t.roots().len != roots.len) return c.fail("roots {s}|{d}, expected {d}", .{ how, t.roots().len, roots.len });
        for (t.roots(), roots) |r, m| try c.tree(&t, r, m, 0, how);
        try c.pointers(&t, opts.borrow_source);
    }
    fn inside(c: *Check, s: []const u8) bool {
        return s.len > 0 and @intFromPtr(s.ptr) >= @intFromPtr(c.src.ptr) and @intFromPtr(s.ptr) < @intFromPtr(c.src.ptr) + c.src.len;
    }
    /// Without `borrow_source` nothing points into the source; with it the
    /// names written there do, and so do strings without an escape.
    fn pointers(c: *Check, t: *const ast.Ast, borrow: bool) !void {
        for (0..t.nodes.items.len) |i| {
            const id: ast.NodeId = @intCast(i);
            const n = t.node(id);
            const s, const written = switch (n.tag) {
                .symbol => .{ t.symbolName(id), std.mem.eql(u8, t.symbolName(id), c.src[n.span.start..n.span.end]) },
                .keyword => .{ t.keywordValue(id), true },
                .string => .{ t.stringValue(id), std.mem.indexOfScalar(u8, c.src[n.span.start..n.span.end], '\\') == null },
                .regex => .{ t.regexValue(id), true },
                else => continue,
            };
            if (s.len == 0) continue;
            if (!borrow and c.inside(s)) return c.fail("pointer copy {t}|into the source: {s}", .{ n.tag, s });
            if (borrow and written and !c.inside(s)) return c.fail("pointer borrow {t}|not into the source: {s}", .{ n.tag, s });
        }
    }
};
fn find(m: *const Model, at: u32) ?*const Model {
    if (m.start == at) return m;
    for (m.kids) |k| if (find(k, at)) |x| return x;
    return null;
}

pub const Failure = struct { class: []const u8, detail: []const u8, src: []const u8, seed: u64, case: u64 };

/// One case. Returns the failure, in `a`, or null.
pub fn case(a: A, seed: u64, index: u64, stats: *Stats) !?Failure {
    var prng = std.Random.DefaultPrng.init(seed ^ (index *% 0x9E3779B97F4A7C15));
    const r = prng.random();
    const faulty = index % 2 == 1;
    const nest: u32 = 1 + @as(u32, @intCast(index / 2 % 6));
    var g: Gen = .{ .a = a, .r = r, .edn = index % 5 == 0, .stats = stats, .max_nest = nest };
    if (faulty) g.until_fault = r.uintLessThan(u32, 1 + nest * 3);
    const roots = try g.program(1 + r.uintLessThan(u32, 3));
    const src = g.src.items;
    stats.cases += 1;
    var c: Check = .{ .a = a, .src = src };
    (if (g.fault) |f| checkFault(&c, f, g.edn, stats) else checkTree(&c, &g, roots, stats)) catch |e| switch (e) {
        error.Mismatch => {
            const bar = std.mem.indexOfScalar(u8, c.what, '|') orelse c.what.len;
            return .{ .class = c.what[0..bar], .detail = c.what[@min(bar + 1, c.what.len)..], .src = src, .seed = seed, .case = index };
        },
        else => return e,
    };
    return null;
}
fn checkTree(c: *Check, g: *Gen, roots: []const *Model, stats: *Stats) !void {
    const a = c.a;
    try c.all(roots, .{}, "copy");
    try c.all(roots, .{ .borrow_source = true }, "borrow");
    if (g.edn) {
        stats.edn += 1;
        try c.all(roots, .{ .dialect = .edn, .read_cond = .reject }, "edn");
    }
    // Each root alone, as a reader of a stream parses it.
    for (g.pieces.items) |x| {
        var p = try Parser.init(a, c.src[x.start..x.end], .{ .fn_id_base = x.start });
        const t = p.parseAllAst() catch |e| return c.fail("piece|{t} at {d}", .{ e, x.start });
        if (t.roots().len != x.count) return c.fail("piece roots|{d}, expected {d}", .{ t.roots().len, x.count });
        for (t.roots(), roots[x.first..][0..x.count]) |id, m| try c.tree(&t, id, m, x.start, "piece");
        if (x.exact and p.consumedEnd() != x.end - x.start) return c.fail("consumedEnd|{d}, expected {d}", .{ p.consumedEnd(), x.end - x.start });
    }
    {
        var p = try Parser.init(a, c.src, .{});
        const t = try p.parseAllAst();
        for (t.roots(), roots) |id, m| for (m.start..m.end) |at| {
            const want = find(m, @intCast(at));
            const got = t.nodeStartingAt(id, @intCast(at));
            if (want == null and got == null) continue;
            const in_fn = insideFn(m, @intCast(at), c.src);
            const how = if (in_fn) "place in #()" else "place";
            if (want == null) return c.fail("{s}|{t} at {d}, expected none", .{ how, t.node(got.?.id).tag, at });
            if (got == null) return c.fail("{s}|none at {d}, expected {t}", .{ how, at, want.?.kind });
            const n = t.node(got.?.id);
            if (n.tag != want.?.kind or n.span.end != want.?.end) return c.fail("{s}|{t}-{d} at {d}, expected {t}-{d}", .{ how, n.tag, n.span.end, at, want.?.kind, want.?.end });
        };
    }
    // Cut short.
    for (0..@min(8, g.cuts.items.len)) |_| {
        const x = g.cuts.items[g.r.uintLessThan(usize, g.cuts.items.len)];
        stats.cuts += 1;
        var p = try Parser.init(a, c.src[0..x.at], .{});
        if (p.parseAllAst()) |_| {
            if (x.open) return c.fail("cut read|{d} bytes are read, expected an error", .{x.at});
        } else |e| {
            if (!x.open) return c.fail("cut error|{t} after {d} bytes, expected none", .{ e, x.at });
            if (!p.failedAtEnd()) return c.fail("cut end|failedAtEnd() is false after {d} bytes", .{x.at});
        }
    }
}
fn insideFn(m: *const Model, at: u32, src: []const u8) bool {
    if (at <= m.start or at >= m.end) return false;
    if (m.kind == .list and src[m.start] == '#') return true;
    for (m.kids) |k| if (insideFn(k, at, src)) return true;
    return false;
}
fn checkFault(c: *Check, f: Expected, edn: bool, stats: *Stats) !void {
    stats.faults += 1;
    const at = lineCol(c.src, f.at);
    for ([_]Options{ .{}, .{ .borrow_source = true }, .{ .dialect = .edn, .read_cond = .reject } }, 0..) |opts, i| {
        if (i == 2 and !edn) break;
        var p = try Parser.init(c.a, c.src, opts);
        if (p.parseAllAst()) |_| return c.fail("fault read|{s} is read, expected {s}", .{ c.src[f.form..@min(c.src.len, f.form + 30)], f.msg }) else |_| {}
        const d = p.diag orelse return c.fail("fault|no diagnostic", .{});
        var w: std.Io.Writer.Allocating = .init(c.a);
        if (d.msg != null) d.writeMessage(&w.writer) catch return error.OutOfMemory;
        if (!std.mem.eql(u8, w.written(), f.msg)) return c.fail("fault message|{s}, expected {s}", .{ w.written(), f.msg });
        if (d.line != at[0] or d.col != at[1]) return c.fail("fault place|{s} at {d}:{d}, expected {d}:{d}", .{ f.msg, d.line, d.col, at[0], at[1] });
        if (f.lex) |x| if (!std.mem.eql(u8, d.lexeme, x)) return c.fail("fault lexeme|{s}, expected {s}", .{ d.lexeme, x });
        if (p.failedAtEnd()) return c.fail("fault end|failedAtEnd() is true for {s}", .{f.msg});
        // A reader that stopped at the end of an odd map or at a repeated key.
        if (f.first != null or std.mem.startsWith(u8, f.msg, "Map literal")) {
            var q = try Parser.init(c.a, c.src, opts);
            const again: u32 = @intCast(std.mem.indexOfScalar(u32, q.tape.starts[0..], f.at) orelse return c.fail("resume at key|no token at {d}", .{f.at}));
            const found = if (f.first) |x| try q.firstErrorAt(.{ .repeat = .{ .first = @intCast(std.mem.indexOfScalar(u32, q.tape.starts[0..], x).?), .again = again, .depth = 0 } }) else try q.firstErrorAt(.{ .odd_map = again });
            if (!found) return c.fail("resume at key|false, expected {s}", .{f.msg});
            const e = q.diag.?;
            if (e.line != d.line or e.col != d.col or e.pos != d.pos or !std.mem.eql(u8, e.lexeme, d.lexeme) or !std.mem.eql(u8, e.msg.?, d.msg.?))
                return c.fail("resume at key|{s} at {d}:{d}, the whole parse {s} at {d}:{d}", .{ e.msg.?, e.line, e.col, d.msg.?, d.line, d.col });
        }
        // The same from the root and from the form that hold the fault.
        for ([_]u32{ f.root, f.form }, 0..) |from, k| {
            var q = try Parser.init(c.a, c.src, opts);
            const tok = std.mem.indexOfScalar(u32, q.tape.starts[0..], from) orelse continue;
            const how = if (f.splice and c.src[from] == '#' and c.src[from + 1] == '?') "resume at #?@" else if (k == 0) "resume at root" else if (f.in_fn) "resume at form in #()" else "resume at form";
            if (!try q.firstErrorAt(.{ .form = .{ .tok = @intCast(tok), .depth = 0 } })) {
                // The place decides: a `#?@`, or a `#(` or `%…` before the error.
                const read = c.src[from..@min(c.src.len, f.at + 2)];
                if (from == f.form and f.splice) continue;
                if (std.mem.indexOf(u8, read, "#(") != null or std.mem.indexOfScalar(u8, read, '%') != null) continue;
                return c.fail("{s}|false, expected {s}", .{ how, f.msg });
            }
            stats.resumed += 1;
            const e = q.diag.?;
            if (e.line != d.line or e.col != d.col or e.err != d.err or !std.mem.eql(u8, e.lexeme, d.lexeme) or e.pos != d.pos or
                !std.mem.eql(u8, e.msg orelse "", d.msg orelse "")) return c.fail("{s}|{s} at {d}:{d}, the whole parse {s} at {d}:{d}", .{ how, e.msg orelse "-", e.line, e.col, d.msg orelse "-", d.line, d.col });
        }
    }
}

test "simulation: random programs and faults read as the model says" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var stats: Stats = .{};
    for ([_]u64{ 1, 2 }) |seed| for (0..1500) |i| {
        _ = arena.reset(.retain_capacity);
        const f = try case(arena.allocator(), seed, i, &stats) orelse continue;
        std.debug.print("seed {d} case {d}: {s}: {s}\n{s}\n", .{ f.seed, f.case, f.class, f.detail, f.src });
        return error.SimulationFailed;
    };
    // What the cases must have covered to mean anything.
    try std.testing.expect(stats.faults > 900 and stats.cuts > 8000 and stats.edn > 300 and stats.resumed > 1500);
    for (std.enums.values(Gap)) |gap| try std.testing.expect(stats.gaps.get(gap) > 100);
}
