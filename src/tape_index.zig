//! Indexed stage 1 of the reader (clz#456 part 4): builds exactly the tape of
//! `Tape.buildScalar` (tags, starts, ends, newlines) from per-64-byte-block
//! class bit planes instead of one `Lexer.next()` dispatch per token.
//!
//! Per block (spec §2): classify into bit planes (bit i = byte i) → resolve
//! string/regex/char/comment regions over the sparse `"` `\` `;` `\n` events
//! (a prefix xor when a block's only events are `"`, clz#470) →
//! token start/end bitmaps `S`/`E` and hard-start bitmap `H` → emit starts and
//! tags (first-byte `TAG_LUT`, its `plus1` half for `::`/`~@`/floats;
//! `nil`/`true`/`false` after a prefilter and `+N`/`-N`/`##…`/`#"…"` patched
//! by `patchTag`), ends and newlines by bit iteration. Numbers `[+-]?\d+(\.\d*)?` ending inside
//! their block, `##…` and `#"…"` (its `"` in the block) stay on the index
//! (clz#469). The rest are hard tokens (other `#…` dispatch, numbers with
//! `readNumber`'s suffix rules or crossing a block edge, `''`): a hard
//! zone from the lowest `H` bit reads them, the fixed-prefix `#` forms inline
//! (`inlineToken`) and the rest through the scalar `Lexer`.
//!
//! Resume invariant (the fallback's correctness argument): a hard zone reads
//! from a true token start `h` until a token end `r` where
//! `!sym(src[r]) or !sym(src[r-1])`, or `r` is at a Unicode whitespace character. Every mask decision at or after `r`
//! depends only on bytes `>= r-1`, and at `r` those match a fresh token start,
//! so the mask path resumes at `r` (dropping starts `< r` and ends `<= r`). If
//! `r` lies in a later block, the blocks in between contribute newlines only
//! and the region state resets to none.
//!
//! Every token decision is the scalar `Lexer`'s: the index rules and
//! `inlineToken` re-derive a subset of it, and
//! `test/reader_tape_index_test.zig` checks them exactly against
//! `Tape.buildScalar`.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const lexer = @import("lexer.zig");
const tape = @import("tape.zig");
const unpoisoned = @import("unpoisoned.zig");

const TokenTag = lexer.TokenTag;
const Tape = tape.Tape;

comptime {
    if (builtin.target.cpu.arch.endian() != .little) {
        @compileError("tape_index: @bitCast(@Vector(64,bool)) and plane order assume bit i = byte i (little-endian)");
    }
}

const BLOCK = 64;
const M = u64;
const V = @Vector(BLOCK, u8);
/// Bytes past a block's end that its processing reads: `bp[64]`/`bp[65]`
/// (carry-in of the next block), `kwTag`'s 8-byte load at a start `<= 63`
/// and `patchTag`'s `bp[p+1]`.
const READ_PAST = 8;
/// `Out.diag` counts only in tests: two counters per hard zone are measurable
/// on hard-token-dense input.
const COUNT_DIAG = builtin.is_test;
/// Capacity reserved ahead of each emission. `emit`/`emitNewlines` write
/// whole groups of 8 from the pre-call count `n`: indices `n .. n+63` at
/// most (up to 7 past the new count, never more than 64 entries); the
/// extra 8 is headroom.
pub const SLACK = BLOCK + 8;

/// One 64-byte block's class bit planes (spec §1); bit i is byte i.
pub const Planes = struct {
    /// `lexer.char_class & SYMBOL_CHAR`, `:` and every byte >= 0x80 included.
    /// `index` moves the bytes of Unicode whitespace to `ws` (`wideSpaces`).
    sym: M,
    colon: M,
    apos: M,
    tilde: M,
    digit: M,
    hash: M,
    plus_minus: M,
    at: M,
    /// `lexer.char_class & WHITESPACE`.
    ws: M,
    quote: M,
    bslash: M,
    semi: M,
    nl: M,
    /// `n`, `t`, `f`: first bytes of `nil`/`true`/`false`.
    ntf: M,
    /// `i`, `r`, `a`: their second bytes.
    ira: M,
};

/// Block classifiers: each is a type with `pub fn classify(block: *const [64]u8) Planes`.
/// All classifiers produce identical planes.
pub const Classifier = struct {
    /// `@Vector(64, u8)` compares ORed in the vector domain, one bitmask
    /// conversion per plane. No inline asm: compiles on every target.
    pub const portable = struct {
        pub fn classify(block: *const [BLOCK]u8) Planes {
            const v: V = block.*;
            // Symbol chars are what is left by whitespace and the terminating
            // macros (`lexer.char_class`), as ranges: `(`..`)`, `[`..`^`,
            // `}`..`~` and single bytes.
            const ws = in(v, '\t', '\r') | in(v, 0x1C, ' ') | eq(v, ',');
            const not_sym = ws | in(v, '(', ')') | in(v, '[', '^') | in(v, '}', '~') |
                eq(v, '"') | eq(v, ';') | eq(v, '@') | eq(v, '`') | eq(v, '{');
            return .{
                .sym = ~bits(not_sym),
                .colon = bits(eq(v, ':')),
                .apos = bits(eq(v, '\'')),
                .tilde = bits(eq(v, '~')),
                .digit = bits(in(v, '0', '9')),
                .hash = bits(eq(v, '#')),
                .plus_minus = bits(eq(v, '+') | eq(v, '-')),
                .at = bits(eq(v, '@')),
                .ws = bits(ws),
                .quote = bits(eq(v, '"')),
                .bslash = bits(eq(v, '\\')),
                .semi = bits(eq(v, ';')),
                .nl = bits(eq(v, '\n')),
                .ntf = bits(eq(v, 'n') | eq(v, 't') | eq(v, 'f')),
                .ira = bits(eq(v, 'i') | eq(v, 'r') | eq(v, 'a')),
            };
        }

        const BV = @Vector(BLOCK, bool);
        inline fn eq(v: V, c: u8) BV {
            return v == @as(V, @splat(c));
        }
        inline fn in(v: V, lo: u8, hi: u8) BV {
            return v -% @as(V, @splat(lo)) <= @as(V, @splat(hi - lo));
        }
        inline fn bits(x: BV) M {
            // lane 0 = LSB (little-endian; asserted at file scope).
            return @bitCast(x);
        }
    };

    /// aarch64 only (`void` elsewhere, so other targets never analyze it).
    /// One `tbl4` regroups the block into rows (row j = bytes `8g + j`,
    /// g = 0..7); two 128-entry table lookups (`tbl4` for bytes 0..63,
    /// `tbx4` for 64..127; bytes >= 128 stay 0) map each byte to a class
    /// byte per table. Each register then holds one row of both tables
    /// (table A in lanes 0..7, B in 8..15), and an 8x8 bit transpose across
    /// the eight row registers turns row j's class bit k into byte g bit j of
    /// register k: planes k of A and B as its two u64 halves. O(1) per block:
    /// 20 table instructions, 8 half shuffles and 3 x 4 delta swaps, about
    /// half the vector work of one `cmtst`+weights+`addp` reduction per
    /// plane (clz#471).
    pub const neon = if (builtin.target.cpu.arch == .aarch64) struct {
        pub inline fn classify(block: *const [BLOCK]u8) Planes {
            const v: [4]V16 = @bitCast(block.*);
            // x[j]: row j of table A in lanes 0..7, of table B in 8..15.
            var x: [8]V16 = undefined;
            inline for (0..4) |k| {
                // Rows k (lanes 0..7) and k + 4 (lanes 8..15).
                const r = tbl4(v[0], v[1], v[2], v[3], ROWS[k]);
                const hi = r -% @as(V16, @splat(64));
                const a = tbx4(tbl4(TA[0], TA[1], TA[2], TA[3], r), TA[4], TA[5], TA[6], TA[7], hi);
                const b = tbx4(tbl4(TB[0], TB[1], TB[2], TB[3], r), TB[4], TB[5], TB[6], TB[7], hi);
                x[k] = @shuffle(u8, a, b, LO_HALVES);
                x[k + 4] = @shuffle(u8, a, b, HI_HALVES);
            }
            // 8x8 bit transpose of (row j, bit k) in every lane: for s = 4,
            // 2, 1, rows j and j + s (j without bit s) swap row j's bits with
            // bit s set against row j + s's bits without it, shifted by s.
            inline for (.{ 4, 2, 1 }) |s| {
                const m: V16 = @splat(switch (s) {
                    4 => 0xF0,
                    2 => 0xCC,
                    else => 0xAA,
                });
                const sh: @Vector(16, u3) = @splat(s);
                inline for (0..8) |j| {
                    if (j & s == 0) {
                        const lo = x[j];
                        const hi = x[j + s];
                        x[j] = (lo & ~m) | ((hi << sh) & m);
                        x[j + s] = (hi & m) | ((lo >> sh) & ~m);
                    }
                }
            }
            // lane 0 = LSB (little-endian; asserted at file scope).
            var p: [8]@Vector(2, u64) = undefined;
            inline for (0..8) |k| p[k] = @bitCast(x[k]);
            return .{
                // Bytes >= 128 are in no table, and symbol chars.
                .sym = ~p[A_NOT_SYM][0],
                .colon = p[A_COLON][0],
                .apos = p[A_APOS][0],
                .tilde = p[A_TILDE][0],
                .digit = p[A_DIGIT][0],
                .hash = p[A_HASH][0],
                .plus_minus = p[A_PLUS_MINUS][0],
                .at = p[A_AT][0],
                .ws = p[B_WS][1],
                .quote = p[B_QUOTE][1],
                .bslash = p[B_BSLASH][1],
                .semi = p[B_SEMI][1],
                .nl = p[B_NL][1],
                .ntf = p[B_NTF][1],
                .ira = p[B_IRA][1],
            };
        }

        /// `tbl4` indices of rows k and k + 4: lane g is byte 8g + k, lane
        /// 8 + g byte 8g + k + 4.
        const ROWS: [4]V16 = blk: {
            var t: [4][16]u8 = undefined;
            for (0..4) |k| for (0..8) |g| {
                t[k][g] = 8 * g + k;
                t[k][8 + g] = 8 * g + k + 4;
            };
            break :blk @bitCast(t);
        };
        const LO_HALVES: @Vector(16, i32) = .{ 0, 1, 2, 3, 4, 5, 6, 7, -1, -2, -3, -4, -5, -6, -7, -8 };
        const HI_HALVES: @Vector(16, i32) = .{ 8, 9, 10, 11, 12, 13, 14, 15, -9, -10, -11, -12, -13, -14, -15, -16 };

        const V16 = @Vector(16, u8);

        // LLVM AArch64 NEON intrinsics (LLVM backend only; every aarch64
        // build of this repo uses it). Contract, per the Arm ARM:
        // `tbl4(t0..t3, idx)`: lane i = byte idx[i] of the 64-byte table
        // t0..t3, or 0 if idx[i] >= 64. `tbx4(acc, t0..t3, idx)`: the same,
        // but lanes with idx[i] >= 64 keep acc[i]. No memory access, no side
        // effects; the compiler allocates the consecutive table registers.
        extern fn @"llvm.aarch64.neon.tbl4.v16i8"(V16, V16, V16, V16, V16) V16;
        extern fn @"llvm.aarch64.neon.tbx4.v16i8"(V16, V16, V16, V16, V16, V16) V16;

        inline fn tbl4(t0: V16, t1: V16, t2: V16, t3: V16, idx: V16) V16 {
            return @"llvm.aarch64.neon.tbl4.v16i8"(t0, t1, t2, t3, idx);
        }
        inline fn tbx4(acc: V16, t0: V16, t1: V16, t2: V16, t3: V16, idx: V16) V16 {
            return @"llvm.aarch64.neon.tbx4.v16i8"(acc, t0, t1, t2, t3, idx);
        }

        // Class bit numbers: bit k of a class byte becomes register k.
        const A_NOT_SYM = 0;
        const A_COLON = 1;
        const A_APOS = 2;
        const A_TILDE = 3;
        const A_DIGIT = 4;
        const A_HASH = 5;
        const A_PLUS_MINUS = 6;
        const A_AT = 7;
        const B_WS = 0;
        const B_QUOTE = 1;
        const B_BSLASH = 2;
        const B_SEMI = 3;
        const B_NL = 4;
        const B_NTF = 5;
        const B_IRA = 6;

        fn classA(c: u8) u8 {
            return flag8(!isSym(c), A_NOT_SYM) | flag8(c == ':', A_COLON) | flag8(c == '\'', A_APOS) |
                flag8(c == '~', A_TILDE) | flag8(isDigit(c), A_DIGIT) | flag8(c == '#', A_HASH) |
                flag8(c == '+' or c == '-', A_PLUS_MINUS) | flag8(c == '@', A_AT);
        }
        fn classB(c: u8) u8 {
            return flag8(isWs(c), B_WS) |
                flag8(c == '"', B_QUOTE) | flag8(c == '\\', B_BSLASH) | flag8(c == ';', B_SEMI) |
                flag8(c == '\n', B_NL) | flag8(c == 'n' or c == 't' or c == 'f', B_NTF) |
                flag8(c == 'i' or c == 'r' or c == 'a', B_IRA);
        }
        fn flag8(x: bool, comptime k: u3) u8 {
            return @as(u8, @intFromBool(x)) << k;
        }
        /// Class bytes of 0..127 as eight 16-byte table registers. Every
        /// class (`A_NOT_SYM` for the symbol chars) is ASCII, so bytes >= 128
        /// (no table hit) are 0 as required.
        fn table(comptime f: fn (u8) u8) [8]V16 {
            @setEvalBranchQuota(20_000);
            var t: [128]u8 = undefined;
            for (0..128) |i| t[i] = f(@intCast(i));
            for (128..256) |i| std.debug.assert(f(@intCast(i)) == 0);
            return @bitCast(t);
        }
        const TA = table(classA);
        const TB = table(classB);
    } else void;

    /// x86_64 only, and `void` where its asm cannot be assembled: off
    /// x86_64, and in a build without SSSE3 on Zig's own x86_64 backend
    /// (the Debug default), whose encoder rejects instructions the target
    /// lacks. LLVM assembles it at any CPU level. Each 16-byte chunk maps to two class bytes, `a` and `b`, each
    /// the AND of a low-nibble and a high-nibble `pshufb` lookup, so every
    /// class bit is one rectangle (high-nibble set × low-nibble set). A
    /// plane is a class bit, or a nonzero test over several bits (`sym` is
    /// what seven rectangles and `\` leave), or a byte compare for the single-char planes that
    /// did not fit; then `pmovmskb`. Classification takes about half the
    /// instructions of `portable` at SSE2; the 60 mask extractions per
    /// block are the same.
    ///
    /// `pshufb` is SSSE3, so a baseline (SSE2) build reaches this only
    /// through `pick` after CPUID reports SSSE3. It is legacy-encoded: it is
    /// never `native` in a build with AVX, where mixing it with VEX code costs
    /// an SSE/AVX state transition per block (measured 29x slower on Haswell).
    pub const ssse3 = if (X86 and (CT_SSSE3 or LLVM)) struct {
        pub inline fn classify(block: *const [BLOCK]u8) Planes {
            const v: [4]V16 = @bitCast(block.*);
            const c: [4][NPLANES]u16 = .{ chunk(v[0]), chunk(v[1]), chunk(v[2]), chunk(v[3]) };
            var p: Planes = undefined;
            inline for (@typeInfo(Planes).@"struct".field_names, 0..) |name, i| {
                @field(p, name) = @as(M, c[0][i]) | @as(M, c[1][i]) << 16 | @as(M, c[2][i]) << 32 | @as(M, c[3][i]) << 48;
            }
            return p;
        }

        const V16 = @Vector(16, u8);
        const NPLANES = @typeInfo(Planes).@"struct".field_names.len;

        /// The plane masks of one chunk, in `Planes` field order.
        inline fn chunk(v: V16) [NPLANES]u16 {
            // High nibble: a 16-bit shift pulls the next byte's low bits in; mask them.
            const hi = @as(V16, @bitCast(@as(@Vector(8, u16), @bitCast(v)) >> @splat(4))) & @as(V16, @splat(0x0F));
            // The low lookup indexes with `v` itself: `pshufb` yields 0 for an
            // index byte >= 0x80, so bytes >= 128 are in no rectangle.
            const a = pshufb(TA[0], v) & pshufb(TA[1], hi);
            const b = pshufb(TB[0], v) & pshufb(TB[1], hi);
            const bslash = eq(v, '\\');
            return .{
                ~(any(b, B_NOT_SYM) | bslash), bitk(a, A_COLON),      bitk(b, B_APOS), eq(v, '~'),    bitk(a, A_DIGIT),
                eq(v, '#'),                    bitk(a, A_PLUS_MINUS), eq(v, '@'),      any(b, B_WS),  eq(v, '"'),
                bslash,                        eq(v, ';'),            bitk(a, A_NL),   any(a, A_NTF), any(a, A_IRA),
            };
        }

        /// `pshufb`: lane i = `t[idx[i] & 15]`, or 0 if `idx[i] >= 0x80`.
        /// Register-only, no side effects. Inline asm because a baseline
        /// module cannot select the SSSE3 intrinsic.
        inline fn pshufb(t: V16, idx: V16) V16 {
            return asm ("pshufb %[idx], %[ret]"
                : [ret] "=x" (-> V16),
                : [t] "0" (t),
                  [idx] "x" (idx),
            );
        }

        /// Bit 7 of each lane (`pmovmskb`).
        inline fn top(x: V16) u16 {
            // lane 0 = LSB (little-endian; asserted at file scope).
            return @bitCast(@as(@Vector(16, i8), @bitCast(x)) < @as(@Vector(16, i8), @splat(0)));
        }
        /// Lanes with any bit of `m` set: adding `0x80 - lowest bit of m` to
        /// `x & m` sets bit 7 exactly when it is nonzero (no carry out, since
        /// `m < 0x80` here).
        inline fn any(x: V16, comptime m: u8) u16 {
            comptime std.debug.assert(m < 0x80);
            return top((x & @as(V16, @splat(m))) +% @as(V16, @splat(0x80 - (m & (~m +% 1)))));
        }
        /// Lanes with bit `k` set: a 16-bit shift by `7 - k` moves bit k of
        /// both bytes of a word to their bit 7.
        inline fn bitk(x: V16, comptime k: u3) u16 {
            if (k == 7) return top(x);
            return top(@bitCast(@as(@Vector(8, u16), @bitCast(x)) << @splat(7 - @as(u4, k))));
        }
        inline fn eq(v: V16, comptime c: u8) u16 {
            // lane 0 = LSB (little-endian; asserted at file scope).
            return @bitCast(v == @as(V16, @splat(c)));
        }

        /// A class-bit rectangle: high-nibble set × low-nibble set (bit n = nibble n).
        const Rect = struct { hi: u16, lo: u16 };
        fn nib(comptime xs: []const u4) u16 {
            var m: u16 = 0;
            for (xs) |x| m |= @as(u16, 1) << x;
            return m;
        }
        const RA = [8]Rect{
            .{ .hi = nib(&.{6}), .lo = nib(&.{ 6, 0xE }) }, // f n
            .{ .hi = nib(&.{7}), .lo = nib(&.{4}) }, // t
            .{ .hi = nib(&.{6}), .lo = nib(&.{ 1, 9 }) }, // a i
            .{ .hi = nib(&.{7}), .lo = nib(&.{2}) }, // r
            .{ .hi = nib(&.{0}), .lo = nib(&.{0xA}) }, // \n
            .{ .hi = nib(&.{2}), .lo = nib(&.{ 0xB, 0xD }) }, // + -
            .{ .hi = nib(&.{3}), .lo = nib(&.{0xA}) }, // :
            .{ .hi = nib(&.{3}), .lo = nib(&.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 }) }, // digit
        };
        const A_NTF: u8 = 0x03;
        const A_IRA: u8 = 0x0C;
        const A_NL = 4;
        const A_PLUS_MINUS = 5;
        const A_COLON = 6;
        const A_DIGIT = 7;
        // The first seven rectangles and `\` are exactly the bytes that are
        // no symbol char (`lexer.char_class`), the first three whitespace.
        const RB = [8]Rect{
            .{ .hi = nib(&.{0}), .lo = nib(&.{ 9, 0xA, 0xB, 0xC, 0xD }) }, // \t to \r
            .{ .hi = nib(&.{1}), .lo = nib(&.{ 0xC, 0xD, 0xE, 0xF }) }, // 0x1C to 0x1F
            .{ .hi = nib(&.{2}), .lo = nib(&.{ 0, 0xC }) }, // space ,
            .{ .hi = nib(&.{2}), .lo = nib(&.{ 2, 8, 9 }) }, // " ( )
            .{ .hi = nib(&.{ 3, 5, 7 }), .lo = nib(&.{0xB}) }, // ; [ {
            .{ .hi = nib(&.{ 4, 6 }), .lo = nib(&.{0}) }, // @ `
            .{ .hi = nib(&.{ 5, 7 }), .lo = nib(&.{ 0xD, 0xE }) }, // ] ^ } ~
            .{ .hi = nib(&.{2}), .lo = nib(&.{7}) }, // '
        };
        const B_WS: u8 = 0x07;
        const B_NOT_SYM: u8 = 0x7F;
        const B_APOS = 7;

        /// `{low-nibble table, high-nibble table}`: bit k of `lo[n]` / `hi[n]`
        /// is set iff nibble n is in rectangle k's low / high set.
        fn tables(comptime rs: [8]Rect) [2]V16 {
            var lo: [16]u8 = @splat(0);
            var hi: [16]u8 = @splat(0);
            for (rs, 0..) |r, k| {
                for (0..16) |n| {
                    if ((r.lo >> n) & 1 != 0) lo[n] |= 1 << k;
                    if ((r.hi >> n) & 1 != 0) hi[n] |= 1 << k;
                }
            }
            return .{ lo, hi };
        }
        const TA = tables(RA);
        const TB = tables(RB);
    } else void;

    /// The best classifier known at compile time: `neon` on aarch64,
    /// `ssse3` on x86_64 with SSSE3 and without AVX, else `portable`. With
    /// AVX2 the compiler's own `portable` code is the fastest measured: 20
    /// ns/block on Haswell, against 31 for `ssse3` and 45 for `portable` at
    /// SSE2. A baseline x86_64 build upgrades at run time: see `pick`.
    pub const native = if (builtin.target.cpu.arch == .aarch64) neon else if (CT_SSSE3 and !CT_AVX) ssse3 else portable;
};

const X86 = builtin.target.cpu.arch == .x86_64;
const CT_SSSE3 = X86 and std.Target.x86.featureSetHas(builtin.target.cpu.features, .ssse3);
const CT_AVX = X86 and std.Target.x86.featureSetHas(builtin.target.cpu.features, .avx);
const LLVM = builtin.zig_backend == .stage2_llvm;
/// An x86_64 build without SSSE3: `-Dcpu=baseline` (SSE2), which is what
/// nix and `dist` ship. Its builds pick `ssse3` at run time when the CPU has it.
const RUNTIME_SSSE3 = X86 and !CT_SSSE3 and LLVM;

/// Classifier choice made at run time, once per build or range (never per
/// block): call `build`/`indexRange` with `Picked(pick())` through an
/// `inline else` switch. Both arms are `Classifier.native` unless
/// `RUNTIME_SSSE3`.
pub const Pick = enum { native, ssse3 };

pub fn Picked(comptime p: Pick) type {
    return switch (p) {
        .native => Classifier.native,
        .ssse3 => if (RUNTIME_SSSE3) Classifier.ssse3 else Classifier.native,
    };
}

pub fn pick() Pick {
    return if (RUNTIME_SSSE3 and hasSsse3()) .ssse3 else .native;
}

/// The running CPU has SSSE3 (`false` off x86_64). Compile-time when the
/// build has it; otherwise CPUID once, cached.
pub fn hasSsse3() bool {
    if (!X86) return false;
    if (CT_SSSE3) return true;
    // 0 = not yet probed, 1 = no, 2 = yes. Monotonic is enough: every racing
    // prober stores the same value, and nothing else is published with it.
    // Cached because CPUID traps to the hypervisor in a VM, and value reads
    // (`read-string`, `(read)`) build a tape per form.
    const s = ssse3_probe.load(.monotonic);
    if (s != 0) return s == 2;
    const yes = cpuidEcx1() & (1 << 9) != 0; // CPUID.1:ECX.SSSE3[bit 9]
    ssse3_probe.store(if (yes) 2 else 1, .monotonic);
    return yes;
}

var ssse3_probe: std.atomic.Value(u8) = .init(0);

fn cpuidEcx1() u32 {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (eax),
          [_] "={ebx}" (ebx),
          [_] "={ecx}" (ecx),
          [_] "={edx}" (edx),
        : [_] "{eax}" (@as(u32, 1)),
          [_] "{ecx}" (@as(u32, 0)),
    );
    return ecx;
}

/// Blocks whose index a build keeps on the stack: `STACK_SMALL` covers value
/// reads and small sources in a 3 KiB frame, `STACK_LARGE` (a 96 KiB frame,
/// its own `noinline` function) every source up to 128 KiB, boot `core.clj`
/// included. Larger sources take the block indexes from `scratch`. A source
/// of one block is not counted at all (`buildOneBlock`).
pub const STACK_SMALL = 64;
pub const STACK_LARGE = 2048;

/// Builds the tape of `Tape.buildScalar` for `source`, classifying blocks with
/// `C` (a `Classifier`); `allocator` is also the scratch (`buildScratch`).
/// O(n) time; O(tokens + lines) space.
pub fn build(comptime C: type, allocator: Allocator, source: []const u8) tape.BuildError!Tape {
    return buildScratch(C, allocator, allocator, source);
}

/// `build` with the tape in `allocator` and transient state in `scratch`
/// (ADR 0002). Two passes, so the columns are allocated once at their final
/// size (clz#567): the first indexes every block, counts tokens and
/// newlines and keeps the block indexes (48 B per 64 source bytes; on the
/// stack up to `STACK_LARGE` blocks, else in `scratch`); the second emits
/// from the kept indexes. Only hard zones are read twice. A source of one
/// block takes one pass instead (`buildOneBlock`). With
/// `scratch == allocator` a source past `STACK_LARGE` blocks leaves its
/// block indexes behind in an arena. O(n) time; O(tokens + lines) space in
/// `allocator`, O(n) in `scratch`.
pub fn buildScratch(comptime C: type, allocator: Allocator, scratch: Allocator, source: []const u8) tape.BuildError!Tape {
    // Same guard as `buildScalar`: the token count (<= len + 1) must fit u32.
    if (source.len >= std.math.maxInt(u32)) return error.SourceTooLarge;
    const nblocks = (source.len + BLOCK - 1) / BLOCK;
    if (nblocks <= 1) return buildOneBlock(C, allocator, source);
    if (nblocks <= STACK_SMALL) return buildOnStack(C, STACK_SMALL, allocator, source);
    if (nblocks <= STACK_LARGE) return buildOnStack(C, STACK_LARGE, allocator, source);
    const recs = try unpoisoned.alloc(scratch, BlockIndex, nblocks);
    defer unpoisoned.free(scratch, BlockIndex, recs);
    return buildRecorded(C, allocator, source, recs);
}

/// `buildScratch` for a source of at most one block (a value read), in one
/// pass: counting cannot pay there. The columns take the worst case instead,
/// a token and a newline per byte: at most 64 * 13 B over the exact size, less
/// than the `SLACK` every build reserves on top of its counts (72 * 13 B),
/// where the second pass added a tenth to the instructions of such a build.
/// O(1).
fn buildOneBlock(comptime C: type, allocator: Allocator, source: []const u8) Allocator.Error!Tape {
    const len32: u32 = @intCast(source.len);
    const blocks: Blocks = .init(source);
    // `+ 1`: the `.eof` of `finishEof`.
    var out: Out = try .initSized(allocator, source.len + 1, source.len);
    errdefer out.deinit(allocator);
    const exit = try indexRangeTo(C, true, Out, allocator, &out, &blocks, source, .{}, len32);
    try out.reserveTokens(allocator, 2);
    finishEof(&out.toks, &out.ne, exit.cursor.st.mode == .string, len32);
    return out.finish(allocator, source);
}

/// `buildRecorded` with `N` block indexes in this frame.
noinline fn buildOnStack(comptime C: type, comptime N: usize, allocator: Allocator, source: []const u8) Allocator.Error!Tape {
    // A safe build fills an `undefined` local with 0xAA: 96 KiB written, and
    // every stack page under it faulted in, per build (+33% on `boot.tape`).
    // Pass 1 writes each slot before pass 2 reads it; nothing else is here to
    // check.
    @setRuntimeSafety(false);
    var recs: [N]BlockIndex = undefined;
    return buildRecorded(C, allocator, source, &recs);
}

/// The two passes of `buildScratch` over `recs` (one slot per source block).
///
/// Sizing invariant: pass 2 emits exactly what pass 1 counted. Both run
/// `indexRangeTo` over the same block indexes (`Replay.block` returns what
/// `Counter.block` stored) and the same `hardZone`, a function of `source`
/// and its start only, so every branch and every emitted mask is the same.
/// `Out.initSized` adds `SLACK` to each count, so each `reserveTokens` /
/// `reserveNewlines` ahead of an emission finds its capacity and nothing
/// regrows; the reserve calls stay, and are what keeps `emit`'s group-of-8
/// writes in bounds even if the counts were ever wrong.
fn buildRecorded(comptime C: type, allocator: Allocator, source: []const u8, recs: []BlockIndex) Allocator.Error!Tape {
    const len32: u32 = @intCast(source.len);
    const blocks: Blocks = .init(source);
    var counter: Counter = .{ .recs = recs };
    // Only its cursor is used: `Counter` does not count ends, so `clean` is not
    // meaningful (nor needed: the range is the whole source).
    const exit = try indexRangeTo(C, true, Counter, allocator, &counter, &blocks, source, .{}, len32);

    // `+ 1`: the `.eof` of `finishEof`.
    var out: Out = try .initSized(allocator, counter.nt + 1, counter.nn);
    errdefer out.deinit(allocator);
    var replay: Replay = .{ .out = &out, .recs = recs[0..counter.nrec] };
    // Its exit is not the build's: pass 2 never updates the region state.
    _ = try indexRangeTo(C, true, Replay, allocator, &replay, &blocks, source, .{}, len32);
    std.debug.assert(replay.next == counter.nrec);
    std.debug.assert(out.toks.len == counter.nt and out.nn == counter.nn);
    try out.reserveTokens(allocator, 2);
    finishEof(&out.toks, &out.ne, exit.cursor.st.mode == .string, len32);
    return out.finish(allocator, source);
}

/// The sequential build's state at byte `pos`, from which `indexRange`
/// resumes exactly: a token boundary, or a position inside a string.
pub const Cursor = struct {
    pos: u32 = 0,
    st: RState = .{},
    /// Token bit of byte `pos - 1`; read only when `pos` is block-aligned.
    last_t: M = 0,
    /// The end at `pos` is already emitted (a hard-zone resume point).
    end_emitted: bool = false,
};

/// Where `indexRange` stopped.
pub const Exit = struct {
    /// State at `hi`, or at a hard zone's resume point past `hi`.
    cursor: Cursor,
    /// A fresh `Cursor{ .pos = hi }` is exact: nothing is open at `hi`, every
    /// token ended before it, and no hard zone ran past it. Only meaningful
    /// at a split (`par_tape`: the byte before `hi` is a `\n` not preceded by
    /// a `\`).
    clean: bool,
};

/// Emits the tokens starting in [cur.pos, hi) — and the newlines, if
/// `emit_nl` — as the sequential build does, from state `cur`. Tokens are
/// complete except the last one open at `hi` (its end is the next range's);
/// a hard zone may run past `hi` (then `exit.cursor.pos > hi`). Blocks keep
/// the sequential alignment (bit i = byte 64k + i), so a resumed range
/// classifies exactly the blocks the whole-source build does.
/// O(hi - cur.pos) time.
pub fn indexRange(comptime C: type, comptime emit_nl: bool, allocator: Allocator, out: *Out, blocks: *const Blocks, source: []const u8, cur: Cursor, hi: u32) Allocator.Error!Exit {
    return indexRangeTo(C, emit_nl, Out, allocator, out, blocks, source, cur, hi);
}

/// `indexRange` into a sink `S`: `Out` (index and emit), or the two passes
/// of `buildScratch`, `Counter` (index, count, keep the block indexes) and
/// `Replay` (emit from the kept indexes).
fn indexRangeTo(comptime C: type, comptime emit_nl: bool, comptime S: type, allocator: Allocator, out: *S, blocks: *const Blocks, source: []const u8, cur: Cursor, hi: u32) Allocator.Error!Exit {
    // Passed through: a hard zone from an earlier range covers this one.
    if (cur.pos >= hi) return .{ .cursor = cur, .clean = false };
    // Every token open here or started since has ended iff the ends emitted
    // since equal the starts since, plus one for a string open at `cur.pos`
    // (its start was emitted before).
    const ne0 = out.endCount() + @intFromBool(cur.st.mode == .string);
    const nt0 = out.tokenCount();
    var st: RState = cur.st;
    var last_t: M = cur.last_t;
    var b: usize = cur.pos / BLOCK;
    var prev: Prev = if (b > 0) .at(C, blocks.ptr((b - 1) * BLOCK)) else .{};
    const nblocks = (@as(usize, hi) + BLOCK - 1) / BLOCK;

    // Resume point within block `b`: starts below `lo`, ends below `e_lo` are
    // already emitted (0 = whole block).
    var lo: u32 = cur.pos % BLOCK;
    var e_lo: u32 = lo + @intFromBool(cur.end_emitted);
    outer: while (b < nblocks) {
        const base = b * BLOCK;
        const base32: u32 = @intCast(base);
        const bp = blocks.ptr(base);
        const valid: M = if (hi - base >= BLOCK) ~@as(M, 0) else below(@intCast(hi - base));
        const blk = out.block(C, bp, valid, lo, &st, &last_t, &prev);
        try out.reserveTokens(allocator, SLACK);
        if (emit_nl) {
            try out.reserveNewlines(allocator, SLACK);
            out.emitNewlines(base32, blk.nl);
        }
        var s = blk.starts & above(lo);
        var e = blk.ends & above(e_lo);
        var h_bits = blk.hard & above(lo);
        while (h_bits != 0) {
            const h: u32 = @ctz(h_bits);
            out.emit(bp, base32, s & below(h), e & below(h + 1), blk);
            const r = try hardZone(S, allocator, out, source, base32 + h);
            try out.reserveTokens(allocator, SLACK);
            // Past a split: the next range resumes at `r`.
            if (r >= hi and hi < source.len) return .{ .cursor = .{ .pos = r, .end_emitted = true }, .clean = false };
            if (r < base + BLOCK) {
                const rr = r - base32;
                s &= above(rr);
                e &= above(rr + 1);
                h_bits &= above(rr);
            } else {
                // Resume in the block holding `r`; blocks in between only
                // contribute newlines.
                const nb = r / BLOCK;
                if (emit_nl) {
                    var k = b + 1;
                    while (k < nb and k < nblocks) : (k += 1) {
                        try out.reserveNewlines(allocator, SLACK);
                        out.emitNewlines(@intCast(k * BLOCK), byteBits(blocks.ptr(k * BLOCK), '\n'));
                    }
                }
                st = .{};
                if (nb < nblocks) prev = .at(C, blocks.ptr((nb - 1) * BLOCK));
                b = nb;
                lo = r - @as(u32, @intCast(nb * BLOCK));
                e_lo = lo + 1;
                continue :outer;
            }
        }
        out.emit(bp, base32, s, e, blk);
        b += 1;
        lo = 0;
        e_lo = 0;
    }
    return .{
        .cursor = .{ .pos = hi, .st = st, .last_t = last_t },
        .clean = st.mode == .none and st.skip == 0 and out.endCount() + nt0 == out.tokenCount() + ne0,
    };
}

/// EOF fixups on a complete token list (`ne` ends, capacity for one more
/// token): the end of a token running to EOF, lexer `.err` cases the index
/// cannot see (`string_open`: a string or regex runs to EOF), then the single
/// `.eof`.
pub fn finishEof(toks: *tape.TokenBuf, ne: *usize, string_open: bool, len32: u32) void {
    if (ne.* < toks.len) {
        toks.ends[ne.*] = len32;
        ne.* += 1;
    }
    std.debug.assert(ne.* == toks.len);
    if (toks.len > 0) {
        const l = toks.len - 1;
        // An unterminated string or regex runs to EOF as `.err`.
        if (string_open) toks.tags[l] = .err;
        // A lone `\` as the last byte is `.err`, not `.character`.
        if (toks.tags[l] == .character and toks.starts[l] + 1 == len32) toks.tags[l] = .err;
    }
    toks.tags[toks.len] = .eof;
    toks.starts[toks.len] = len32;
    toks.ends[ne.*] = len32;
    toks.len += 1;
    ne.* += 1;
}

inline fn above(p: u32) M {
    return if (p >= 64) 0 else ~@as(M, 0) << @intCast(p);
}
inline fn below(p: u32) M {
    return if (p >= 64) ~@as(M, 0) else (@as(M, 1) << @intCast(p)) - 1;
}
inline fn bit(p: u32) M {
    return @as(M, 1) << @intCast(p);
}
inline fn flag(x: bool, comptime p: u6) M {
    return @as(M, @intFromBool(x)) << p;
}

inline fn isSym(c: u8) bool {
    return lexer.char_class[c] & lexer.SYMBOL_CHAR != 0;
}
inline fn isWs(c: u8) bool {
    return lexer.char_class[c] & lexer.WHITESPACE != 0;
}
/// `bp[p]` is a symbol char that starts no Unicode whitespace: a token of
/// symbol chars open before it goes on. Reads `bp[p..p+3]`.
inline fn continues(bp: [*]const u8, p: usize) bool {
    return isSym(bp[p]) and !lexer.isUnicodeSpace(bp[p..][0..3]);
}
inline fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}
fn tagByte(t: TokenTag) u8 {
    return @backingInt(t);
}

/// Tag of a non-hard start, indexed by `(plus1 bit << 8) | first byte`.
/// With the bit set, `:` is `::` (`.auto_keyword`), `~` is `~@`
/// (`.splice_unquote`) and a digit starts a float; a `+`/`-` start with it is
/// a signed float, and `nil`/`true`/`false` are left to `patchTag`. Typed
/// entries, so `emit` stores them with no tag-range check.
const TAG_LUT: [512]TokenTag = blk: {
    @setEvalBranchQuota(10_000);
    var t: [512]TokenTag = @splat(.err);
    for (0..256) |i| {
        const c: u8 = @intCast(i);
        if (lexer.char_class[c] & lexer.SYMBOL_START != 0) t[i] = .symbol;
        if (isDigit(c)) t[i] = .integer;
    }
    t['('] = .lparen;
    t[')'] = .rparen;
    t['['] = .lbracket;
    t[']'] = .rbracket;
    t['{'] = .lbrace;
    t['}'] = .rbrace;
    t['\''] = .quote;
    t['`'] = .backtick;
    t['~'] = .unquote;
    t['@'] = .deref;
    t['^'] = .meta;
    t['"'] = .string;
    t['\\'] = .character;
    t[':'] = .keyword;
    @memcpy(t[256..], t[0..256]);
    t[256 + ':'] = .auto_keyword;
    t[256 + '~'] = .splice_unquote;
    for ('0'..'9' + 1) |c| t[256 + c] = .float;
    break :blk t;
};

comptime {
    std.debug.assert(tagByte(.integer) + 1 == tagByte(.float));
}

/// Tag of a `patch` start `p` whose first-byte tag is wrong, else null:
/// `+N`/`-N` → `.integer` (`.float` with `plus1`), `##` → `.float`, `#"` →
/// `.regex`, and `nil`/`true`/`false` (`kwTag`). Reads `bp[p..p+8]` (within
/// `READ_PAST`).
inline fn patchTag(bp: [*]const u8, p: u32, plus1: M) ?TokenTag {
    return switch (bp[p]) {
        '+', '-' => @fromBackingInt(@intCast(tagByte(.integer) + @as(u8, @intCast((plus1 >> @intCast(p)) & 1)))),
        '#' => if (bp[p + 1] == '#') .float else .regex,
        else => kwTag(bp, p),
    };
}

const NIL: u64 = std.mem.readInt(u24, "nil", .little);
const TRUE: u64 = std.mem.readInt(u32, "true", .little);
const FALSE: u64 = std.mem.readInt(u40, "false", .little);

/// `nil`/`true`/`false` at start `p` (a prefilter candidate), else null.
/// Reads `bp[p..p+8]` (within `READ_PAST`; `continues` at `p + 5` ends there).
inline fn kwTag(bp: [*]const u8, p: u32) ?TokenTag {
    const w = std.mem.readInt(u64, bp[p..][0..8], .little);
    if ((w & 0xFFFFFF) == NIL and !continues(bp, p + 3)) return .kw_nil;
    if ((w & 0xFFFFFFFF) == TRUE and !continues(bp, p + 4)) return .kw_true;
    if ((w & 0xFFFFFFFFFF) == FALSE and !continues(bp, p + 5)) return .kw_false;
    return null;
}

pub const Mode = enum(u8) { none, string, char_first, char_rest, comment };

/// Region state carried across blocks.
pub const RState = struct {
    mode: Mode = .none,
    /// Bytes at the start of the next block that belong to the string or char
    /// literal whatever they are: the one escaped by a `\` at the previous
    /// block's last byte, or the rest of a literal's three-byte whitespace.
    skip: u2 = 0,
};

/// `opaque_`: bytes inside strings, regex bodies and char literals (token
/// continuation). `comment`: `;` comment bytes (not tokens).
const Regions = struct { opaque_: M, comment: M };

/// String/char/comment resolution from bit `p0` over the sparse events `ev`
/// (`"` | `\` | `;`, of which `quote` are `"`) and `nl`. A block whose
/// events from `p0` on are all `"`, entered outside a char literal or
/// comment, resolves branch-free by `quoteRegions` in O(1) (clz#470); any
/// other block through the sequential event loop in O(events).
/// `sym` is the block's `Planes.sym` after `wideSpaces`.
inline fn regions(bp: [*]const u8, ev: M, quote: M, nl: M, sym: M, p0: u32, st: *RState) Regions {
    var opq: M = 0;
    var cmt: M = 0;
    var p: u32 = p0;
    if (st.skip != 0) {
        if (p == 0) {
            p = st.skip;
            opq |= below(p);
        }
        st.skip = 0;
    }
    const ev_p = ev & above(p);
    if ((ev_p & ~quote) == 0 and (st.mode == .none or st.mode == .string)) {
        return .{ .opaque_ = opq | quoteRegions(ev_p, p, st), .comment = 0 };
    }
    while (p < 64) {
        switch (st.mode) {
            .none => {
                const e = ev & above(p);
                if (e == 0) break;
                const i: u32 = @ctz(e);
                const c = bp[i];
                if (c == '"') {
                    st.mode = .string;
                    p = i + 1;
                } else if (c == '\\') {
                    st.mode = .char_first;
                    p = i + 1;
                } else {
                    st.mode = .comment;
                    p = i;
                }
            },
            .string => {
                // `;` inside a string is not an event.
                var e = ev & above(p);
                while (e != 0) {
                    const i: u32 = @ctz(e);
                    if (bp[i] != ';') break;
                    e &= e - 1;
                }
                if (e == 0) {
                    opq |= above(p);
                    p = 64;
                    break;
                }
                const i: u32 = @ctz(e);
                if (bp[i] == '"') {
                    opq |= above(p) & below(i + 1);
                    st.mode = .none;
                    p = i + 1;
                } else {
                    // `\` escapes the next byte, possibly the next block's bit 0.
                    opq |= above(p) & below(i + 2);
                    p = i + 2;
                    if (p == 65) st.skip = 1;
                }
            },
            .char_first => {
                // The first character after `\` always belongs to the
                // literal, a whitespace one of three bytes whole (possibly
                // into the next block).
                const n: u32 = if (lexer.isUnicodeSpace(bp[p..][0..3])) 3 else 1;
                opq |= above(p) & below(p + n);
                p += n;
                if (p > 64) st.skip = @intCast(p - 64);
                st.mode = .char_rest;
            },
            .char_rest => {
                const e = ~sym & above(p);
                if (e == 0) {
                    opq |= above(p);
                    p = 64;
                    break;
                }
                const i: u32 = @ctz(e);
                opq |= above(p) & below(i);
                st.mode = .none;
                p = i;
            },
            .comment => {
                const e = nl & above(p);
                if (e == 0) {
                    cmt |= above(p);
                    p = 64;
                    break;
                }
                const i: u32 = @ctz(e);
                cmt |= above(p) & below(i);
                st.mode = .none;
                p = i;
            },
        }
    }
    return .{ .opaque_ = opq, .comment = cmt };
}

/// String bytes of a block from bit `p` whose only events are the quotes `q`
/// (all `>= p`), entered in mode `.none` or `.string`; leaves `st.mode` as
/// the mode after the block. Between consecutive quotes the mode alternates,
/// so a byte is opaque iff an odd number of quotes precede it in the block
/// (exclusive prefix xor), flipped by a string open at `p`: the closing `"`
/// is opaque, the opening one is not. Bits below `p` stay clear, as in the
/// event loop. O(1): six shift-xor steps and a popcount, no branch.
inline fn quoteRegions(q: M, p: u32, st: *RState) M {
    const open: M = @intFromBool(st.mode == .string);
    st.mode = if ((open ^ @popCount(q)) & 1 != 0) .string else .none;
    return ((prefixXor(q) << 1) ^ (0 -% open)) & above(p);
}

/// Bit i of the result is the xor of bits `0..i` of `x` (carry-less
/// multiply by all-ones). O(1): log2(64) shift-xor steps.
inline fn prefixXor(x: M) M {
    var y = x;
    inline for (.{ 1, 2, 4, 8, 16, 32 }) |k| y ^= y << k;
    return y;
}

/// Planes of the previous block carried into the next (bits 62/63 used, but
/// for `space`).
const Prev = struct {
    sym: M = 0,
    apos: M = 0,
    tilde: M = 0,
    /// Bits 0 and 1: bytes of the next block that end a Unicode whitespace
    /// character begun in this one.
    space: M = 0,

    /// Of the block at `bp`, not the first of its input. The bits of a
    /// whitespace character begun before the block are missing: they are
    /// bits 0 and 1 of planes of which only 62 and 63 are used.
    fn at(comptime C: type, bp: [*]const u8) Prev {
        var p = C.classify(bp[0..BLOCK]);
        const space = wideSpaces(bp, 0, &p);
        return .{ .sym = p.sym, .apos = p.apos, .tilde = p.tilde, .space = space };
    }
};

/// Moves the bytes of the block's Unicode whitespace characters from
/// `p.sym` to `p.ws`, so that every mask after this sees them as it sees a
/// space; `carry` holds the ones begun in the block before (`Prev.space`).
/// Returns this block's own carry. O(1) for a block of ASCII, else O(bytes
/// 0xE1 to 0xE3).
inline fn wideSpaces(bp: [*]const u8, carry: M, p: *Planes) M {
    const v: V = bp[0..BLOCK].*;
    if (carry == 0 and !anyHigh(v)) return 0;
    // lane 0 = LSB (little-endian; asserted at file scope).
    var leads: M = @bitCast(v -% @as(V, @splat(0xE1)) <= @as(V, @splat(0xE3 - 0xE1)));
    var spaces = carry;
    var out: M = 0;
    while (leads != 0) : (leads &= leads - 1) {
        const i: u32 = @ctz(leads);
        if (!lexer.isUnicodeSpace(bp[i..][0..3])) continue;
        spaces |= @as(M, 0b111) << @intCast(i);
        if (i > 61) out = @as(M, 0b111) >> @intCast(64 - i);
    }
    p.sym &= ~spaces;
    p.ws |= spaces;
    return out;
}

/// Whether a byte of `v` is >= 0x80, in the cheapest form the target has:
/// `umaxv` on aarch64, a sign mask elsewhere (`pmovmskb`).
inline fn anyHigh(v: V) bool {
    if (builtin.target.cpu.arch == .aarch64) return @reduce(.Max, v) >= 0x80;
    return @as(M, @bitCast(v >= @as(V, @splat(0x80)))) != 0;
}

/// One block's index. `starts`/`ends`: the k-th start pairs with the k-th
/// end. `hard`: starts owned by the hard zones. `plus1`: `::`/`~@` and float
/// starts (tag + 1). `patch`: starts whose first-byte tag may be wrong
/// (`patchTag`): `nil`/`true`/`false` prefilter hits, signed numbers, `##`,
/// `#"` (set bits that are no start are never emitted).
const BlockIndex = struct { starts: M, ends: M, hard: M, plus1: M, nl: M, patch: M };

/// Index of the block at `bp` (`bp[0..64+READ_PAST]` readable), bits below
/// `valid`'s set bits only: no start, end or hard start at or past a range
/// end `hi` inside the block, and `st` is left as the region state at `hi`
/// (no event past it; a comment open at `hi` ends at the `\n` before it).
/// `nl` is unmasked: only whole-source builds emit it. Regions start at bit
/// `p0`. `last_t` carries the previous block's token bit 63; `prev` its planes.
inline fn index(comptime C: type, bp: [*]const u8, valid: M, p0: u32, st: *RState, last_t: *M, prev: *Prev) BlockIndex {
    var r = C.classify(bp[0..BLOCK]);
    const pv = prev.*;
    const space = wideSpaces(bp, pv.space, &r);
    prev.* = .{ .sym = r.sym, .apos = r.apos, .tilde = r.tilde, .space = space };

    const n1 = bp[BLOCK];
    const n2 = bp[BLOCK + 1];
    // Symbol chars shifted to "previous byte" / "byte before that".
    const p_sc = (r.sym << 1) | (pv.sym >> 63);
    const p_sc2 = (r.sym << 2) | (pv.sym >> 62);
    const as0 = r.sym & ~p_sc;
    // `'` starting an atom, and the byte after it (a fresh atom start).
    const qs0 = as0 & r.apos;
    const pq = ((r.apos << 1) | (pv.apos >> 63)) & ~p_sc2;
    const atom_start = as0 | (r.sym & pq);
    const atom_cont = r.sym & p_sc & ~pq;
    const colon_start = r.colon & atom_start;
    const n_digit = (r.digit >> 1) | flag(isDigit(n1), 63);
    const n_colon = (r.colon >> 1) | flag(n1 == ':', 63);
    const n_apos = (r.apos >> 1) | flag(n1 == '\'', 63);
    const n_at = (r.at >> 1) | flag(n1 == '@', 63);
    const hash_start = atom_start & r.hash;
    var sym_float: M = 0;
    var regex: M = 0;
    if (hash_start != 0) {
        // `##Inf`: the atom is the lexer's token (`##` + symbol chars),
        // `.float`, but for `###`, a `##` before another dispatch: hard.
        const n_hash2 = (r.hash >> 2) | flag(n1 == '#', 62) | flag(n2 == '#', 63);
        sym_float = hash_start & ((r.hash >> 1) | flag(n1 == '#', 63)) & ~n_hash2;
        // `#"` with the `"` in this block and range (so never bit 63: that
        // `#` stays hard): the `"` opens a string region and continues the
        // `#`'s token, `.regex`, if that `#` is `live` (in `\#"s"` it is
        // a character and the `"` starts a token).
        regex = hash_start & (r.quote >> 1) & (valid >> 1);
    }
    const sign_num = atom_start & r.plus_minus & n_digit;
    // Hard: other `#` dispatch at an atom start, `''`; numbers below.
    var hard = (hash_start & ~sym_float & ~regex) | (qs0 & n_apos);

    const ev = (r.quote | r.bslash | r.semi) & valid;
    const rg = regions(bp, ev, r.quote, r.nl, r.sym, p0, st);
    const opq = rg.opaque_ & valid;
    const cmt = rg.comment;
    const live = ~opq & ~cmt;
    // `~@`, unless the `~` is a character or comment (`\~@x`).
    const tilde = r.tilde & live;
    const cont_out = atom_cont | (r.at & ((tilde << 1) | (pv.tilde >> 63)));
    prev.tilde = tilde;

    // Numbers stay on the index as `[+-]?\d+(\.\d*)?` ending inside the
    // block (`readNumber` without its suffix rules); otherwise the start is
    // hard. `float` marks the ones with a `.`.
    const num = atom_start & (r.digit | sign_num);
    var float: M = 0;
    if (num != 0) {
        const t = atom_cont +% (num << 1);
        const num_cont = atom_cont & ~t;
        const bad = num_cont & ~r.digit;
        if (bad != 0) {
            // A carry entering at bit p runs up through the digit
            // continuations and lands on the first non-digit at or after p
            // (`bad` and `dc` are disjoint): in `bad` iff inside the atom.
            const dc = num_cont & r.digit;
            const first = (dc +% (num << 1)) & bad;
            const dot = first & byteBits(bp, '.');
            // A number's first non-digit inside the atom is a `.` (a float)
            // or ends the lexer's token there (hard), as does any non-digit
            // after that `.`.
            const second = (dc +% (dot << 1)) & bad;
            const hard_num = ownerStarts(num_cont, (first & ~dot) | second);
            hard |= hard_num;
            float = ownerStarts(num_cont, dot) & ~hard_num;
        }
        if (((num_cont | num) >> 63) & 1 != 0 and isSym(n1)) {
            hard |= bit(63 - @as(u32, @clz(num)));
        }
    }
    hard &= live & valid;
    // `.float` = `.integer` + 1: a float start adds 1 to its start tag.
    const plus1 = (r.tilde & n_at) | (colon_start & n_colon) | float;

    const tok = (~r.ws | opq) & ~cmt & valid;
    const cont = (cont_out & live) | opq | ((regex & live) << 1);
    const starts = tok & ~cont;
    // Past `valid` no end: the end at `hi` of a token open there is the next
    // range's (at EOF, `finishEof` emits it).
    const ends = ((tok << 1) | last_t.*) & (starts | ~tok) & valid;
    last_t.* = tok >> 63;
    const n1_ira = n1 == 'i' or n1 == 'r' or n1 == 'a';
    const kw_cand = r.ntf & ((r.ira >> 1) | flag(n1_ira, 63));
    return .{ .starts = starts, .ends = ends, .hard = hard, .plus1 = plus1, .nl = r.nl, .patch = kw_cand | sign_num | sym_float | regex };
}

/// The start bit of each number holding a bit of `x` (at most one per number;
/// `x` within `num_cont`): bit-reversed, a carry from the `x` bit runs through
/// the continuation bits and lands on the start, the first bit outside them.
/// O(1).
inline fn ownerStarts(num_cont: M, x: M) M {
    const p = @bitReverse(num_cont);
    return @bitReverse((p +% @bitReverse(x)) & ~p);
}

/// Bits of the bytes `c` in the block at `bp`: newlines of blocks skipped by
/// the fallback, and `.` in blocks with a number to check (a plane would cost
/// every block).
inline fn byteBits(bp: [*]const u8, comptime c: u8) M {
    const v: V = bp[0..BLOCK].*;
    // lane 0 = LSB (little-endian; asserted at file scope).
    return @bitCast(v == @as(V, @splat(c)));
}

/// Output columns. `toks.len` counts starts/tags; `ne` counts ends (they
/// pair up by index and are equal at the end of `build`).
pub const Out = struct {
    toks: tape.TokenBuf,
    ne: usize = 0,
    nls: []u32,
    nn: usize = 0,
    /// Hard zones entered and tokens they left to the scalar `Lexer`
    /// (clz#469's fallback count), counted in test builds only
    /// (`COUNT_DIAG`). Whole-source builds only; per range in `par_tape`.
    diag: Diag = .{},

    pub const Diag = struct { hard_zones: u32 = 0, lexer_fallbacks: u32 = 0 };

    /// Columns for `nt` tokens and `nn` newlines, each plus the `SLACK` every
    /// emission reserves, so a build that emits no more never regrows
    /// (`buildRecorded`: the exact counts; `buildOneBlock`: the worst case).
    /// An arena gets one node the size of the whole tape (`tape.presize`).
    fn initSized(allocator: Allocator, nt: usize, nn: usize) Allocator.Error!Out {
        try tape.presize(allocator, nt + SLACK, nn + SLACK);
        var toks: tape.TokenBuf = try .init(allocator, nt + SLACK);
        errdefer toks.deinit(allocator);
        const nls = try unpoisoned.alloc(allocator, u32, nn + SLACK);
        return .{ .toks = toks, .nls = nls };
    }

    /// No columns: a range that contributes no tokens (`par_tape`).
    pub const empty: Out = .{ .toks = .{ .tags = &.{}, .starts = &.{}, .ends = &.{} }, .nls = &.{} };

    /// Token columns only (`indexRange` with `emit_nl = false`), `cap` tokens
    /// plus `SLACK`.
    pub fn initTokens(allocator: Allocator, cap: usize) Allocator.Error!Out {
        return .{ .toks = try .init(allocator, cap + SLACK), .nls = &.{} };
    }

    pub fn deinit(self: *Out, allocator: Allocator) void {
        self.toks.deinit(allocator);
        unpoisoned.free(allocator, u32, self.nls);
    }

    fn reserveTokens(self: *Out, allocator: Allocator, extra: usize) Allocator.Error!void {
        while (@max(self.toks.len, self.ne) + extra > self.toks.tags.len) {
            @branchHint(.cold);
            try self.toks.grow(allocator);
        }
    }

    fn reserveNewlines(self: *Out, allocator: Allocator, extra: usize) Allocator.Error!void {
        if (self.nn + extra > self.nls.len) {
            @branchHint(.cold);
            self.nls = try allocator.realloc(self.nls, @max(self.nls.len * 2, self.nn + extra));
        }
    }

    /// Emits starts+tags of `starts` and ends of `ends` (block at `bp`, file
    /// offset `base`; tag masks from `blk`). One loop writes both in groups
    /// of 8, the larger count rounded up, into the `SLACK` reserved before
    /// each call (the counts are close: a token starts and ends in the same
    /// call unless it crosses its edge, so one loop exit serves both).
    /// O(bits) per call.
    ///
    /// Stores go through raw column pointers, with no per-element bounds
    /// check. Bound: a call writes starts/tags at `toks.len ..< toks.len +
    /// 64` and ends at `ne ..< ne + 64` at most (a mask has <= 64 bits, the
    /// groups of 8 round the larger count up to at most 64), so it needs
    /// `max(toks.len, ne) + BLOCK` entries in each of the three columns.
    /// Every call site runs `reserveTokens(SLACK)` first (`SLACK >= BLOCK`),
    /// and `TokenBuf` keeps the columns the same length; both are asserted
    /// here once per call (a checked panic in safe builds, not a silent
    /// overrun). The dense worst case (every byte a token) is pinned by
    /// `test/reader_tape_index_test.zig`.
    inline fn emit(self: *Out, bp: [*]const u8, base: u32, starts: M, ends: M, blk: BlockIndex) void {
        const plus1 = blk.plus1;
        const ns = self.toks.len;
        const cs: usize = @popCount(starts);
        std.debug.assert(@max(ns, self.ne) + BLOCK <= self.toks.tags.len);
        std.debug.assert(self.toks.starts.len == self.toks.tags.len and self.toks.ends.len == self.toks.tags.len);
        const tags = self.toks.tags.ptr;
        const sp = self.toks.starts.ptr;
        const ep = self.toks.ends.ptr;
        const ce: usize = @popCount(ends);
        const ne = self.ne;
        var s = starts;
        var e = ends;
        var g: usize = 0;
        while (true) {
            inline for (0..8) |j| {
                const p: u32 = @ctz(s);
                // p == 64 past the last bit: a slack write, overwritten later.
                // `+%`: `base + 64` wraps for a source within 64 bytes of
                // 2^32; only such slack values can wrap.
                const pp: u6 = @truncate(p);
                sp[ns + g + j] = base +% p;
                const hi: u9 = @as(u9, @as(u1, @truncate(plus1 >> pp))) << 8;
                tags[ns + g + j] = TAG_LUT[hi | bp[pp]];
                s &= s -% 1;
                ep[ne + g + j] = base +% @ctz(e); // `+%`: see starts.
                e &= e -% 1;
            }
            g += 8;
            if (g >= @max(cs, ce)) break;
        }
        var c = starts & blk.patch;
        while (c != 0) : (c &= c - 1) {
            const p: u32 = @ctz(c);
            if (patchTag(bp, p, plus1)) |t| tags[ns + @popCount(starts & below(p))] = t;
        }
        self.toks.len += cs;

        self.ne = ne + ce;
    }

    /// Emits the newline offsets of `nl`, like `emit` (groups of 8 into
    /// slack): unchecked stores at `nn ..< nn + 64` at most, covered by the
    /// `reserveNewlines(SLACK)` before every call and asserted here.
    inline fn emitNewlines(self: *Out, base: u32, nl: M) void {
        const c: usize = @popCount(nl);
        std.debug.assert(self.nn + BLOCK <= self.nls.len);
        const np = self.nls.ptr;
        var m = nl;
        var k = self.nn;
        while (true) {
            inline for (0..8) |j| {
                np[k + j] = base +% @ctz(m); // `+%`: slack as in `emit`.
                m &= m -% 1;
            }
            k += 8;
            if (k >= self.nn + c) break;
        }
        self.nn += c;
    }

    /// Shrinks every column to its count and moves ownership into the `Tape`.
    /// On error the columns stay valid for `deinit`.
    fn finish(self: *Out, allocator: Allocator, source: []const u8) Allocator.Error!Tape {
        self.nls = try allocator.realloc(self.nls, self.nn);
        return self.toks.finish(allocator, self.nls, source);
    }

    // The rest of the sink interface of `indexRangeTo`.

    inline fn block(_: *Out, comptime C: type, bp: [*]const u8, valid: M, p0: u32, st: *RState, last_t: *M, prev: *Prev) BlockIndex {
        return index(C, bp, valid, p0, st, last_t, prev);
    }

    /// One hard-zone token; capacity from `reserveTokens(1)`.
    inline fn hardToken(self: *Out, tag: TokenTag, start: u32, end: u32) void {
        self.toks.tags[self.toks.len] = tag;
        self.toks.starts[self.toks.len] = start;
        self.toks.ends[self.ne] = end;
        self.toks.len += 1;
        self.ne += 1;
    }

    inline fn tokenCount(self: *const Out) usize {
        return self.toks.len;
    }

    inline fn endCount(self: *const Out) usize {
        return self.ne;
    }
};

/// Pass 1 of `buildScratch`: the sink that counts the tokens and newlines
/// `Out` would emit and keeps each block's index in `recs`, in the order
/// `indexRangeTo` asks for them (at most one per source block: its block
/// number only grows). Ends are not counted: every token has one.
const Counter = struct {
    recs: []BlockIndex,
    nrec: usize = 0,
    nt: usize = 0,
    nn: usize = 0,
    diag: Out.Diag = .{},

    inline fn block(self: *Counter, comptime C: type, bp: [*]const u8, valid: M, p0: u32, st: *RState, last_t: *M, prev: *Prev) BlockIndex {
        const blk = index(C, bp, valid, p0, st, last_t, prev);
        self.recs[self.nrec] = blk;
        self.nrec += 1;
        return blk;
    }

    inline fn reserveTokens(_: *Counter, _: Allocator, _: usize) Allocator.Error!void {}

    inline fn reserveNewlines(_: *Counter, _: Allocator, _: usize) Allocator.Error!void {}

    inline fn emit(self: *Counter, _: [*]const u8, _: u32, starts: M, _: M, _: BlockIndex) void {
        self.nt += @popCount(starts);
    }

    inline fn emitNewlines(self: *Counter, _: u32, nl: M) void {
        self.nn += @popCount(nl);
    }

    inline fn hardToken(self: *Counter, _: TokenTag, _: u32, _: u32) void {
        self.nt += 1;
    }

    inline fn tokenCount(self: *const Counter) usize {
        return self.nt;
    }

    inline fn endCount(_: *const Counter) usize {
        return 0;
    }
};

/// Pass 2 of `buildScratch`: `Out`, with each block's index taken from
/// `recs` instead of computed (the region state of `indexRangeTo` goes
/// unused).
const Replay = struct {
    out: *Out,
    recs: []const BlockIndex,
    next: usize = 0,
    diag: Out.Diag = .{},

    inline fn block(self: *Replay, comptime _: type, _: [*]const u8, _: M, _: u32, _: *RState, _: *M, _: *Prev) BlockIndex {
        const blk = self.recs[self.next];
        self.next += 1;
        return blk;
    }

    inline fn reserveTokens(self: *Replay, allocator: Allocator, extra: usize) Allocator.Error!void {
        return self.out.reserveTokens(allocator, extra);
    }

    inline fn reserveNewlines(self: *Replay, allocator: Allocator, extra: usize) Allocator.Error!void {
        return self.out.reserveNewlines(allocator, extra);
    }

    inline fn emit(self: *Replay, bp: [*]const u8, base: u32, starts: M, ends: M, blk: BlockIndex) void {
        self.out.emit(bp, base, starts, ends, blk);
    }

    inline fn emitNewlines(self: *Replay, base: u32, nl: M) void {
        self.out.emitNewlines(base, nl);
    }

    inline fn hardToken(self: *Replay, tag: TokenTag, start: u32, end: u32) void {
        self.out.hardToken(tag, start, end);
    }

    inline fn tokenCount(self: *const Replay) usize {
        return self.out.toks.len;
    }

    inline fn endCount(self: *const Replay) usize {
        return self.out.ne;
    }
};

/// Emits the tokens from hard start `h` until the resume rule holds (see
/// module doc); returns the resume offset `r`. Each token is `inlineToken`'s
/// or, failing that, the scalar `Lexer`'s.
fn hardZone(comptime S: type, allocator: Allocator, out: *S, source: []const u8, h: u32) Allocator.Error!u32 {
    @branchHint(.unlikely);
    if (COUNT_DIAG) out.diag.hard_zones += 1;
    var lx = lexer.Lexer.init(source);
    var p = h;
    while (true) {
        try out.reserveTokens(allocator, 1);
        // `h`, and every later `p` the loop continues from, is a true token
        // start: no whitespace or comment is skipped.
        const t = (if (source[p] == '#') inlineToken(&lx, p) else null) orelse lexed: {
            lx.pos = p;
            const tok = lx.next();
            if (COUNT_DIAG) out.diag.lexer_fallbacks += 1;
            std.debug.assert(lx.tok_start == p);
            std.debug.assert(tok.tag != .eof);
            break :lexed Inline{ .tag = tok.tag, .end = lx.pos };
        };
        out.hardToken(t.tag, p, t.end);
        p = t.end;
        if (p >= source.len or !isSym(source[p]) or !isSym(source[p - 1]) or lexer.unicodeSpaceAt(source, p) != 0) return p;
    }
}

const Inline = struct { tag: TokenTag, end: u32 };

/// The token `Lexer.next` reads at a `#` token start `p`, for the
/// fixed-prefix dispatch forms (clz#469): `#(` `#{` `#_` `#'` `#^` `#?` `#?@`
/// `##…` `#"…"`.
/// Null for everything else, which the scalar `Lexer` reads (one copy of
/// `readNumber`/`readSymbol`). `lx` is the zone's lexer over the source (its
/// `pos` is scratch). Guarded by the differential against
/// `Tape.buildScalar`. O(token length).
fn inlineToken(lx: *lexer.Lexer, p: u32) ?Inline {
    const source = lx.source;
    if (p + 1 >= source.len) return null;
    return switch (source[p + 1]) {
        '(' => .{ .tag = .hash_fn, .end = p + 2 },
        '{' => .{ .tag = .hash_set, .end = p + 2 },
        '_' => .{ .tag = .hash_discard, .end = p + 2 },
        '\'' => .{ .tag = .var_quote, .end = p + 2 },
        '^' => .{ .tag = .meta, .end = p + 2 },
        '?' => if (p + 2 < source.len and source[p + 2] == '@')
            .{ .tag = .hash_cond_splice, .end = p + 3 }
        else
            .{ .tag = .hash_cond, .end = p + 2 },
        '#' => .{ .tag = .float, .end = if (p + 2 < source.len and source[p + 2] == '#') p + 2 else symbolEnd(source, p + 2) },
        '"' => regex: {
            lx.pos = p + 2;
            const tok = lx.readStringAs(.regex, p + 1);
            break :regex .{ .tag = tok.tag, .end = lx.pos };
        },
        else => null,
    };
}

/// End of the symbol-char run from `i`. O(run length).
fn symbolEnd(source: []const u8, i: u32) u32 {
    var e = i;
    while (e < source.len and isSym(source[e]) and lexer.unicodeSpaceAt(source, e) == 0) e += 1;
    return e;
}

/// Block byte pointers with `ptr(base)[0 .. 64 + READ_PAST]` readable without
/// leaving `source`: a block whose over-read would pass the end of `source`
/// is served from `tail`, a copy of the source suffix padded with spaces (a
/// token at the end of the source ends there, as before any space). Only the last two blocks can be such blocks.
pub const Blocks = struct {
    src: []const u8,
    /// First block base served from `tail`.
    tail_base: usize,
    tail: [2 * BLOCK + READ_PAST]u8,

    pub fn init(src: []const u8) Blocks {
        // Smallest block base `b` with `b + 64 + READ_PAST > src.len`; never
        // past the last block (`floor((len - 8) / 64) * 64 < len`).
        const tb = if (src.len < BLOCK + READ_PAST) 0 else ((src.len - BLOCK - READ_PAST) / BLOCK + 1) * BLOCK;
        var self: Blocks = .{ .src = src, .tail_base = tb, .tail = @splat(' ') };
        @memcpy(self.tail[0 .. src.len - tb], src[tb..]);
        return self;
    }

    inline fn ptr(self: *const Blocks, base: usize) [*]const u8 {
        if (base >= self.tail_base) return self.tail[base - self.tail_base ..].ptr;
        return self.src[base..].ptr;
    }
};
