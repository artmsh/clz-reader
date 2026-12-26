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
and set keys on the tree) and `parinfer` (the closers a text lacks, appended at its end).

`grammar.edn` is the grammar of record, an executable scannerless CFG. The Earley engine that
runs it lives in clz, so the oracle that holds this parser to the grammar is clz's
`zig build oracle-reader`. Forms are classed there by how they start and end, which is what says
where two may touch (`a"s"`, `1#_2`); its header lists what no context-free grammar encodes and
the parser checks after reading.

A stream read parses a form in spans as its tokens arrive. The parser's rules that look at a whole
form (is it metadata, can it have any, is it a `##` name) need the prefixes before the span, so
`form_tracker` hands them over as a `Role`. Set `FormTracker.opts` to the parser's, and give
`FormSkip.init` the same: an EDN number goes on past `'` and `%`, the nesting limit is the caller's,
and `read_cond` and the caller's features decide which branch of a conditional a skip takes, if any.

## Differences from the JVM

`test/jvm/expected.txt` holds what Clojure's two readers make of each case in
`test/jvm/generate.clj`, and `test/jvm_reader_test.zig` checks this reader against it. After adding a
case, regenerate the table with Clojure 1.12 on the class path (the command is at the top of
`generate.clj`) and review the diff. What this reader does otherwise on purpose is listed in
[features.md](features.md#accepted-differences-from-the-jvm); a case of the table that falls under
that list goes into `DIFFERS` in the test.

`test/reader_sim_test.zig` generates programs from fixed seeds together with the tree or the error they
must give. Its model is written from `features.md`, so a change of what is read changes both. A failure
prints the seed, the case and the source.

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
`zig build fuzz-tape -- [--cases N] [--seed S] [--fault PLANE|all]` is the stage-1 differential fuzzer
(built safe). Issue numbers in comments and commit messages (`clz#NNN`) refer to the clz tracker,
where this code grew up and which is not public; the history before the split is the clz history of these files.

## The merge gate

`scripts/gate.sh [REV]` exports the commit (`HEAD` by default) to a temporary folder and runs on it
the formatter, a check that `build.zig` lists every file with a test, the syntax of the scripts,
`sedn --check grammar.edn`, a compile of the library and its tests for x86_64 and 32-bit ARM Linux,
200,000 fuzzer cases, `zig build test`, and `scripts/gate_test.py`, the gate's own test.
`scripts/gate.sh --checks [NAME...]` runs the same checks, or those named, on the files as they are;
CI calls it for the steps it shares.

The result is recorded in `~/.local/state/clz-reader-gate`, by the tree, the version of
`scripts/gate.sh` and the versions of the tools, and the hook that `hooks/install` copies to
`.git/hooks` only looks it up: git holds the lock on `main` while a hook runs. It sees every way
`main` can move (commit, merge, fast-forward, rebase, reset, push, `update-ref`) except `git branch
-C`, which runs no hook. Going back to an ancestor of `main` needs no record. A branch that changes
`scripts/gate.sh` has to pass `main`'s version as well as its own. A check that could not run, such
as the SSSE3 test on arm64 or the grammar without `sedn`, does not stop the merge, but it is printed
each time and tried again by the next run. After a refusal the hook prints the failing check, the
log and the command that puts the files back. To remove the gate, delete
`.git/hooks/reference-transaction` and `.git/hooks/gate-main`.

Deleting or renaming `main`, or renaming a branch over it, is refused. git stops such a rename
halfway, and the hook prints the command that puts back what is missing: the log of `main`, or the
other branch. A transaction that only verifies `main` (`verify` in `git update-ref --stdin`) goes
through. git reports it to the hook in the same words as a deletion, and only the lock on
`packed-refs`, which every deletion takes, tells them apart. So a verify is refused as well where the
same transaction deletes another ref, where `packed-refs` is a symbolic link, and in a reftable
repository, which has no such lock.

The gate gives Zig an empty local cache on every run, so that what it records is a run of the tests
and not an answer from the cache. Outside the gate Zig answers a test run from the cache as long as
the test binary and the declared inputs are the same. The tests read `test/corpus/` at run time, so
`build.zig` declares its files and directories as inputs; a test that reads another file at run time
has to have it declared there too.
