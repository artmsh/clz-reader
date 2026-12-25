//! A stream reader around FormTracker, written from its documented contract
//! (docs/features.md, "Reading from a stream or a REPL", and the doc comments
//! of Feed): feedOne until there is no more, parse input[0..end] at a
//! boundary, parse the span at probe and cond with their depth and role.
const std = @import("std");
const reader = @import("clz_reader");
const dl = @import("dump_lib.zig");
const ft = reader.form_tracker;
const parser = reader.parser;
const Parser = parser.Parser;
const Tape = reader.tape.Tape;
const A = std.mem.Allocator;

pub const Event = struct {
    kind: enum { form, err, inside },
    /// form: its span. err: the offset of the token the diagnostic names, and
    /// where the next read starts. inside: the input ended in a form here.
    start: u32,
    end: u32,
    /// Bytes read when it was reported.
    at: u32 = 0,
    text: []const u8 = "",
    line: u32 = 0,
    col: u32 = 0,

    pub fn eql(x: Event, y: Event) bool {
        return x.kind == y.kind and x.start == y.start and (x.kind == .err or x.end == y.end) and
            x.line == y.line and x.col == y.col and std.mem.eql(u8, x.text, y.text);
    }
};

pub const Events = std.ArrayListUnmanaged(Event);

const Item = union(enum) { forms: struct { ids: []const u32, consumed: u32 }, empty, incomplete, err };
pub const Error = error{ OutOfMemory, SourceTooLarge, Dump };

/// The next thing in p: a form, the forms of a top-level splice, an error.
fn next(p: *Parser, a: A, cut: bool) error{OutOfMemory}!Item {
    while (p.current.tag != .eof) {
        if (p.current.tag == .hash_cond_splice and p.depth == 0) {
            const ids = p.parseReaderCondSplice() catch |e| return failed(p, e, cut);
            if (ids.len == 0) continue;
            return .{ .forms = .{ .ids = try a.dupe(u32, ids), .consumed = p.consumedEnd() } };
        }
        const id = (p.parseFormAstOpt() catch |e| return failed(p, e, cut)) orelse continue;
        return .{ .forms = .{ .ids = try a.dupe(u32, &.{id}), .consumed = p.consumedEnd() } };
    }
    return .empty;
}

fn failed(p: *Parser, e: parser.ParseError, cut: bool) error{OutOfMemory}!Item {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    const more = if (cut) p.failedAtEnd() else p.tape.tags[p.diag.?.pos] == .eof;
    return if (more) .incomplete else .err;
}

fn text(a: A, p: *Parser, id: u32) Error![]const u8 {
    var o: std.ArrayListUnmanaged(u8) = .empty;
    dl.dump(a, &o, &p.tree, id, null) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Dump;
    return o.items;
}

fn message(a: A, p: *Parser) error{OutOfMemory}![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    const d = p.diag.?;
    if (d.msg == null) w.writer.print("({s})", .{@errorName(d.err)}) catch return error.OutOfMemory;
    d.writeMessage(&w.writer) catch return error.OutOfMemory;
    return w.written();
}

/// The events of a parse of all of src at once, up to the first error.
pub fn whole(a: A, src: []const u8, opts: parser.Options) Error!Events {
    var out: Events = .empty;
    var p = try Parser.init(a, src, opts);
    while (true) switch (try next(&p, a, true)) {
        .forms => |f| for (f.ids) |id| {
            const sp = p.tree.node(id).span;
            try out.append(a, .{ .kind = .form, .start = sp.start, .end = f.consumed, .text = try text(a, &p, id), .line = sp.start_line, .col = sp.start_col });
        },
        .empty => return out,
        .incomplete => {
            try out.append(a, .{ .kind = .inside, .start = 0, .end = 0 });
            return out;
        },
        .err => {
            const d = p.diag.?;
            try out.append(a, .{ .kind = .err, .start = p.tape.starts[d.pos], .end = p.tape.ends[d.pos], .text = try message(a, &p), .line = d.line, .col = d.col });
            return out;
        },
    };
}

pub const Stream = struct {
    /// Lives as long as the events.
    a: A,
    /// The tracker's own memory.
    ta: A,
    opts: parser.Options,
    tracker: ft.FormTracker,
    out: Events = .empty,
    /// The input read before here is done with.
    start: u32 = 0,
    line: u32 = 1,
    col: u32 = 1,
    stop_at_error: bool = true,
    stopped: bool = false,
    /// The rest of a form refused for its depth, while it is dropped.
    skip: ?reader.form_skip.FormSkip = null,
    /// Work done: whole attempts and probes, and the bytes in them.
    attempts: u64 = 0,
    probes: u64 = 0,
    parsed: u64 = 0,
    /// Scratch of one step.
    step_arena: std.heap.ArenaAllocator,

    pub fn init(a: A, ta: A, opts: parser.Options) Stream {
        return .{ .a = a, .ta = ta, .opts = opts, .tracker = .{ .dialect = opts.dialect }, .step_arena = .init(std.heap.page_allocator) };
    }

    pub fn deinit(s: *Stream) void {
        s.tracker.deinit(s.ta);
        if (s.skip) |*k| k.deinit();
        s.step_arena.deinit();
    }

    fn options(s: *const Stream) parser.Options {
        var o = s.opts;
        o.fn_id_base = s.opts.fn_id_base + s.start;
        return o;
    }

    fn drop(s: *Stream, input: []const u8, n: u32) void {
        for (input[0..n]) |c| if (c == '\n') {
            s.line += 1;
            s.col = 1;
        } else {
            s.col += 1;
        };
        s.start += n;
    }

    /// Reports the forms and errors in src[0..avail], all that has been read.
    pub fn give(s: *Stream, src: []const u8, avail: u32) Error!void {
        while (!s.stopped and s.start < avail) {
            if (s.skip) |*k| {
                const past = try k.feed(src[s.start]) orelse {
                    s.drop(src[s.start..], 1);
                    continue;
                };
                // The bytes past its end were counted when they were fed.
                const back: u32 = @intCast(past.len);
                k.deinit();
                s.skip = null;
                const to = s.start + 1 - back;
                s.start = 0;
                s.line = 1;
                s.col = 1;
                s.drop(src, to);
                continue;
            }
            if (!try s.step(src[s.start..avail], avail)) return;
        }
    }

    /// False when more input is needed.
    fn step(s: *Stream, input: []const u8, avail: u32) Error!bool {
        while (true) {
            const fed = try s.tracker.feedOne(s.ta, input);
            var try_it = fed.boundary;
            if (fed.cond) |from| switch (try s.probe(input[from..fed.end], fed.cond_depth, fed.cond_role)) {
                .nothing => try_it = s.tracker.resolveCond(false) or try_it,
                .form, .incomplete => try_it = s.tracker.resolveCond(true) or try_it,
                .rejected => try_it = true,
            };
            if (!try_it) if (fed.probe) |from| {
                try_it = try s.probe(input[from..fed.end], fed.probe_depth, fed.probe_role) == .rejected;
            };
            if (try_it) switch (try s.attempt(input[0..fed.end], avail, false)) {
                .incomplete => {},
                else => return true,
            };
            if (!fed.more) return false;
        }
    }

    const Outcome = enum { read, dropped, incomplete, err };

    fn attempt(s: *Stream, input: []const u8, avail: u32, cut: bool) Error!Outcome {
        _ = s.step_arena.reset(.retain_capacity);
        const sa = s.step_arena.allocator();
        s.attempts += 1;
        s.parsed += input.len;
        var p = try Parser.init(sa, input, s.options());
        switch (try next(&p, sa, cut)) {
            .forms => |f| {
                for (f.ids) |id| {
                    const sp = p.tree.node(id).span;
                    try s.out.append(s.a, .{
                        .kind = .form,
                        .start = s.start + sp.start,
                        .end = s.start + f.consumed,
                        .at = avail,
                        .text = try text(s.a, &p, id),
                        .line = s.line + sp.start_line - 1,
                        .col = if (sp.start_line == 1) s.col + sp.start_col - 1 else sp.start_col,
                    });
                }
                s.tracker.reset();
                s.drop(input, f.consumed);
                return .read;
            },
            .empty => {
                s.tracker.reset();
                s.drop(input, @intCast(input.len));
                return .dropped;
            },
            .incomplete => return .incomplete,
            .err => {
                const d = p.diag.?;
                // At the end of the input no feed says where the token at fault ends, and an EDN number goes on past the tape's.
                const tag = p.tape.tags[d.pos];
                const token_end = if (tag == .integer or tag == .float) parser.numberEnd(s.opts.dialect, input, p.tape.starts[d.pos], p.tape.ends[d.pos]) else p.tape.ends[d.pos];
                const rest: u32 = if (cut) @max(token_end, p.consumedEnd()) else @intCast(input.len);
                try s.out.append(s.a, .{
                    .kind = .err,
                    .start = s.start + p.tape.starts[d.pos],
                    .end = s.start + rest,
                    .at = avail,
                    .text = try message(s.a, &p),
                    .line = s.line + d.line - 1,
                    .col = if (d.line == 1) s.col + d.col - 1 else d.col,
                });
                if (s.stop_at_error) {
                    s.stopped = true;
                    return .err;
                }
                if (d.msg) |m| if (m.ptr == parser.TOO_DEEP.ptr) {
                    s.tracker.noteDeep();
                    if (s.tracker.rejectedInside()) s.skip = try .init(s.a, input, s.opts.dialect);
                };
                s.tracker.reset();
                s.drop(input, rest);
                return .err;
            },
        }
    }

    const Probe = enum { form, nothing, incomplete, rejected };

    fn probe(s: *Stream, span: []const u8, depth: u32, role: ft.Role) Error!Probe {
        _ = s.step_arena.reset(.retain_capacity);
        const sa = s.step_arena.allocator();
        s.probes += 1;
        s.parsed += span.len;
        var p = try Parser.init(sa, span, s.options());
        p.depth = depth;
        var last: Probe = .nothing;
        while (p.current.tag != .eof) switch (try next(&p, sa, false)) {
            .forms => |f| last = if (p.current.tag != .eof or role.fits(&p, f.ids[f.ids.len - 1])) .form else .rejected,
            .empty => last = .nothing,
            .incomplete => return .incomplete,
            .err => return .rejected,
        };
        return last;
    }

    /// The input is over at src.len: its last token ends there too.
    pub fn finish(s: *Stream, src: []const u8) Error!void {
        const n: u32 = @intCast(src.len);
        while (!s.stopped and s.start < n) switch (try s.attempt(src[s.start..], n, true)) {
            .incomplete => {
                try s.out.append(s.a, .{ .kind = .inside, .start = 0, .end = 0, .at = n });
                return;
            },
            else => {},
        };
    }
};
