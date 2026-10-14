# clz-reader

A Clojure and EDN reader in Zig 0.17: source text in, an index-based syntax tree out. It is the
reader of [clz](https://fg.jo/art/clz), carved out so that it can be built, tested and versioned
without the interpreter around it. It has no dependency beyond `std` and knows nothing about a
runtime value model; turning the tree into values is the embedder's job (in clz that is
`src/zig/reader/datum.zig`).

## Shape

Reading is two stages with an explicit boundary between them, so that a caller can keep, share or
parallelize either one.

Stage 1 lexes the whole input into a token tape (`tape.Tape`): structure-of-arrays `tags`,
`starts` and `ends` indexing into the source, plus newline offsets from which line and column are
derived on demand. `tape_index` is its SIMD front end, checked against the scalar `lexer`, and
`par_tape.build` produces the same tape on a `work_pool.WorkPool`.

Stage 2 parses a tape into an `ast.Ast`: a node pool with side tables for payloads and child
ranges, addressed by `NodeId`. `parser.Parser` is recursive descent with one function per grammar
rule; `par_parse.parseAllAstPar` splits the tape at top-level boundaries (`pairs`, `chunker`) and
returns a tree element-wise equal to the sequential one, falling back to it whenever the input
does not split.

Around those sit `form_tracker` (is this byte stream a complete form yet, for REPLs and stream
reads), `form_skip` (drop the rest of a form a stream read rejected), `dup_keys` (duplicate map
and set keys on the tree) and `parinfer` (closers inferred from indentation).

`grammar.edn` is the grammar of record, an executable scannerless CFG. The Earley engine that
runs it lives in clz, so the oracle that holds this parser to the grammar is clz's
`zig build oracle-reader`.

## Use

```zig
const reader = @import("clz_reader");

var p = try reader.parser.Parser.init(arena, source, .{});
const tree = p.parseAllAst() catch |err| {
    const d = p.diag.?; // first error: token, 1-based line and column, message
    return report(err, d);
};
for (tree.roots()) |id| switch (tree.node(id).tag) {
    .list, .vector, .map, .set => walk(tree.children(id)),
    .symbol => use(tree.symbolName(id)),
    else => {},
};
```

`Options.dialect = .edn` rejects source-only syntax; `Options.read_cond` controls `#?`/`#?@` (`.preserve` keeps them as tagged nodes), `Options.features` adds reader-conditional features, and `Options.read_eval = .pass` hands `#=form` to the caller as a tagged node instead of failing.
For large inputs build the tape with `par_tape.build` and parse it with
`par_parse.parseAllAstPar`; both take an optional pool and are sequential below
`par_tape.MIN_BYTES` and `par_parse.MIN_TOKENS`.

Every entry point takes its allocators. The parallel and tape-first paths take two: a long-lived
one for what the result keeps and a scratch one, with a real `free`, for transient state
(`docs/adr/0002-reader-takes-a-scratch-allocator.md`). `Parser.init` is the single-allocator
convenience for a caller whose arena dies with the parse.

## Consume

`zig fetch --save git+https://fg.jo/art/clz-reader#<commit>` writes the pin into `build.zig.zon`; then:

```zig
// build.zig
module.addImport("clz_reader", b.dependency("clz_reader", .{
    .target = target,
    .optimize = optimize,
}).module("clz_reader"));
```

Optimize mode is per module: pass the consumer's, or a `safe` program will carry a `debug`
reader.

## Threads

A `WorkPool` blocks through the process-wide `std.Io` (`src/sync.zig`): the test runner's under
`zig test`, `std.Options.debug_io` otherwise. Workers inherit the scheduling attributes of
whichever thread created the pool; an owner that wants a fixed policy passes `on_start` to
`WorkPool.createWith` or to `LazyWorkPool.init`. The pool needs
64-bit atomics (`work_pool.SUPPORTED`); on a 32-bit target the parallel paths compile to the
sequential ones.

## Develop

`zig build test` runs the tests against `test/corpus/`, a frozen snapshot of clz's `.clj` sources.
`zig build test-reader-behavior` runs the syntax-level lexer and parser cases ported from clz.
CI also checks out the fixed clz commit in `.forgejo/workflows/ci.yml` and runs its
`zig build oracle-reader test-reader` against the proposed reader tree. Advance that commit
deliberately when clz's reader tests change.
`test/corpus/SOURCE` records the exact clz commit and copied paths. Refresh the snapshot when clz
adds reader-relevant syntax, and review it at least once per quarter. From a clean clz checkout,
run `scripts/refresh-corpus.sh <path-to-clz-checkout>`. The script replaces both source trees,
updates `corpus_lib.FILES` and `SOURCE`, and leaves the result as a reviewable diff. Run
`zig build test` before and after the refresh, then commit the corpus change on its own.
Keep non-clz adversarial fixtures outside `test/corpus/` so a refresh cannot overwrite them.
`zig build test-work-pool` re-runs the pool's park/wake stress uncached, and
`zig build fuzz-tape -- [--cases N] [--seed S] [--fault PLANE]` is the stage-1 differential fuzzer
(built safe). Issue numbers in comments and commit messages (`clz#NNN`) refer to the clz tracker,
where this code grew up; the history before the split is the clz history of these files.
