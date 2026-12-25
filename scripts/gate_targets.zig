//! Compiled for other targets by `scripts/gate.sh`, never run: the entry points that take a worker pool.
//! On a 32-bit target `work_pool.SUPPORTED` is false and they have to compile to the sequential paths; the tests of these
//! paths start a pool, so they cannot show it.
const std = @import("std");
const reader = @import("clz_reader");

pub fn main() !void {
    const gpa = std.heap.page_allocator;
    var pool: reader.work_pool.LazyWorkPool = .init(gpa, null);
    defer pool.deinit();
    const tape = try reader.par_tape.build(gpa, gpa, "(a [1 2] {:b #_c \"d\"})", pool.get());
    var diag: ?reader.parser.Diagnostic = null;
    const tree = try reader.par_parse.parseAllAstPar(gpa, gpa, tape, .{}, pool.get(), &diag);
    if (tree.roots().len != 1) return error.WrongTree;
}
