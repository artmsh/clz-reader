//! Differential fuzzer for stage 1 (clz#471): `tape_index.build` with every
//! block classifier, and `par_tape.buildTuned` over small ranges, against
//! `Tape.buildScalar` (tags, starts, ends, newlines), in a safe build.
//!
//!   zig build fuzz-tape -- [--cases N] [--seed S] [--fault PLANE|all]
//!
//! Sources are dense in every plane-class byte plus multibyte UTF-8, with
//! tokens placed so they start at bits 61..63 and 0 of a block; one case in
//! 16 also checks every prefix and suffix truncation, one in 64 a multi-line
//! source through `par_tape` with a split at every newline or every ~64
//! bytes. `--fault PLANE` zeroes one plane of the native classifier and
//! must be caught (exit 0 when a mismatch is found, 1 when it is not);
//! `--fault all` does that for each plane in turn, with N cases for each.
const std = @import("std");
const builtin = @import("builtin");
const reader = @import("clz_reader");
const Tape = reader.tape.Tape;
const ti = reader.tape_index;
const pt = reader.par_tape;
const WorkPool = reader.work_pool.WorkPool;
const TokenTag = reader.lexer.TokenTag;

const DENSE = "\"\\;#:'@^~`()[]{} \n\t\r,abcdefghijklmnopqrstuvwxyzeNMrRXE0123456789.-+/_?!*&%$=<>|" ++
    [_]u8{ 0x00, 0x01, 0x0B, 0x1C, 0x1F, 0x7F, 0x80, 0x9A, 0xBF, 0xC3, 0xE1, 0xE2, 0xE3, 0xF0 };
/// Whole multibyte sequences (and truncated ones) inserted as units: names,
/// then whitespace and its near misses (U+2007 is a no-break space).
const UTF8 = [_][]const u8{
    "\u{e9}",   "\u{20ac}", "\u{1f600}", "\u{430}",  "\xe2\x82",
    "\u{1680}", "\u{2003}", "\u{2029}",  "\u{205f}", "\u{3000}",
    "\u{2007}", "\u{200b}", "\u{3001}",  "\xe2\x80", "\xe3",
};
/// Tokens placed at block edges: every `plus1`/`patch` kind, every class
/// byte's token, and near misses.
const TOKENS = [_][]const u8{
    "~@x",       "~@",         "~x",         "@x",         "^m",         "`x",          "'a",          "''a",         "'-1",        "::k",
    ":::k",      ":k",         "::",         "1.5",        "-1.5",       "+1.5",        "-1",          "+1",          "1.",         "-1.",
    "12",        "1.5.",       "1.x",        "1/2",        "0x1F",       "1e5",         "1N",          "nil",         "true",       "false",
    "nil?",      "truex",      "fal",        "ni",         "n",          "\\a",         "\\\"",        "\\",          "\\nil",      "\"s\"",
    "\"\\\"",    "\"\\\\\"",   "\"",         ";c\n",       ";",          "#\"r\"",      "#\"",         "##Inf",       "#(",         "#{",
    "#_x",       "#'a",        "#?(",        "#?@(",       "#inst",      "#:ns{",       "#",           "a#",          "-",          "+",
    "a:b",       "x'y",        "\u{e9}",     ",",          "a.b",        "-a",          ":a:b",        "a::b",        "#^m",        "##",
    "###_x",     "##:a",       "1#_2",       "1'a",        "1%",         "1:a",         "-1#",         "\\~@x",       "\\#\"s\"",   "\\;c",
    "\\'a",      "\\@a",       "\u{3000}",   "a\u{3000}b", "\\\u{3000}", "\\a\u{3000}", "nil\u{2003}", "nil\u{2007}", "#\u{2003}",  "##\u{2003}",
    "1\u{2003}", "-\u{2003}1", "'\u{2003}'", ":\u{2003}",  "#=x",        "#=",          "#=1.5",       "#=#=",        "#=\u{2003}",
};
const BOUNDARY_LENS = [_]usize{ 63, 64, 65, 127, 128, 129, 191, 192, 193 };
const SMALL: pt.Tuning = .{ .min_bytes = 0, .min_range = 64, .ranges = 0xFFFF, .prefer_paren = false };
const EVERY: pt.Tuning = .{ .min_bytes = 0, .min_range = 1, .ranges = 0xFFFF, .prefer_paren = false };

const PLANE_NAMES = @typeInfo(ti.Planes).@"struct".field_names;

/// `C` with plane `field` zeroed: the fault injection.
fn Faulty(comptime C: type, comptime field: []const u8) type {
    return struct {
        pub fn classify(block: *const [64]u8) ti.Planes {
            var p = C.classify(block);
            @field(p, field) = 0;
            return p;
        }
    };
}

const Stats = struct {
    cases: u64 = 0,
    builds: u64 = 0,
    edge: u64 = 0,
    trunc: u64 = 0,
    par: u64 = 0,
    par_ranges: u64 = 0,
    bytes: u64 = 0,
};

const Mismatch = error{Mismatch};

fn eqlTape(want: Tape, got: Tape) bool {
    return std.mem.eql(TokenTag, want.tags, got.tags) and
        std.mem.eql(u32, want.starts, got.starts) and
        std.mem.eql(u32, want.ends, got.ends) and
        std.mem.eql(u32, want.newlines, got.newlines);
}

fn report(what: []const u8, src: []const u8) void {
    std.debug.print("{s} mismatch for src ({d} bytes) {any}\n", .{ what, src.len, src[0..@min(src.len, 300)] });
}

const Fuzzer = struct {
    arena: std.heap.ArenaAllocator,
    rng: std.Random,
    pool: *WorkPool,
    st: Stats = .{},
    /// Native classifier with one plane dropped, or null.
    fault: ?usize,

    /// One source through every classifier (or only the faulty one).
    fn checkAll(self: *Fuzzer, src: []const u8) !void {
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        const want = try Tape.buildScalar(a, src);
        self.st.builds += 1;
        self.st.bytes += src.len;
        if (self.fault) |fi| {
            inline for (PLANE_NAMES, 0..) |name, i| if (i == fi) {
                try self.checkOne(Faulty(ti.Classifier.native, name), a, want, src);
            };
            return;
        }
        try self.checkOne(ti.Classifier.portable, a, want, src);
        if (builtin.target.cpu.arch == .aarch64) try self.checkOne(ti.Classifier.neon, a, want, src);
        if (ti.Classifier.ssse3 != void and ti.hasSsse3()) try self.checkOne(ti.Classifier.ssse3, a, want, src);
    }

    fn checkOne(self: *Fuzzer, comptime C: type, a: std.mem.Allocator, want: Tape, src: []const u8) !void {
        const got = try ti.build(C, a, src);
        self.st.builds += 1;
        if (!eqlTape(want, got)) {
            report(@typeName(C), src);
            return error.Mismatch;
        }
    }

    fn checkPar(self: *Fuzzer, src: []const u8) !void {
        for ([_]pt.Tuning{ SMALL, EVERY }) |tuning| {
            _ = self.arena.reset(.retain_capacity);
            const a = self.arena.allocator();
            const want = try Tape.buildScalar(a, src);
            var stats: pt.Stats = undefined;
            const got = try pt.buildTuned(a, a, src, self.pool, tuning, &stats);
            self.st.builds += 2;
            self.st.par += 1;
            self.st.par_ranges += stats.ranges;
            if (!eqlTape(want, got)) {
                report("par_tape", src);
                return error.Mismatch;
            }
        }
    }

    fn fill(self: *Fuzzer, buf: []u8) usize {
        var i: usize = 0;
        while (i < buf.len) {
            if (self.rng.uintLessThan(u32, 24) == 0) {
                const u = UTF8[self.rng.uintLessThan(usize, UTF8.len)];
                if (i + u.len > buf.len) break;
                @memcpy(buf[i..][0..u.len], u);
                i += u.len;
            } else {
                buf[i] = DENSE[self.rng.uintLessThan(usize, DENSE.len)];
                i += 1;
            }
        }
        return i;
    }

    /// Random dense filler with `k` tokens, one starting at bit 61..63 or 0
    /// of a block.
    fn genEdge(self: *Fuzzer, buf: []u8) usize {
        const n = BOUNDARY_LENS[self.rng.uintLessThan(usize, BOUNDARY_LENS.len)] + self.rng.uintLessThan(usize, 64);
        var len = self.fill(buf[0..n]);
        const k = 1 + self.rng.uintLessThan(usize, 4);
        for (0..k) |_| {
            const tok = TOKENS[self.rng.uintLessThan(usize, TOKENS.len)];
            const edge = 64 * (1 + self.rng.uintLessThan(usize, 3));
            const at = edge - 3 + self.rng.uintLessThan(usize, 4); // bits 61, 62, 63, 0
            if (at + tok.len > buf.len) continue;
            // A separator before the token keeps it a token start.
            if (self.rng.boolean() and at > 0) buf[at - 1] = " \n(["[self.rng.uintLessThan(usize, 4)];
            @memcpy(buf[at..][0..tok.len], tok);
            len = @max(len, at + tok.len);
        }
        return len;
    }

    fn genPar(self: *Fuzzer, buf: []u8) usize {
        var i: usize = 0;
        const lines = 4 + self.rng.uintLessThan(usize, 28);
        for (0..lines) |_| {
            const n = self.rng.uintLessThan(usize, 140);
            if (i + n + 1 > buf.len) break;
            i += if (self.rng.boolean()) self.fill(buf[i..][0..n]) else self.genTokens(buf[i..][0..n]);
            buf[i] = '\n';
            i += 1;
        }
        return i;
    }

    /// Tokens separated by single delimiters.
    fn genTokens(self: *Fuzzer, buf: []u8) usize {
        var i: usize = 0;
        while (true) {
            const tok = TOKENS[self.rng.uintLessThan(usize, TOKENS.len)];
            if (i + tok.len + 1 > buf.len) return i;
            @memcpy(buf[i..][0..tok.len], tok);
            i += tok.len;
            buf[i] = " ()\n,"[self.rng.uintLessThan(usize, 5)];
            i += 1;
        }
    }

    fn case(self: *Fuzzer, buf: []u8) !void {
        self.st.cases += 1;
        const kind = self.rng.uintLessThan(u32, 64);
        if (kind == 0) {
            const n = self.genPar(buf);
            try self.checkPar(buf[0..n]);
            return;
        }
        const n = switch (kind % 3) {
            0 => self.fill(buf[0..self.rng.uintAtMost(usize, 200)]),
            1 => self.genEdge(buf),
            else => self.genTokens(buf[0..self.rng.uintAtMost(usize, 260)]),
        };
        if (kind % 3 == 1) self.st.edge += 1;
        const src = buf[0..n];
        try self.checkAll(src);
        if (kind % 16 == 5) {
            for (0..n) |k| {
                try self.checkAll(src[0..k]);
                try self.checkAll(src[k..]);
            }
            self.st.trunc += 1;
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.page_allocator;
    var cases: u64 = 10_000_000;
    var seed: u64 = 0x471;
    var fault: ?usize = null;
    var every_fault = false;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.skip();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--cases")) {
            cases = try std.fmt.parseInt(u64, args.next() orelse return error.MissingValue, 10);
        } else if (std.mem.eql(u8, arg, "--seed")) {
            seed = try std.fmt.parseInt(u64, args.next() orelse return error.MissingValue, 0);
        } else if (std.mem.eql(u8, arg, "--fault")) {
            const name = args.next() orelse return error.MissingValue;
            every_fault = std.mem.eql(u8, name, "all");
            for (PLANE_NAMES, 0..) |p, i| {
                if (std.mem.eql(u8, p, name)) fault = i;
            }
            if (fault == null and !every_fault) {
                std.debug.print("unknown plane {s}; planes are the fields of tape_index.Planes\n", .{name});
                return error.UnknownPlane;
            }
        } else {
            std.debug.print("usage: fuzz-tape [--cases N] [--seed S] [--fault PLANE|all]\n", .{});
            return error.BadArgs;
        }
    }

    var prng = std.Random.DefaultPrng.init(seed);
    const pool = try WorkPool.create(gpa, 3);
    defer pool.destroy(gpa);
    var f: Fuzzer = .{ .arena = .init(gpa), .rng = prng.random(), .pool = pool, .fault = fault };
    defer f.arena.deinit();
    var buf: [4096]u8 = undefined;
    if (every_fault) {
        for (PLANE_NAMES, 0..) |name, i| {
            prng = .init(seed);
            f.fault = i;
            f.st = .{};
            while (f.st.cases < cases) f.case(&buf) catch |err| switch (err) {
                error.Mismatch => break,
                else => return err,
            } else {
                std.debug.print("without plane {s}: NOT caught in {d} cases (seed 0x{x})\n", .{ name, cases, seed });
                std.process.exit(1);
            }
            std.debug.print("without plane {s}: caught after {d} cases\n", .{ name, f.st.cases });
        }
        std.debug.print("each of {d} faults was caught\n", .{PLANE_NAMES.len});
        return;
    }
    std.debug.print("fuzz-tape: seed 0x{x}, {d} cases, mode {t}, arch {t}{s}{s}\n", .{ seed, cases, builtin.mode, builtin.target.cpu.arch, if (fault != null) ", fault: drop plane " else "", if (fault) |i| PLANE_NAMES[i] else "" });
    while (f.st.cases < cases) {
        f.case(&buf) catch |err| switch (err) {
            error.Mismatch => {
                std.debug.print("mismatch at case {d} (seed 0x{x})\n", .{ f.st.cases, seed });
                if (fault != null) {
                    std.debug.print("fault caught after {d} cases\n", .{f.st.cases});
                    return;
                }
                std.process.exit(1);
            },
            else => return err,
        };
    }
    const s = f.st;
    std.debug.print("ok: {d} cases ({d} edge-placed, {d} with every prefix/suffix, {d} par_tape with {d} ranges), {d} builds, {d} bytes\n", .{ s.cases, s.edge, s.trunc, s.par, s.par_ranges, s.builds, s.bytes });
    if (fault != null) {
        std.debug.print("fault NOT caught\n", .{});
        std.process.exit(1);
    }
}
