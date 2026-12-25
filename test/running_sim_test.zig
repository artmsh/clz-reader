//! Seeded, model-based simulation of how source is read (docs/qa/running.md, F-5, F-8, F-9, F-21, F-26 to F-29, F-31
//! to F-33, F-37, F-39, F-43 to F-45).
//!
//! The generator writes a source together with what a reader must make of it: the forms, where each starts and ends,
//! after how many bytes it must have been returned, the first error, and where reading goes on after it. That model is
//! Clojure's reader as docs/features.md describes it and was held against Clojure 1.12.8 over 10,000 cases; nothing in
//! it comes from this repository's code. What is known to differ today is left out by a flag of `Gaps` each.
//!
//! Each case is read whole, as a stream a byte at a time, as a stream in random chunks with a tracker that was used and
//! reset, whose memory fails once and which is reset and goes on from the last form read, and by the parallel tape and
//! parse. On a difference the seed and the shortest case that still shows it are printed.
//!
//! `CLZ_SIM_SEED=S CLZ_SIM_CASES=N` runs N cases of the seeds from S on instead of the fixed ones.
const std = @import("std");
const reader = @import("clz_reader");
const st = @import("stream_lib.zig");
const os = @import("os_lib.zig");
const parser = reader.parser;
const A = std.mem.Allocator;
const Out = std.ArrayListUnmanaged(u8);
const Dialect = parser.Dialect;
const Event = st.Event;

/// What the reader is known to do otherwise. Each is left out of the cases while its flag is false; the change that
/// mends it removes the flag.
const Gaps = struct {
    /// R39: a `FormSkip` does not know `Options.features`, so a caller's feature is not generated in what is skipped.
    caller_feature_in_skip: bool = false,
    /// R1: a discard or an empty conditional where a `#?(` expects a feature or a form.
    nothing_in_conditional: bool = false,
    /// R42: `Feed.end` after an error may lie past the blanks after the token at fault.
    end_past_blanks: bool = false,
};

pub const Stats = struct {
    cases: u64 = 0,
    edn: u64 = 0,
    bytes: u64 = 0,
    forms: u64 = 0,
    errors_top: u64 = 0,
    errors_inside: u64 = 0,
    cut: u64 = 0,
    deep_read: u64 = 0,
    deep_refused: u64 = 0,
    conds: u64 = 0,
    empty_conds: u64 = 0,
    splices: u64 = 0,
    top_splices: u64 = 0,
    discards: u64 = 0,
    metas: u64 = 0,
    prefixes: u64 = 0,
    tags: u64 = 0,
    fns: u64 = 0,
    maps: u64 = 0,
    ns_maps: u64 = 0,
    sets: u64 = 0,
    wide_spaces: u64 = 0,
    long_names: u64 = 0,
    deep_unmatched: u64 = 0,
    chunks: u64 = 0,
    ooms: u64 = 0,
    parallel: u64 = 0,

    pub fn print(s: Stats) void {
        inline for (@typeInfo(Stats).@"struct".field_names) |f| std.debug.print("{s} {d}  ", .{ f, @field(s, f) });
        std.debug.print("\n", .{});
    }
};

const Atom = struct { s: []const u8, t: []const u8, edn: bool = true, closed: bool = false };
const syms = [_]Atom{
    .{ .s = "a", .t = "Sa" },
    .{ .s = "b1", .t = "Sb1" },
    .{ .s = "foo/bar", .t = "Sfoo/bar" },
    .{ .s = "+", .t = "S+" },
    .{ .s = "-", .t = "S-" },
    .{ .s = "-a", .t = "S-a" },
    .{ .s = "a.b", .t = "Sa.b" },
    .{ .s = "x'", .t = "Sx'" },
    .{ .s = "x#", .t = "Sx#" },
    .{ .s = "nil?", .t = "Snil?" },
    .{ .s = "\xc3\xa9", .t = "S\xc3\xa9" },
    .{ .s = "\xe6\x97\xa5", .t = "S\xe6\x97\xa5" },
    .{ .s = "/", .t = "S/" },
};
const keys = [_]Atom{ .{ .s = ":a", .t = "Ka" }, .{ .s = ":b/c", .t = "Kb/c" }, .{ .s = ":d", .t = "Kd" }, .{ .s = "::k", .t = "Kuser/k", .edn = false } };
const strings = [_]Atom{
    .{ .s = "\"\"", .t = "T", .closed = true },
    .{ .s = "\"a b\"", .t = "T612062", .closed = true },
    .{ .s = "\"\\\"\"", .t = "T22", .closed = true },
    .{ .s = "\"(;\"", .t = "T283b", .closed = true },
    .{ .s = "\"a\nb\"", .t = "T610a62", .closed = true },
    .{ .s = "\"\\\\\"", .t = "T5c", .closed = true },
    .{ .s = "\"\\n]\"", .t = "T0a5d", .closed = true },
    .{ .s = "\"\xe3\x80\x80\"", .t = "Te38080", .closed = true },
};
const others = [_]Atom{
    .{ .s = "nil", .t = "nil" },
    .{ .s = "true", .t = "true" },
    .{ .s = "false", .t = "false" },
    .{ .s = "0", .t = "I0" },
    .{ .s = "-1", .t = "I-1" },
    .{ .s = "+5", .t = "I5" },
    .{ .s = "0x1F", .t = "I31" },
    .{ .s = "017", .t = "I15" },
    .{ .s = "2r101", .t = "I5" },
    .{ .s = "12345678901234567890", .t = "I12345678901234567890" },
    .{ .s = "7N", .t = "I7" },
    .{ .s = "1.5", .t = "F3ff8000000000000" },
    .{ .s = "-0.0", .t = "F8000000000000000" },
    .{ .s = "##Inf", .t = "F7ff0000000000000" },
    .{ .s = "##NaN", .t = "FNaN" },
    .{ .s = "1.50M", .t = "M15e-1" },
    .{ .s = "2/4", .t = "R1/2" },
    .{ .s = "4/2", .t = "I2" },
    .{ .s = "\\a", .t = "C97" },
    .{ .s = "\\newline", .t = "C10" },
    .{ .s = "\\(", .t = "C40" },
    .{ .s = "\\\"", .t = "C34" },
    .{ .s = "\\;", .t = "C59" },
    .{ .s = "\\\\", .t = "C92" },
    .{ .s = "\\o101", .t = "C65" },
    .{ .s = "\\\xc3\xa9", .t = "C233" },
    .{ .s = "#\"[(]\"", .t = "X[(]", .edn = false, .closed = true },
    .{ .s = "#\"a\\\\\"", .t = "Xa\\\\", .edn = false, .closed = true },
};
/// Keys of a #:n{} map, with the text of the qualified key.
const ns_keys = [_]Atom{ .{ .s = ":a", .t = "Kn/a" }, .{ .s = ":b", .t = "Kn/b" }, .{ .s = ":_/z", .t = "Kz" }, .{ .s = ":q/r", .t = "Kq/r" }, .{ .s = "x", .t = "Sn/x" }, .{ .s = "_/y", .t = "Sy" }, .{ .s = "5", .t = "I5" }, .{ .s = "\"s\"", .t = "T73", .closed = true } };

/// A malformed form at top level: the offset of the token at fault. Reading
/// goes on right after the text.
const Bad = struct { s: []const u8, at: u32 = 0, closed: bool = false, only: ?Dialect = null };
const bads = [_]Bad{
    .{ .s = "08" },
    .{ .s = "1x" },
    .{ .s = "a/" },
    .{ .s = ":a:" },
    .{ .s = "\\ab" },
    .{ .s = "##Foo" },
    .{ .s = ")", .closed = true },
    .{ .s = "]", .closed = true },
    .{ .s = "}", .closed = true },
    .{ .s = "{:a}", .at = 3, .closed = true },
    .{ .s = "{:a 1 :a 2}", .at = 6, .closed = true },
    .{ .s = "#{a a}", .at = 4, .closed = true },
    .{ .s = "#:n 1", .at = 4 },
    .{ .s = "^:m 1", .at = 4 },
    .{ .s = "^1", .at = 1 },
    .{ .s = "(a ]", .at = 3, .closed = true },
    .{ .s = "[a {b )", .at = 6, .closed = true },
    .{ .s = "#{#t 1 #t 1}", .at = 7, .closed = true },
    .{ .s = "'08", .at = 1, .only = .source },
    .{ .s = "'^:a @08", .at = 6, .only = .source },
    .{ .s = "')", .at = 1, .closed = true, .only = .source },
    // Two forms of the source dialect, one number of EDN.
    .{ .s = "1'a", .only = .edn },
    .{ .s = "5%", .only = .edn },
};
const inner_bads = [_][]const u8{ "08", "1x", "a/", ":a:", "\\ab", "##Foo" };
const spaces = [_][]const u8{ " ", " ", " ", "\n", ",", "\r\n", "\t", " \n ", "\xe3\x80\x80", "\xe2\x80\xa8" };
const comments = [_][]const u8{ "; c\n", ";\")[\n", ";\n" };
const Wrap = struct { o: []const u8, first: u32, c: []const u8, src: bool = false };
/// An opener, the length of its first token, its closer.
const wraps = [_]Wrap{ .{ .o = "(", .first = 1, .c = ")" }, .{ .o = "[", .first = 1, .c = "]" }, .{ .o = "#{", .first = 2, .c = "}" }, .{ .o = "{1 ", .first = 1, .c = "}" }, .{ .o = "#t ", .first = 3, .c = "" }, .{ .o = "'", .first = 1, .c = "", .src = true }, .{ .o = "@", .first = 1, .c = "", .src = true }, .{ .o = "#_", .first = 2, .c = " 0" }, .{ .o = "^:a [", .first = 1, .c = "]" } };

const Form = struct { start: u32, text: []const u8, closed: bool, metable: bool = false };
const Fn = struct { max: u32 = 0, rest: bool = false };
const Mark = struct { len: usize, cuts: usize, tail: bool, bad: ?[2]u32, f: Fn };
const Error = error{OutOfMemory};

const Gen = struct {
    a: A,
    r: std.Random,
    d: Dialect,
    gaps: Gaps,
    bb: bool,
    stats: *Stats,
    o: Out = .empty,
    /// Ends of tokens so far.
    cuts: std.ArrayListUnmanaged(u32) = .empty,
    /// The last token goes on with the next byte, unless that ends it.
    tail: bool = false,
    want_bad: bool = false,
    bad: ?[2]u32 = null,
    f: ?*Fn = null,
    /// Inside a discarded form or an inactive branch: no parameters there.
    quiet: u32 = 0,
    /// Inside a form refused for its depth.
    refused: bool = false,

    fn pick(g: *Gen, n: usize) usize {
        return g.r.uintLessThan(usize, n);
    }

    fn one(g: *Gen, comptime T: type, list: []const T) T {
        return list[g.pick(list.len)];
    }

    /// Writes a token, after a space where it would run into the last one.
    fn tok(g: *Gen, s: []const u8, tail: bool) Error!u32 {
        const c = s[0];
        const ends = std.mem.indexOfScalar(u8, "()[]{}\"", c) != null or
            (std.mem.indexOfScalar(u8, "^@", c) != null and g.tail and g.pick(2) == 0);
        if ((g.tail and !ends) or (c == '@' and g.o.items.len != 0 and g.o.items[g.o.items.len - 1] == '~')) try g.o.append(g.a, ' ');
        const start: u32 = @intCast(g.o.items.len);
        try g.o.appendSlice(g.a, s);
        g.tail = tail;
        try g.cuts.append(g.a, @intCast(g.o.items.len));
        return start;
    }

    fn mark(g: *Gen) Mark {
        return .{ .len = g.o.items.len, .cuts = g.cuts.items.len, .tail = g.tail, .bad = g.bad, .f = if (g.f) |f| f.* else .{} };
    }

    fn back(g: *Gen, m: Mark) void {
        g.o.items.len = m.len;
        g.cuts.items.len = m.cuts;
        g.tail = m.tail;
        g.bad = m.bad;
        if (g.f) |f| f.* = m.f;
    }

    /// Whitespace and comments.
    fn space(g: *Gen) Error!void {
        while (g.pick(3) == 0) {
            const s = if (g.pick(5) == 0) g.one([]const u8, &comments) else g.one([]const u8, &spaces);
            if (s.len == 3 and s[0] > 0x7f) g.stats.wide_spaces += 1;
            try g.o.appendSlice(g.a, s);
            g.tail = false;
        }
    }

    /// What reads as nothing.
    fn gap(g: *Gen, depth: u32) Error!void {
        try g.space();
        while (depth > 0 and g.pick(10) == 0) {
            g.quiet += 1;
            defer g.quiet -= 1;
            const want = g.want_bad;
            g.want_bad = false;
            defer g.want_bad = want;
            if (g.d == .source and g.pick(2) == 0) {
                try g.emptyCond(depth - 1);
            } else {
                g.stats.discards += 1;
                _ = try g.tok("#_", false);
                try g.gap(depth - 1);
                _ = try g.form(depth - 1);
            }
            try g.space();
        }
    }

    const active = [_][]const u8{ ":clj", ":default" };
    const inactive = [_][]const u8{ ":cljs", ":cljr", ":x/y" };

    fn feature(g: *Gen, on: bool) []const u8 {
        if (on) return if (g.bb and (g.gaps.caller_feature_in_skip or !g.refused) and g.pick(3) == 0) ":bb" else g.one([]const u8, &active);
        return if (!g.bb and g.pick(4) == 0) ":bb" else g.one([]const u8, &inactive);
    }

    fn branch(g: *Gen, depth: u32, name: []const u8) Error!Form {
        try if (g.gaps.nothing_in_conditional) g.gap(depth) else g.space();
        _ = try g.tok(name, true);
        try if (g.gaps.nothing_in_conditional) g.gap(depth) else g.space();
        return g.form(depth);
    }

    fn off(g: *Gen, depth: u32, name: []const u8) Error!void {
        g.quiet += 1;
        defer g.quiet -= 1;
        const want = g.want_bad;
        g.want_bad = false;
        defer g.want_bad = want;
        _ = try g.branch(depth, name);
    }

    fn emptyCond(g: *Gen, depth: u32) Error!void {
        g.stats.empty_conds += 1;
        _ = try g.tok("#?", false);
        _ = try g.tok("(", false);
        for (0..g.pick(3)) |_| try g.off(depth, g.feature(false));
        try g.space();
        _ = try g.tok(")", false);
    }

    fn cond(g: *Gen, depth: u32) Error!Form {
        g.stats.conds += 1;
        _ = try g.tok("#?", false);
        _ = try g.tok("(", false);
        for (0..g.pick(2)) |_| try g.off(depth, g.feature(false));
        var got = try g.branch(depth, g.feature(true));
        for (0..g.pick(2)) |_| try g.off(depth, g.feature(g.pick(2) == 0));
        try g.space();
        _ = try g.tok(")", false);
        got.closed = true;
        return got;
    }

    /// The forms of a collection up to its closer, each followed by a space.
    fn elements(g: *Gen, depth: u32, closer: []const u8) Error![]const u8 {
        var t: Out = .empty;
        for (0..g.pick(4)) |_| {
            try g.gap(depth);
            if (g.d == .source and depth > 0 and g.pick(12) == 0) {
                g.stats.splices += 1;
                _ = try g.tok("#?@", false);
                _ = try g.tok("(", false);
                try g.space();
                _ = try g.tok(g.feature(true), true);
                try g.space();
                _ = try g.tok("[", false);
                try t.appendSlice(g.a, try g.elements(depth - 1, "]"));
                try g.space();
                _ = try g.tok(")", false);
                continue;
            }
            try t.appendSlice(g.a, (try g.form(depth)).text);
            try t.append(g.a, ' ');
        }
        try g.gap(depth);
        _ = try g.tok(closer, false);
        return t.items;
    }

    fn canon(g: *Gen, t: []const u8) Error![]const u8 {
        const c = try g.a.dupe(u8, t);
        for (c) |*x| x.* = switch (x.*) {
            '(' => '[',
            ')' => ']',
            else => x.*,
        };
        return c;
    }

    /// Map or set; no two keys that Clojure might call equal.
    fn keyed(g: *Gen, depth: u32, map: bool, table: ?[]const Atom) Error![]const u8 {
        var parts: std.ArrayListUnmanaged([]const u8) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (0..g.pick(5)) |_| {
            const m = g.mark();
            try g.gap(depth);
            const k = if (table) |t| blk: {
                const x = g.one(Atom, t);
                break :blk Form{ .start = try g.tok(x.s, !x.closed), .text = x.t, .closed = x.closed };
            } else try g.form(depth);
            if ((try seen.getOrPut(g.a, try g.canon(k.text))).found_existing) {
                g.back(m);
                continue;
            }
            if (!map) {
                try parts.append(g.a, k.text);
                continue;
            }
            try g.gap(depth);
            const v = try g.form(depth);
            try parts.append(g.a, try std.fmt.allocPrint(g.a, "{s} {s}", .{ k.text, v.text }));
        }
        try g.gap(depth);
        _ = try g.tok("}", false);
        std.mem.sort([]const u8, parts.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.less);
        var t: Out = .empty;
        try t.appendSlice(g.a, if (map) "{" else "#{");
        for (parts.items) |p| try t.print(g.a, "{s},", .{p});
        try t.append(g.a, '}');
        return t.items;
    }

    fn atom(g: *Gen) Error!Form {
        if (g.want_bad and g.bad == null and g.pick(3) == 0) {
            const s = g.one([]const u8, &inner_bads);
            const start = try g.tok(s, true);
            g.bad = .{ start, @intCast(g.o.items.len) };
            return .{ .start = start, .text = "?", .closed = false, .metable = true };
        }
        if (g.f) |f| if (g.quiet == 0 and g.pick(3) == 0) {
            const n = g.pick(4);
            if (n == 3) f.rest = true else f.max = @max(f.max, @as(u32, @intCast(@max(n, 1))));
            const s = ([_][]const u8{ "%", "%1", "%2", "%&" })[n];
            const t = ([_][]const u8{ "Sp1#", "Sp1#", "Sp2#", "Srest#" })[n];
            return .{ .start = try g.tok(s, true), .text = t, .closed = false, .metable = false };
        };
        if (g.pick(40) == 0) return g.longName();
        while (true) {
            const k = g.pick(10);
            const x = switch (k) {
                0...3 => g.one(Atom, &syms),
                4, 5 => g.one(Atom, &keys),
                6 => g.one(Atom, &strings),
                else => g.one(Atom, &others),
            };
            if (g.d == .edn and !x.edn) continue;
            return .{ .start = try g.tok(x.s, !x.closed), .text = x.t, .closed = x.closed, .metable = k <= 3 };
        }
    }

    /// A name longer than what a skip holds of one, and often of the length
    /// at which the space right after it is cut in two there.
    fn longName(g: *Gen) Error!Form {
        g.stats.long_names += 1;
        const n = if (g.pick(2) == 0) 60 + g.pick(8) else 40 + g.pick(120);
        const s = try g.a.alloc(u8, n);
        const two = n % 2 == 0 and g.pick(2) == 0;
        for (s, 0..) |*c, i| c.* = if (two) "\xc3\xa9"[i % 2] else 'n';
        const start = try g.tok(s, true);
        if (g.refused and g.pick(2) == 0) {
            g.stats.wide_spaces += 1;
            try g.o.appendSlice(g.a, "\xe3\x80\x80");
            g.tail = false;
        }
        return .{ .start = start, .text = try std.fmt.allocPrint(g.a, "S{s}", .{s}), .closed = false, .metable = true };
    }

    fn collection(g: *Gen, depth: u32) Error!Form {
        const k = g.pick(if (g.d == .edn) 5 else 7);
        switch (k) {
            0 => {
                const start = try g.tok("(", false);
                return .{ .start = start, .text = try std.fmt.allocPrint(g.a, "({s})", .{try g.elements(depth, ")")}), .closed = true, .metable = true };
            },
            1 => {
                const start = try g.tok("[", false);
                return .{ .start = start, .text = try std.fmt.allocPrint(g.a, "[{s}]", .{try g.elements(depth, "]")}), .closed = true, .metable = true };
            },
            2 => {
                g.stats.maps += 1;
                const start = try g.tok("{", false);
                return .{ .start = start, .text = try g.keyed(depth, true, null), .closed = true, .metable = true };
            },
            3 => {
                g.stats.sets += 1;
                const start = try g.tok("#{", false);
                return .{ .start = start, .text = try g.keyed(depth, false, null), .closed = true, .metable = true };
            },
            4 => {
                g.stats.ns_maps += 1;
                const start = try g.tok("#:n", false);
                if (g.pick(3) == 0) try g.o.append(g.a, ' ');
                _ = try g.tok("{", false);
                return .{ .start = start, .text = try g.keyed(depth, true, &ns_keys), .closed = true, .metable = true };
            },
            else => {
                if (g.f != null) return g.atom();
                g.stats.fns += 1;
                var f: Fn = .{};
                const quiet = g.quiet;
                g.quiet = 0;
                g.f = &f;
                defer {
                    g.f = null;
                    g.quiet = quiet;
                }
                const start = try g.tok("#(", false);
                const body = try g.elements(depth, ")");
                var t: Out = .empty;
                try t.appendSlice(g.a, "(Sfn* [");
                for (1..f.max + 1) |i| try t.print(g.a, "Sp{d}# ", .{i});
                if (f.rest) try t.appendSlice(g.a, "S& Srest# ");
                try t.print(g.a, "] ({s}) )", .{body});
                return .{ .start = start, .text = t.items, .closed = true, .metable = true };
            },
        }
    }

    fn form(g: *Gen, depth: u32) Error!Form {
        if (depth == 0) return g.atom();
        return switch (g.pick(16)) {
            0...5 => g.atom(),
            6...9 => g.collection(depth - 1),
            10, 11 => {
                if (g.d == .edn) return g.collection(depth - 1);
                g.stats.prefixes += 1;
                const Prefix = struct { s: []const u8, t: []const u8 };
                const ps = [_]Prefix{ .{ .s = "'", .t = "quote" }, .{ .s = "@", .t = "clojure.core/deref" }, .{ .s = "#'", .t = "var" }, .{ .s = "~", .t = "clojure.core/unquote" }, .{ .s = "~@", .t = "clojure.core/unquote-splicing" } };
                const p = g.one(Prefix, &ps);
                const start = try g.tok(p.s, false);
                try g.gap(depth - 1);
                const x = try g.form(depth - 1);
                return .{ .start = start, .text = try std.fmt.allocPrint(g.a, "(S{s} {s} )", .{ p.t, x.text }), .closed = x.closed, .metable = true };
            },
            12, 13 => {
                g.stats.metas += 1;
                const start = try g.tok("^", false);
                try g.gap(depth - 1);
                const want = g.want_bad;
                g.want_bad = false;
                switch (g.pick(if (g.d == .edn) 4 else 5)) {
                    0, 1 => _ = try g.tok(g.one(Atom, keys[0..3]).s, true),
                    2 => _ = try g.tok(g.one(Atom, &syms).s, true),
                    3 => _ = try g.tok(g.one(Atom, &strings).s, false),
                    else => {
                        _ = try g.tok("[", false);
                        _ = try g.elements(0, "]");
                    },
                }
                g.want_bad = want;
                try g.gap(depth - 1);
                while (true) {
                    const m = g.mark();
                    const x = try g.form(depth - 1);
                    if (x.metable) return .{ .start = start, .text = x.text, .closed = x.closed, .metable = true };
                    g.back(m);
                }
            },
            14 => {
                g.stats.tags += 1;
                const tag = if (g.pick(2) == 0) "#t" else "#my/tag";
                const start = try g.tok(tag, true);
                try g.gap(depth - 1);
                const x = try g.form(depth - 1);
                return .{ .start = start, .text = try std.fmt.allocPrint(g.a, "{s} {s}", .{ tag, x.text }), .closed = x.closed };
            },
            else => {
                if (g.d == .edn) return g.atom();
                if (g.f == null and g.pick(3) == 0) {
                    const start = try g.tok("\x60", false);
                    try g.gap(depth - 1);
                    const x = try g.form(depth - 1);
                    return .{ .start = start, .text = "SQ", .closed = x.closed };
                }
                return g.cond(depth - 1);
            },
        };
    }
};

const Case = struct { src: []const u8, want: []const Event, opts: parser.Options, stop_after_error: bool };

/// How far a case is cut down: items kept, and the depth of their forms.
const Plan = struct { seed: u64, items: []const u64, depth: u32, cut: bool };

fn build(a: A, plan: Plan, gaps: Gaps, stats: *Stats) Error!Case {
    var prng = std.Random.DefaultPrng.init(plan.seed);
    const r = prng.random();
    const d: Dialect = if (r.uintLessThan(u32, 3) == 0) .edn else .source;
    const bb = r.boolean();
    const cut = plan.cut and r.uintLessThan(u32, 4) == 0;
    var g: Gen = .{ .a = a, .r = r, .d = d, .gaps = gaps, .bb = bb, .stats = stats };
    var want: std.ArrayListUnmanaged(Event) = .empty;
    var closed: std.ArrayListUnmanaged(bool) = .empty;
    var stop = false;
    for (plan.items, 0..) |seed, i| {
        prng = std.Random.DefaultPrng.init(seed);
        const last = i + 1 == plan.items.len;
        try g.gap(plan.depth);
        const kind = g.pick(20);
        if (kind == 0 and !(last and cut)) {
            const b = g.one(Bad, &bads);
            if (b.only) |only| if (only != d) continue;
            stats.errors_top += 1;
            const start = try g.tok(b.s, !b.closed);
            try want.append(a, .{ .kind = .err, .start = start + b.at, .end = @intCast(g.o.items.len) });
            try closed.append(a, b.closed);
            continue;
        }
        if (kind == 1 and !(last and cut)) {
            try deep(&g, &want, &closed);
            continue;
        }
        if (kind == 2 and d == .source and !(last and cut)) {
            stats.top_splices += 1;
            _ = try g.tok("#?@", false);
            _ = try g.tok("(", false);
            _ = try g.tok(g.feature(true), true);
            _ = try g.tok("[", false);
            const from = want.items.len;
            for (0..g.pick(3)) |_| {
                try g.gap(1);
                const x = try g.form(plan.depth);
                try want.append(a, .{ .kind = .form, .start = x.start, .end = 0, .text = x.text });
                try closed.append(a, true);
            }
            _ = try g.tok("]", false);
            _ = try g.tok(")", false);
            for (want.items[from..]) |*e| e.end = @intCast(g.o.items.len);
            continue;
        }
        g.want_bad = kind == 3 and last;
        g.bad = null;
        g.cuts.clearRetainingCapacity();
        const x = try g.form(plan.depth);
        g.want_bad = false;
        const end: u32 = @intCast(g.o.items.len);
        if (g.bad) |b| {
            stats.errors_inside += 1;
            stop = true;
            try want.append(a, .{ .kind = .err, .start = b[0], .end = b[1] });
            try closed.append(a, false);
            break;
        }
        if (last and cut and g.cuts.items.len > 1) {
            const at = g.cuts.items[g.pick(g.cuts.items.len - 1)];
            if (at < end) {
                stats.cut += 1;
                g.o.items.len = at;
                try want.append(a, .{ .kind = .inside, .start = 0, .end = 0 });
                try closed.append(a, true);
                break;
            }
        }
        try want.append(a, .{ .kind = .form, .start = x.start, .end = end, .text = x.text });
        try closed.append(a, x.closed);
    } else if (plan.items.len != 0) try g.space();
    const src = g.o.items;
    const len: u32 = @intCast(src.len);
    for (want.items, closed.items) |*e, c| {
        if (e.kind == .inside) {
            e.at = len;
            continue;
        }
        e.at = if (c) e.end else if (e.end == len) len else if (src[e.end] > 0x7f) e.end + 3 else e.end + 1;
        e.line = 1;
        e.col = 1;
        for (src[0..e.start]) |b| if (b == '\n') {
            e.line += 1;
            e.col = 1;
        } else {
            e.col += 1;
        };
    }
    return .{ .src = src, .want = want.items, .opts = .{ .dialect = d, .tagged_data = true, .features = if (bb) &.{"bb"} else &.{} }, .stop_after_error = stop };
}

/// A form of 500 to 700 levels, read or refused at the first token past 512.
fn deep(g: *Gen, want: *std.ArrayListUnmanaged(Event), closed: *std.ArrayListUnmanaged(bool)) Error!void {
    const n: usize = if (g.pick(2) == 0) 505 + g.pick(14) else 520 + g.pick(180);
    var levels: usize = 0;
    var fail: ?u32 = null;
    var start: ?u32 = null;
    const uniform = if (g.pick(2) == 0) g.pick(wraps.len) else null;
    var kinds: std.ArrayListUnmanaged(usize) = .empty;
    while (levels < n) {
        const k = uniform orelse g.pick(wraps.len);
        const w = wraps[k];
        if (w.src and g.d == .edn) {
            if (uniform != null) return;
            continue;
        }
        const at = try g.tok(w.o, false);
        if (start == null) start = at;
        // The first form with 512 levels around it: what comes after the
        // first token of the opener that is level 512.
        levels += 1;
        if (levels == 512) fail = at + w.first;
        if (w.o.len == 5) {
            levels += 1;
            if (levels == 512) fail = at + 5;
        }
        try kinds.append(g.a, k);
    }
    g.refused = fail != null;
    defer g.refused = false;
    if (n >= 520 and uniform != null and wraps[uniform.?].c.len == 0 and g.pick(3) == 0) {
        // Prefixes with no form for them: the closer ends the refused form.
        g.stats.deep_refused += 1;
        g.stats.deep_unmatched += 1;
        _ = try g.tok(g.one([]const u8, &.{ ")", "]", "}" }), false);
        try want.append(g.a, .{ .kind = .err, .start = fail.?, .end = @intCast(g.o.items.len), .text = "deep" });
        return closed.append(g.a, true);
    }
    // Straight after prefixes such a name ends the refused form, so that where
    // the name ends decides what is read next.
    const x = if (fail == null) try g.atom() else if (g.pick(3) == 0) try g.longName() else try g.form(3);
    var i = kinds.items.len;
    var text: []const u8 = x.text;
    var is_closed = x.closed;
    // Levels past 512 may be of any kind; the discard ones read as the 0 after them.
    while (i > 0) {
        i -= 1;
        const w = wraps[kinds.items[i]];
        const gap_text: []const u8 = if (w.c.len != 0 and w.c[0] == ' ') "0" else w.c;
        if (gap_text.len != 0) _ = try g.tok(gap_text, gap_text[0] == '0');
        if (fail == null) {
            text = switch (w.o[0]) {
                '(' => try std.fmt.allocPrint(g.a, "({s} )", .{text}),
                '[' => try std.fmt.allocPrint(g.a, "[{s} ]", .{text}),
                '{' => try std.fmt.allocPrint(g.a, "{{I1 {s},}}", .{text}),
                '\'' => try std.fmt.allocPrint(g.a, "(Squote {s} )", .{text}),
                '@' => try std.fmt.allocPrint(g.a, "(Sclojure.core/deref {s} )", .{text}),
                '^' => try std.fmt.allocPrint(g.a, "[{s} ]", .{text}),
                else => switch (w.o[1]) {
                    '{' => try std.fmt.allocPrint(g.a, "#{{{s},}}", .{text}),
                    't' => try std.fmt.allocPrint(g.a, "#t {s}", .{text}),
                    else => "I0",
                },
            };
        }
        if (gap_text.len != 0) is_closed = gap_text[0] != '0';
    }
    if (fail) |f| {
        g.stats.deep_refused += 1;
        // The start of the token there.
        var s = f;
        while (std.mem.indexOfScalar(u8, " ,\n\r\t", g.o.items[s]) != null) s += 1;
        const len: u32 = @intCast(g.o.items.len);
        // #_x 0 at the top is a refused form and then a 0.
        const zero = wraps[kinds.items[0]].c.len != 0 and wraps[kinds.items[0]].c[0] == ' ';
        try want.append(g.a, .{ .kind = .err, .start = s, .end = len, .text = if (uniform != null and uniform.? != wraps.len - 1 and levels > 513) "deep" else "deep, seen late" });
        if (zero) {
            try closed.append(g.a, false);
            try want.append(g.a, .{ .kind = .form, .start = len - 1, .end = len, .text = "I0" });
        }
    } else {
        g.stats.deep_read += 1;
        // A discard at the top drops all before its 0.
        var s = start.?;
        if (wraps[kinds.items[0]].o.len == 2 and wraps[kinds.items[0]].o[1] == '_') s = @intCast(g.o.items.len - 1);
        try want.append(g.a, .{ .kind = .form, .start = s, .end = @intCast(g.o.items.len), .text = text });
    }
    try closed.append(g.a, is_closed);
}

/// Fails one allocation.
const Once = struct {
    child: A,
    left: usize,
    hit: bool = false,
    live: usize = 0,
    fn allocator(self: *Once) A {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = A.noResize, .remap = A.noRemap, .free = free } };
    }
    fn alloc(c: *anyopaque, n: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const s: *Once = @ptrCast(@alignCast(c));
        if (s.left == 0 and !s.hit) {
            s.hit = true;
            return null;
        }
        if (s.left > 0) s.left -= 1;
        const p = s.child.rawAlloc(n, al, ra) orelse return null;
        s.live += 1;
        return p;
    }
    fn free(c: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        const s: *Once = @ptrCast(@alignCast(c));
        s.live -= 1;
        s.child.rawFree(m, al, ra);
    }
};

/// Where got differs from the model, or null.
fn differs(want: []const Event, got: []const Event, how: struct { at: bool = false, end: bool = true, first_error: bool = false, loose_last: bool = false, spare: []const u8 = "", chunks: []const u32 = &.{} }) ?usize {
    for (want, 0..) |w, i| {
        if (i >= got.len) return i;
        const x = got[i];
        if (w.kind != x.kind) return i;
        if (w.kind == .inside) return if (got.len == i + 1) null else i;
        const is_deep = std.mem.startsWith(u8, w.text, "deep");
        if (w.start != x.start or w.line != x.line or w.col != x.col) return i;
        if (w.kind == .form and (w.end != x.end or !std.mem.eql(u8, w.text, x.text))) return i;
        if (w.kind == .err and is_deep != std.mem.eql(u8, x.text, parser.TOO_DEEP)) return i;
        // An error inside an open bracket is reported at its closer (F-30),
        // and what is read after it is not in the model.
        if (how.loose_last and i + 1 == want.len) return null;
        if (how.at and !is_deep) {
            var at = w.at;
            if (how.chunks.len != 0) at = for (how.chunks) |c| {
                if (c >= w.at) break c;
            } else unreachable;
            if (x.at != at) return i;
        }
        if (how.end and w.kind == .err and !is_deep and x.end != w.end and
            (how.spare.len == 0 or x.end < w.end or !blank(how.spare[w.end..x.end]))) return i;
        // Past the limit: at the end of the token there, or with the byte after
        // it. Not for prefixes inside brackets, which the tracker does not
        // count, nor for an atom in 512 brackets: that error may come as late
        // as the end of the form (F-37).
        if (how.at and is_deep and w.text.len == 4 and how.chunks.len == 0 and x.at > w.start + deep_late) return i;
        if (w.kind == .err and how.first_error) return if (got.len == i + 1) null else i + 1;
    }
    return if (got.len == want.len) null else want.len;
}

/// Only whitespace and comments.
fn blank(s: []const u8) bool {
    var comment = false;
    for (s) |c| {
        if (c == '\n') comment = false else if (c == ';') comment = true;
        if (!comment and c > ' ' and c != ',' and c < 0x80) return false;
    }
    return true;
}

/// The longest token a deep form fails at, and the byte that ends it.
const deep_late = 24;

const Failure = struct { what: []const u8, at: usize, got: []const Event };

const noise = "()[]{}\"\\;'@^~#_?: \nab1/.";

/// Null when every way of reading the case agrees with the model.
fn check(a: A, case: Case, seed: u64, gaps: Gaps, pool: *reader.work_pool.WorkPool, stats: *Stats) !?Failure {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x5157);
    const r = prng.random();
    const src = case.src;
    const len: u32 = @intCast(src.len);
    const whole = try st.whole(a, src, case.opts);
    if (differs(case.want, whole.items, .{ .end = false, .first_error = true })) |i| return .{ .what = "whole parse", .at = i, .got = whole.items };
    {
        var s: st.Stream = .init(a, a, case.opts);
        defer s.deinit();
        s.stop_at_error = false;
        for (1..src.len + 1) |n| try s.give(src, @intCast(n));
        try s.finish(src);
        if (differs(case.want, s.out.items, .{ .at = true, .loose_last = case.stop_after_error })) |i| return .{ .what = "stream, a byte at a time", .at = i, .got = s.out.items };
    }
    {
        var once: Once = .{ .child = a, .left = r.uintLessThan(usize, 6) };
        var s: st.Stream = .init(a, once.allocator(), case.opts);
        s.stop_at_error = false;
        // A tracker that was used for something else.
        var junk: [40]u8 = undefined;
        const n = r.uintLessThan(usize, junk.len);
        for (&junk) |*b| b.* = noise[r.uintLessThan(usize, noise.len)];
        for (1..n + 1) |k| while (true) {
            const fed = s.tracker.feedOne(s.ta, junk[0..k]) catch break;
            if (!fed.more) break;
        };
        s.tracker.reset();
        var ends: std.ArrayListUnmanaged(u32) = .empty;
        var at: u32 = 0;
        while (at < len) {
            at += 1 + r.uintLessThan(u32, if (r.boolean()) 4 else 60);
            at = @min(at, len);
            try ends.append(a, at);
            stats.chunks += 1;
            s.give(src, at) catch |e| {
                if (e != error.OutOfMemory) return e;
                stats.ooms += 1;
                // After an error of feed the tracker is good for reset and deinit only.
                s.tracker.reset();
                try s.give(src, at);
            };
        }
        try s.finish(src);
        const bad = differs(case.want, s.out.items, .{ .at = true, .loose_last = case.stop_after_error, .spare = if (gaps.end_past_blanks) "" else src, .chunks = ends.items });
        s.deinit();
        if (bad) |i| return .{ .what = "stream in chunks, reset, one failed allocation", .at = i, .got = s.out.items };
        if (once.live != 0) return .{ .what = "stream leaks", .at = 0, .got = s.out.items };
    }
    {
        var ts: reader.par_tape.Stats = undefined;
        const tape = try reader.par_tape.buildTuned(a, a, src, pool, .{ .min_bytes = 0, .min_range = 1, .ranges = 1 + r.uintLessThan(u32, 40) }, &ts);
        const scalar = try reader.tape.Tape.buildScalar(a, src);
        if (!std.mem.eql(u32, tape.starts, scalar.starts) or !std.mem.eql(u32, tape.ends, scalar.ends) or !std.mem.eql(u32, tape.newlines, scalar.newlines) or !std.mem.eql(reader.lexer.TokenTag, tape.tags, scalar.tags)) return .{ .what = "parallel tape", .at = 0, .got = &.{} };
        var diag: ?parser.Diagnostic = null;
        var fb: reader.par_parse.Fallback = .none;
        const got = reader.par_parse.parseAllAstParTuned(a, a, tape, case.opts, pool, .{ .min_tokens = 0, .min_chunk = 1, .chunks = 2 + r.uintLessThan(u32, 20) }, &diag, &fb);
        if (fb == .none) stats.parallel += 1;
        var p = try parser.Parser.initFromTape(a, a, scalar, case.opts);
        if (got) |tree| {
            const seq = p.parseAllAst() catch return .{ .what = "parallel parse accepts", .at = 0, .got = &.{} };
            if (seq.nodes.items.len != tree.nodes.items.len or !std.mem.eql(u32, seq.root_ids.items, tree.root_ids.items) or !std.mem.eql(u32, seq.child_ids.items, tree.child_ids.items)) return .{ .what = "parallel tree", .at = 0, .got = &.{} };
            for (seq.nodes.items, tree.nodes.items) |x, y| if (!std.meta.eql(x, y)) return .{ .what = "parallel node", .at = 0, .got = &.{} };
        } else |_| {
            _ = p.parseAllAst() catch {
                if (p.diag.?.pos != diag.?.pos or p.diag.?.line != diag.?.line or p.diag.?.col != diag.?.col) return .{ .what = "parallel diagnostic", .at = 0, .got = &.{} };
                return null;
            };
            return .{ .what = "parallel parse refuses", .at = 0, .got = &.{} };
        }
    }
    return null;
}

fn show(evs: []const Event) void {
    for (evs) |e| std.debug.print("    {t} {d}..{d} after {d} bytes, {d}:{d} {s}\n", .{ e.kind, e.start, e.end, e.at, e.line, e.col, e.text[0..@min(e.text.len, 200)] });
}

fn tryPlan(gpa: A, plan: Plan, gaps: Gaps, pool: *reader.work_pool.WorkPool, print: bool) !bool {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    var scrap: Stats = .{};
    const case = try build(ar.allocator(), plan, gaps, &scrap);
    const f = try check(ar.allocator(), case, plan.seed, gaps, pool, &scrap) orelse return false;
    if (print) {
        std.debug.print("{s} differs at event {d}; {t}, features {d}, {d} bytes:\n{s}\n  hex {x}\n  tail [{s}]\n  model\n", .{ f.what, f.at, case.opts.dialect, case.opts.features.len, case.src.len, case.src[0..@min(case.src.len, 300)], case.src, case.src[case.src.len -| 100..] });
        show(case.want);
        std.debug.print("  got\n", .{});
        show(f.got);
    }
    return true;
}

fn planOf(a: A, seed: u64) Error!Plan {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const items = try a.alloc(u64, 1 + r.uintLessThan(usize, 6));
    for (items) |*x| x.* = r.int(u64);
    return .{ .seed = seed, .items = items, .depth = r.uintLessThan(u32, 5), .cut = true };
}

/// Runs cases seeds from seed on; on a difference prints the seed and the
/// shortest case that still differs, and returns error.Differs.
pub fn run(gpa: A, seed: u64, cases: u64, gaps: Gaps, pool: *reader.work_pool.WorkPool, stats: *Stats) !void {
    for (0..cases) |i| {
        var ar = std.heap.ArenaAllocator.init(gpa);
        defer ar.deinit();
        const a = ar.allocator();
        var plan = try planOf(a, seed +% i);
        const case = try build(a, plan, gaps, stats);
        stats.cases += 1;
        stats.bytes += case.src.len;
        if (case.opts.dialect == .edn) stats.edn += 1;
        for (case.want) |e| stats.forms += @intFromBool(e.kind == .form);
        if (try check(a, case, plan.seed, gaps, pool, stats) == null) continue;
        // Fewer items, then shallower forms.
        var again = true;
        while (again) {
            again = false;
            for (0..plan.items.len) |k| {
                if (plan.items.len == 1) break;
                const fewer = try std.mem.concat(a, u64, &.{ plan.items[0..k], plan.items[k + 1 ..] });
                const p: Plan = .{ .seed = plan.seed, .items = fewer, .depth = plan.depth, .cut = plan.cut };
                if (try tryPlan(gpa, p, gaps, pool, false)) {
                    plan = p;
                    again = true;
                    break;
                }
            }
            if (!again and plan.depth > 0) {
                const p: Plan = .{ .seed = plan.seed, .items = plan.items, .depth = plan.depth - 1, .cut = plan.cut };
                if (try tryPlan(gpa, p, gaps, pool, false)) {
                    plan = p;
                    again = true;
                }
            }
        }
        std.debug.print("\nseed {d}: {d} item(s), depth {d}\n", .{ seed +% i, plan.items.len, plan.depth });
        _ = try tryPlan(gpa, plan, gaps, pool, true);
        return error.Differs;
    }
}

fn number(name: []const u8) !?u64 {
    const v = os.getenvOwned(std.testing.allocator, name) catch |e| switch (e) {
        error.EnvironmentVariableNotFound => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer std.testing.allocator.free(v);
    return try std.fmt.parseInt(u64, v, 0);
}

test "a source is read alike whole, as a stream, in chunks and in parallel, and as the model says" {
    const pool = try reader.work_pool.WorkPool.create(std.testing.allocator, 3);
    defer pool.destroy(std.testing.allocator);
    var stats: Stats = .{};
    const seed = try number("CLZ_SIM_SEED");
    const cases = try number("CLZ_SIM_CASES");
    if (seed != null or cases != null) {
        errdefer stats.print();
        try run(std.heap.smp_allocator, seed orelse 1, cases orelse 1500, .{}, pool, &stats);
        return stats.print();
    }
    for ([_]u64{ 1, 20_261_225, 0x7e57_0000_0000 }) |s| try run(std.testing.allocator, s, 500, .{}, pool, &stats);
    // The seeds reach what the test is for.
    inline for (.{ "edn", "errors_top", "errors_inside", "cut", "deep_read", "deep_refused", "deep_unmatched", "conds", "empty_conds", "top_splices", "ns_maps", "long_names", "wide_spaces", "ooms", "parallel" }) |f| {
        errdefer std.debug.print("few {s}\n", .{f});
        try std.testing.expect(@field(stats, f) >= 5);
    }
}
