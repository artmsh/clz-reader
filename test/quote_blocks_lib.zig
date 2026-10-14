//! Sources built 64-byte block by block for the stage-1 region pass
//! (clz#470): a block whose only region events are `"` resolves by a prefix
//! xor, any other by the event loop. Byte-level random sources almost never
//! yield such a block, so each block picks a regime (quote-only, mixed, no
//! events) and the seams between regimes get forced edge cases: a quote at
//! bit 0 or 63, an escape at bit 63 (`skip0`), `#"` across the edge, a
//! comment or char literal running into a quote-only block. `Coverage`
//! counts what a source exercised, derived from the scalar tape.
const std = @import("std");
const reader = @import("clz_reader");
const Tape = reader.tape.Tape;

const BLOCK = 64;

/// Pieces, not bytes: multibyte UTF-8 stays whole unless a block edge or a
/// truncation splits it.
const QUOTE_ONLY = [_][]const u8{ "\"", "\"", "\"", "\"", "\"", "a", "b", "x", " ", " ", "\n", "#", "#\"", "(", ")", "é", "😀", ":k", "1", "nil" };
const MIXED = QUOTE_ONLY ++ [_][]const u8{ "\\", "\\", "\\\"", "\\\\", ";", ";", "; c\n", "\\a", "\\n", "\\\n" };
const QUIET = [_][]const u8{ "a", "b", " ", "\n", "é", "(", ")", "1" };

/// Appends `blocks` blocks (plus a short tail) to `buf`. O(len).
pub fn generate(rng: std.Random, buf: []u8, blocks: usize) []u8 {
    const n = @min(buf.len, blocks * BLOCK + rng.uintAtMost(usize, BLOCK));
    var i: usize = 0;
    while (i < n) {
        const pieces: []const []const u8 = switch (rng.uintLessThan(u8, 8)) {
            0...4 => &QUOTE_ONLY,
            5...6 => &MIXED,
            else => &QUIET,
        };
        const end = @min(n, (i / BLOCK + 1) * BLOCK);
        while (i < end) {
            const p = pieces[rng.uintLessThan(usize, pieces.len)];
            const k = @min(p.len, n - i);
            @memcpy(buf[i..][0..k], p[0..k]);
            i += k;
        }
    }
    // Seams: each block edge gets one forced shape with probability 1/2.
    var e: usize = BLOCK;
    while (e + 2 <= n) : (e += BLOCK) {
        switch (rng.uintLessThan(u8, 14)) {
            0 => buf[e] = '"', // quote at bit 0
            1 => buf[e - 1] = '"', // quote at bit 63
            2 => { // escape at bit 63, quote at bit 0 (`skip0` inside a string)
                buf[e - 1] = '\\';
                buf[e] = '"';
            },
            3 => { // `#"` with its `"` at bit 0
                buf[e - 1] = '#';
                buf[e] = '"';
            },
            4 => { // `#"` ending at bit 63
                buf[e - 2] = '#';
                buf[e - 1] = '"';
            },
            5 => buf[e - 1] = ';', // a comment into the next block
            6 => { // a char literal into the next block
                buf[e - 2] = ' ';
                buf[e - 1] = '\\';
            },
            else => {},
        }
    }
    return buf[0..n];
}

/// What a source exercised, per block from bit 0 (whole-source build).
pub const Coverage = struct {
    blocks: u64 = 0,
    /// Blocks whose events are all `"` (at least one).
    quote_only: u64 = 0,
    /// Quote-only blocks entered inside a string or regex body.
    in_string: u64 = 0,
    /// ... with bit 0 escaped by the previous block's last byte.
    skip0: u64 = 0,
    /// Quote-only blocks entered in a comment or char literal (event loop).
    in_comment: u64 = 0,
    in_char: u64 = 0,
    /// Quote-only blocks with a `"` at bit 0 / bit 63.
    quote_bit0: u64 = 0,
    quote_bit63: u64 = 0,
    /// Quote-only blocks holding the `"` of a `#"` regex.
    regex_quote: u64 = 0,

    pub fn add(self: *Coverage, o: Coverage) void {
        inline for (@typeInfo(Coverage).@"struct".field_names) |name| @field(self, name) += @field(o, name);
    }

    pub fn complete(self: Coverage) bool {
        inline for (@typeInfo(Coverage).@"struct".field_names) |name| if (@field(self, name) == 0) return false;
        return true;
    }
};

/// Coverage of `src` from its scalar tape `t`: a block's entry state is the
/// token (or comment) holding the byte before it. O(len + tokens).
pub fn coverage(src: []const u8, t: Tape) Coverage {
    var c: Coverage = .{};
    var k: usize = 0; // first token not ending before the current block
    var base: usize = 0;
    while (base < src.len) : (base += BLOCK) {
        c.blocks += 1;
        const blk = src[base..@min(src.len, base + BLOCK)];
        if (std.mem.indexOfAny(u8, blk, "\\;") != null) continue;
        if (std.mem.indexOfScalar(u8, blk, '"') == null) continue;
        c.quote_only += 1;
        if (blk[0] == '"') c.quote_bit0 += 1;
        if (blk.len == BLOCK and blk[BLOCK - 1] == '"') c.quote_bit63 += 1;
        if (base == 0) continue;
        while (k + 1 < t.starts.len and t.ends[k] < base) k += 1;
        // A `"` whose previous byte is a `#` starting a regex token.
        for (blk, 0..) |ch, i| {
            const at = base + i;
            if (ch == '"' and at > 0 and src[at - 1] == '#' and tokenAt(t, k, at - 1) == .regex) c.regex_quote += 1;
        }
        // Token holding byte `base - 1`, if any.
        if (tokenHolding(t, k, base - 1)) |j| {
            const st = t.starts[j];
            // Position of the opening `"` of a string, regex or unterminated one.
            const oq: usize = if (src[st] == '"') st else if (src[st] == '#' and st + 1 < src.len and src[st + 1] == '"') st + 1 else src.len;
            switch (t.tags[j]) {
                // A string closing at `base - 1` leaves the block outside it.
                .string, .regex, .err => if (oq < base and base < t.ends[j]) {
                    c.in_string += 1;
                    if (oddEscapeRun(src, oq + 1, base)) c.skip0 += 1;
                },
                // A char literal ends at a delimiter: one ending at
                // `base - 1` is still open when the block starts.
                .character => c.in_char += 1,
                else => {},
            }
        } else if (inComment(src, t, k, base)) c.in_comment += 1;
    }
    return c;
}

fn tokenHolding(t: Tape, k0: usize, pos: usize) ?usize {
    var j = k0;
    while (j < t.starts.len and t.starts[j] <= pos) : (j += 1) {
        if (pos < t.ends[j]) return j;
    }
    return null;
}

fn tokenAt(t: Tape, k0: usize, pos: usize) ?reader.lexer.TokenTag {
    var j = if (k0 > 0) k0 - 1 else 0;
    while (j < t.starts.len and t.starts[j] <= pos) : (j += 1) {
        if (t.starts[j] == pos) return t.tags[j];
    }
    return null;
}

/// Bytes between tokens are whitespace or comments: `base` (in no token) is
/// in a comment iff a `;` follows the last `\n` in the gap before it.
fn inComment(src: []const u8, t: Tape, k0: usize, base: usize) bool {
    var gap: usize = 0;
    var j = if (k0 > 0) k0 - 1 else 0;
    while (j < t.starts.len and t.starts[j] < base) : (j += 1) gap = @max(gap, t.ends[j]);
    var i = base;
    while (i > gap) {
        i -= 1;
        if (src[i] == '\n') return false;
        if (src[i] == ';') return true;
    }
    return false;
}

/// Odd run of `\` ending at `base - 1` inside a string body from `body`.
fn oddEscapeRun(src: []const u8, body: usize, base: usize) bool {
    var i = base;
    var n: usize = 0;
    while (i > body and src[i - 1] == '\\') : (i -= 1) n += 1;
    return n % 2 == 1;
}
