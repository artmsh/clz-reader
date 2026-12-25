# Developing clz-reader

Internals, the worker pool's threading model, and how the tests, corpus and CI gate are run.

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
`zig build oracle-reader`. Forms are classed there by how they start and end, which is what says
where two may touch (`a"s"`, `1#_2`); its header lists what no context-free grammar encodes and
the parser checks after reading.

A stream read parses a form in spans as its tokens arrive. The parser's rules that look at a whole
form (is it metadata, can it have any, is it a `##` name) need the prefixes before the span, so
`form_tracker` hands them over as a `Role`; set `FormTracker.dialect` to the parser's, because an
EDN number goes on past `'` and `%`.

## Differences from the JVM

`test/jvm/expected.txt` holds what Clojure's two readers make of each case in
`test/jvm/generate.clj`, and `test/jvm_reader_test.zig` checks this reader against it. After adding a
case, regenerate the table with Clojure 1.12 on the class path (the command is at the top of
`generate.clj`) and review the diff. What this reader does otherwise on purpose:

- `'` starts no symbol in EDN: `'a` is an error, where `clojure.edn` reads a symbol named `'a`.
- `#!` comments, `#<`, record literals (`#user.Point[1 2]`), whitespace or a comment between `#` and
  its tag, and a comment between `#?` or `#:ns` and its bracket are not read.
- A comment ends at a line feed, not at a carriage return alone.
- `::alias/x` and `#::alias{}` keep the alias: whether it exists is the caller's to say.
- `#{##NaN ##NaN}` is read, because NaN equals nothing; the JVM finds a duplicate key, since both
  are one boxed object there.
- An integer in a radix (`36rZZ…`) past 64 bits and a hexadecimal one past 128 bits are errors.

## Threads

A `WorkPool` blocks through the process-wide `std.Io` (`src/sync.zig`): the test runner's under
`zig test`, `std.Options.debug_io` otherwise. Workers inherit the scheduling attributes of
whichever thread created the pool; an owner that wants a fixed policy passes `on_start` to
`WorkPool.createWith` or to `LazyWorkPool.init`. The pool needs
64-bit atomics (`work_pool.SUPPORTED`); on a 32-bit target the parallel paths compile to the
sequential ones.

## Build steps, corpus and CI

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
where this code grew up and which is not public; the history before the split is the clz history of these files.
