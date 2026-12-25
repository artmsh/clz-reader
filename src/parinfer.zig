//! Closes the brackets a person left open at the end of a text, as a REPL
//! wants it for `(+ 1 2`. The name is Parinfer's; indentation is not read.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Lexer = @import("lexer.zig").Lexer;
const pairs = @import("pairs.zig");
const parser = @import("parser.zig");
const openComment = @import("form_tracker.zig").openComment;

pub const Error = error{
    OutOfMemory,
    SourceTooLarge,
    /// A closer that does not close the innermost open bracket.
    MismatchedBracket,
    /// The input ends inside a string or regex.
    UnterminatedString,
    /// The input ends right after a `\`.
    UnterminatedCharacter,
    /// Closers alone do not make the input readable: a form is missing
    /// (`(a '`, `{:a`), or the input is wrong as it is (`(08`). A parse of
    /// the input says where.
    Unreadable,
};

/// `input` with the closers it lacks appended, innermost first, after a line
/// feed if it ends in a comment; a copy of `input` if it lacks none. The
/// reader accepts the result with its default `Options`; only a text nested
/// past `Options.max_depth` is returned without that check. The first bracket,
/// string or character error of the text is reported before `Unreadable`.
/// The caller owns the result. O(n) time and space.
pub fn indentMode(input: []const u8, alloc: Allocator) Error![]u8 {
    return indentModeWith(input, alloc, .{});
}

/// `indentMode` for a text that will be read with `opts`: they decide, for
/// one, whether `{:a #?(:cljs 1)` has a value for `:a`.
pub fn indentModeWith(input: []const u8, alloc: Allocator, opts: parser.Options) Error![]u8 {
    if (input.len >= std.math.maxInt(u32)) return error.SourceTooLarge;
    var closers: std.ArrayListUnmanaged(u8) = .empty; // innermost last
    defer closers.deinit(alloc);
    var lx = Lexer.init(input);
    var end: u32 = 0; // of the last token
    while (true) : (end = lx.pos) {
        const tok = lx.next();
        switch (tok.tag) {
            .eof => break,
            .rparen, .rbracket, .rbrace => if (closers.pop() != tok.lexeme[0]) return error.MismatchedBracket,
            .err => switch (tok.lexeme[0]) {
                '"' => return error.UnterminatedString,
                '\\' => return error.UnterminatedCharacter,
                else => {}, // a lone `#`, the parser's to refuse
            },
            else => if (pairs.closerFor(tok.tag)) |closer| try closers.append(alloc, switch (closer) {
                .rparen => ')',
                .rbracket => ']',
                .rbrace => '}',
                else => unreachable,
            }),
        }
    }
    std.mem.reverse(u8, closers.items);
    const in_comment = closers.items.len != 0 and openComment(input, end) != null;
    const out = try std.mem.concat(alloc, u8, &.{ input, if (in_comment) "\n" else "", closers.items });
    errdefer alloc.free(out);
    if (!try reads(out, alloc, opts)) return error.Unreadable;
    return out;
}

/// Whether the parser accepts `source`, or stops at its nesting limit.
fn reads(source: []const u8, alloc: Allocator, opts: parser.Options) Error!bool {
    var borrowing = opts;
    borrowing.borrow_source = true;
    var p = try parser.Parser.init(alloc, source, borrowing);
    defer p.deinit();
    var tree = p.parseAllAst() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnexpectedToken, error.UnterminatedCollection => {
            const msg = p.diag.?.msg orelse return false;
            return msg.ptr == parser.TOO_DEEP.ptr;
        },
    };
    tree.deinit();
    return true;
}
