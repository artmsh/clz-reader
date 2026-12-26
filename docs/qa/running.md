# QA scenarios: how source is read

What a caller may rely on when it lexes, parses, shares, streams or completes a source, as scenarios a test can pass or fail. The expectation of every row comes from [features.md](../features.md) (the heading is named above each table), then from `README.md`, then from the doc comments, and from Clojure 1.12.8 where the JVM has an answer. `R1` to `R44` are rulings of the QA lead on points where those documents were silent, wrong or contradicted each other; the row says what was ruled.

"Whole parse" is `Parser.parseAllAst` over the whole source on one thread. "Stream read" is the driver a caller writes around `FormTracker`: one byte at a time, `feedOne` until `more` is false, a parse of `input[0..end]` at `boundary` and of the span at `probe` and `cond`, with `Role.fits` on its last form. Coverage is "part" when the named test leaves out what follows the colon, and "none" when no test in this repository would fail. clz has stream tests of its own; they are not counted, because they do not run here. The risk starts with its level; rows `R-…` are in [reading.md](reading.md).

## Lexing large inputs

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| F-1 | Any bytes, lexed by the portable, NEON and SSSE3 classifiers, by `Tape.build` and by `Tape.buildScalar` | Tags, starts, ends and newlines are equal | high: a name cut in two on one kind of CPU only | unit | part: `tape_index_test` (a) to (g) and the plane tests; SSSE3 runs on x86_64 only |
| F-2 | A three-byte whitespace character at every offset across a 64-byte block edge, before and after a name, keyword, number, character literal, `#`, string and comment; the same with `E2 80 87` (no whitespace) and with a sequence cut by the end of input | As F-1: the first ends the token, the second belongs to it | high: vector and scalar rules for a character that spans two blocks | unit | `index: (g) a three-byte space, its near misses and cut sequences`; `zig build fuzz-tape` |
| F-3 | Any tape | One `.eof`, last, at the end of the source; starts never decrease; spans do not overlap; `newlines` has every line feed, those in strings and comments too | high: line numbers and edits by token go wrong | unit | `checkTape` in `tape_test`, over the corpus and the edge cases |
| F-4 | A source of 2^32−2 / 2^32−1 bytes given to `Tape.build`, `par_tape.build` with a pool, `FormTracker.feed` and `bracketStatus` | Accepted / `error.SourceTooLarge` before a byte is read | mid: offsets wrap in `u32` | unit | part: the `2^32 - 1 bytes` tests of `tape_test`, `par_tape_test` and `stream_test`; none gives 2^32−2 bytes, which take 4 GiB |
| F-5 | `par_tape.build` with a split at every line feed: in strings, regexes, comments, character literals, beside a three-byte space, under a run of backslashes | Equal to `Tape.buildScalar` | high: a docstring over a split turns code into text | unit | `par_tape_test`: corpus, adversarial, seeded random |
| F-6 | `par_tape.build` of 64 KiB − 1 / 64 KiB of source; without a pool; with a busy pool; without a line feed | Sequential / parallel; sequential in the other three; always the same tape | mid: a small program starts threads; a busy pool blocks | unit | `par_tape: fallback reasons`, `par_tape: 65,535 bytes are lexed on the caller, 65,536 on the pool` |
| F-7 | 1 MB and 2 MB in which every split falls in one string, one regex, one comment, or a run of openers | Same tape; the second takes about twice as long | mid: relexing from the start at each split is quadratic | unit | part: `par_tape: one string or regex over every split`, 64 KiB against 512 KiB; a comment and a run of openers are not timed |

## Parsing in parallel

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| F-8 | A valid source under chunk counts from 2 to one per token, default options | The tree of the whole parse, element by element: node ids, payloads, children, ranges, roots, spans | high: turning the pool on changes a program | unit | `par_parse_test`: probes, corpus, 200 mutations; for a cut at `##` see F-11 |
| F-9 | The same with each option set and with several: `dialect = .edn`, `read_cond` `.reject` and `.preserve`, `read_eval = .pass`, `features`, `tagged_data`, `fn_id_base`, `borrow_source` | As F-8 | high: the plan counts nodes for one mode; names of `#()` differ from chunk to chunk | unit | `par_parse: with every option the tree and the plan are those of the whole parse`, `borrow_source` over core.clj |
| F-10 | An error in the first, a middle or the last chunk, or two errors in two chunks | The diagnostic of the whole parse with all its fields, `detail` included, and the first error in the source | high: the message names another error, or loses what completes it | unit | `par_parse: the first error of the source, with what completes its message`; `diagEql` compares `detail` |
| F-11 | A top-level prefix whose form comes after a conditional or a discard, `'#?(:clj a) ^k b c`, and `##` before its name, repeated so that a cut may fall anywhere | A cut only where the whole parse starts a form | high: a form parsed without its quote | unit | `chunker: prefix and reader-conditional probes`, `par_parse: split probes`; `##` in the first only, since the merge of `qa-keys` |
| F-12 | 4,095 / 4,096 tokens; one single large form; no pool; busy pool; unbalanced brackets | Sequential / parallel; sequential in the others; `Fallback` names the reason | mid: a fallback that is always taken makes the parallel path dead weight | unit | `par_parse: 4,095 tokens are parsed on the caller, 4,096 on the pool`, `par_parse: fallback reasons` |
| F-13 | A chunk nested to 128 / 129 levels | Parallel on 2 MiB stacks / sequential with the same tree | high: stack overflow on a worker | unit | `par_parse: 128 levels are parsed on the pool, 129 on the caller`, the two `MAX_CHUNK_DEPTH` tests |
| F-14 | `max_depth` of 20 and of 2,000 with a form of 21 and 1,000 levels in one chunk | `Nesting too deep` at the same token; the tree of the whole parse | mid: the chunk limit replaces the caller's | unit | `par_parse: the caller's max_depth holds in a chunk` |
| F-15 | Two threads build tapes and parse with one shared pool at the same time | Both get the sequential results; neither waits for the other to finish | mid: a race on the pool's work word | integration | `par_parse: threads that share a pool each read their own source` |
| F-16 | `run` with 0, 1 and 65,535 items; 70,000 runs in a row | Each item runs once; `run` returns when all are done | mid: the packed counter carries into the item count | unit | `work_pool: 65,535 items, the most one run takes`, the 70,000 runs of `work_pool_test` |
| F-17 | The first `LazyWorkPool.get` from eight threads at once; `get` when creation runs out of memory, then again with memory | One pool for all; null both times, and callers go on sequentially | mid: two pools, or a retry on every read | unit | `LazyWorkPool: eight threads that ask first at once get one pool`, `LazyWorkPool: a creation that runs out of memory is not tried again` |
| F-18 | A caller waits for a worker that sleeps 100 ms | It parks after its bounded spin and is woken; no wake-up is lost | high: a core burnt, or a hang | unit | `work_pool`: parks, stress, exiting holders, visibility |

## Owning memory and surviving allocation failure

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| F-19 | Each allocation fails in turn, once alone and once with all after it, during `Parser.init` and `parseAllAst` of a source with every kind of node, more than 128 keys, and sets and maps as keys | `error.OutOfMemory` or the right tree, never another error, a wrong tree or a leak | high: a failure inside the key comparison is taken for "equal" | unit | `ownership: whichever allocation fails, a parse of every kind of node is right or OutOfMemory` |
| F-20 | The same for `par_tape.build` and `parseAllAstPar` with a separate long-lived and scratch allocator | A failure on the parallel path is absorbed; only the sequential one's is returned; scratch is empty on return | high: a leak in one of 20 exits | unit | `an allocator for each role` in `par_tape_test` and `par_parse_test`, one failure and all after it |
| F-21 | The same for `FormTracker.feed`, `bracketStatus`, `FormSkip.init` and `feed`, `parinfer.indentMode`, `WorkPool.create` | `error.OutOfMemory`, no leak after `deinit`; the tracker is good for `reset` and `deinit` only, and after `reset` reads on from the last form (R40); for a pool, no thread left | mid: a stream reader leaks its stack on the way out | unit | `stream: whichever allocation fails, nothing leaks, and after a reset the rest is read`, `stream: bracketStatus and a skip free all`, `work_pool: a creation that runs out of memory frees what it had`, `parinfer_test` |
| F-22 | Both allocators check the thread that calls them, during a parallel tape build and parse | Only the calling thread allocates or frees | high: a caller's arena is not thread-safe | unit | `par_parse: only the calling thread allocates and frees` |
| F-23 | The parser is deinitialized, its tape freed and the source overwritten, then every node is read | The tree is unchanged (`borrow_source = false`) | high: a name that dangles in the embedder | unit | `ownership: a tree outlives its parser, its tape and its source` |
| F-24 | `borrow_source` on and off over one source with names, big integers, decimals, regexes and strings with and without escapes | Equal trees; when on, each text without an escape points into the source and the others are owned | mid: a borrowed text that points into the freed tape or scratch | unit | `ownership: borrowed texts point into the source`, equality over core.clj |
| F-25 | A tape of code and of one token per byte, built in a fresh arena by `Tape.buildScratch`; the same by `Tape.build`, which has one allocator for both roles | The arena holds at most 1.3 times the tape by `Tape.buildScratch`; by `Tape.build` 2 to 2.6 times and by `par_tape.build` 2.4 times, as features.md says (R35) | mid: large files do not fit | unit | the corpus bound and `a source of one token per byte` of `tape_alloc_test`; its last corpus test bounds what `Tape.build` leaves |

## Reading from a stream or a REPL

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| F-26 | A stream read of any valid source, both dialects, a byte at a time and in chunks of every size with several forms in one | The forms of the whole parse, in order, with the same spans; none missing, none early, none twice; `feed` gives the status of `feedOne` | high: the next form is swallowed or run twice | integration | `running_sim_test`; `form_tracker_test` compares `feed` with `feedOne` |
| F-27 | Each of those forms, by the number of bytes read when it is returned | A closed bracket or string at its last byte, an atom at the first byte that ends it (its last for a three-byte space), as on the JVM | high: a prompt that answers one form late | integration | `running_sim_test`, `boundary: depth-0 datums`, `a non-ASCII character` |
| F-28 | A stream read of a source with an error, in the same chunks | The same first error as the whole parse: line, column, message | high: another error, or none, from the same text | integration | `running_sim_test` |
| F-29 | An error at top level, in or after a prefix chain: `^08 x`, `'#:x @`, `^:m 1`, `#?[`, `)`, `#_ #_ ## ' #_z Inf x` | Reported at the token that makes it, not at the end of the chain | high: the prompt waits for a form that cannot help | integration | `stream: an error at top level, in or after a prefix chain`, `running_sim_test` |
| F-30 | An error inside an open bracket or string: `(08 `, `[#{1 1} `, `"\q` | Reported at the closer, where the JVM reports it at the token (accepted, R34); the input so far, parsed at a line end, gives the error with `failedAtEnd()` false (R44) | mid: the rest of the form is typed in vain; in an unclosed one the error never shows | integration | `stream: an error inside a bracket or a string shows at the closer, and in the input so far at a line end` |
| F-31 | A rejected form followed by another: `08 x `, `) x `, `{:a} x `, `\ab x `, `#:n 1 x ` | `end` is where the JVM stops reading, so the next read starts at the same byte | high: a byte of the next form is lost, or the bad one is read twice | integration | `running_sim_test` |
| F-33 | At top level and under each prefix, `#?(…)` whose active branch is a form, nothing, or a conditional in it, and `#?@(…)` with zero, one and two forms; with `Options.features`; two in a row | As F-26, with `resolveCond` told what the span read as; a splice gives a boundary at its `)`, and all its forms are read there (R14) | high: `'#?(:cljs 1) a` quotes nothing, `a` is read twice, or a spliced form is dropped | integration | `running_sim_test`, `cond: …` |
| F-35 | `read_cond` `.reject` and `.preserve`, `read_eval` `.reject` and `.pass`, with `#?(…)`, `#?@(…)`, `#=x y`, `#=(f) y` | Refused at the token, or one form at the byte that ends it, as the whole parse with those options has it (`#=x` by R7 and R32, R-82) | mid: the tracker counts a prefix the parser does not | integration | `stream: every read_cond and read_eval gives the forms of the whole parse, each at its last byte`; the parser alone: `reader-cond preserve: …`, `read-eval: …` |
| F-36 | EDN: `1'a `, `1% `, `1'` at a feed's end, `dialect` kept over `reset` | One token to its end, as the parser reads it | mid: `1` is accepted and `'a` is a new error | unit | `an EDN number goes on past a quote` |
| F-37 | Nesting past 512 levels at top level, in every kind of bracket and prefix, never closed | A boundary where the parse fails; none while the parser still accepts; brackets and prefixes mixed may show the error at the closer (R41) | high: an endless `(((` is buffered whole | unit | `stream: a chain of one opener, never closed, is refused at the token the whole parse refuses`, `running_sim_test`, the two `limit candidate` tests |
| F-38 | `Options.max_depth` of 64 and of 2,000 in the parser behind the stream, 100 and 1,000 brackets opened | The error at level 65, from a tracker that is told the limit (R33) / the form read when it closes | low: the tracker knows one limit, the parser another | integration | the same test of F-37 at 64, 512 and 1,000 levels, `stream: a form within the caller's max_depth is parsed once, when it ends`, `running_sim_test` |
| F-39 | `reset` in the middle of a string, a comment, a number, a conditional, a prefix chain, after a mismatch and past the limit | The tracker behaves as a new one of the same dialect | mid: a left-over prefix takes the next form | unit | `stream: after a reset a tracker is as a new one`, `running_sim_test` |
| F-40 | `bracketStatus` of sources with `\(`, `#"("`, a bracket in a comment, an open string in an open list, 100,000 open brackets | `balanced`, or `incomplete` at the innermost opener or string; `invalid` keeps the first mismatch and both offsets | mid: the wrong continuation prompt | unit | `form_tracker_test`: balanced, incomplete, invalid, sticky, unbounded |
| F-41 | `failedAtEnd` at every prefix of valid sources, and on malformed ones that end in an open string or lack their closer: `#?@(:clj 1)`, `#?"abc`, `#:a "b`, `"\q abc` | True exactly where the JVM says `EOF while reading` (a lone backslash at the end included); never where no further input can repair the form (R3, R24); `#:n` at the end waits for its map (R43) | high: the prompt waits at a typo, or refuses a half-typed form | unit | the two `failedAtEnd` tests of `reader_behavior_test`, `reader_sim_test` for cut sources |
| F-42 | `firstErrorAt` at the place of the first error of a source, for `.form`, `.odd_map` and `.repeat`, and where there is none | The diagnostic of the whole parse, field by field, or `false` where nothing is wrong or the call cannot know, as at a `#?@` or inside a `#()` (R28) | mid: a second reader reports another error | unit | `firstErrorAt: the diagnostic of the whole parse, or false`, `parser: firstErrorAt claims no error where the form's place decides`, `reader_sim_test` |

## Dropping the rest of a refused form

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| F-43 | A form refused for its depth, made of each bracket and prefix, closed properly and followed by `:next`, at the limit and past it: `FormSkip` is fed what follows `end` | It ends where the form ends for a parser without a limit; the bytes it hands back and those after them read as `:next` | high: part of a refused form is run | integration | `skip: a form refused for its depth ends where a parser without the limit ends it`, `skip: a form refused by its last token leaves the one after it`, `running_sim_test` |
| F-44 | The skipped rest holds brackets in strings, regexes, comments and character literals, names of 1 MB and strings of 1 MB | As F-43, in constant memory | mid: `")"` closes the form, or the buffer overruns | unit | `skip: strings, comments and names of any length` (256 KiB each), the middles of the test of F-43 |
| F-45 | The skipped rest holds `#?(…)` on a feature of `Options.features`; with `#_` or a conditional where a feature or a form is expected: `#?(:clj #_a b)`, `#?(#_:cljs :clj 1)`; with `read_cond` `.preserve` and `.reject` | Skipped as the parser reads them (R1, R22), the skip being told the features (R39); one that is kept or refused is a form, and drops none after it | mid: the prefix takes the wrong form | unit | `skip: a feature of the caller's is active, in what the failed read had and in what follows`, `skip: only a conditional that is resolved can read as nothing`, the middles of the test of F-43, `running_sim_test` |
| F-46 | EDN: `1'a` in the skipped rest; a form that ends at an atom, `''x[1]`; a closer with nothing open; end of input before the end | The atom is one token; `[1]` is handed back; the closer ends the skip; nothing is returned, and `deinit` frees all | low: the dialects differ in recovery only | unit | `skip: ends at an atom that a bracket ends, at a closer with nothing open`, "a skip ends an EDN number where the reader does" |

## Closing brackets for a user

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| F-47 | Balanced input, empty input, one to three open brackets of each kind, and 64, 65 and 100,000 open brackets | Unchanged, or the missing closers at the end, innermost first, without a limit (R12); a copy the caller owns | high: a finished line is changed, or a limit is reported as a mismatch | unit | `parinfer_test`: the balanced sources, "one to three open brackets of each kind", "depth has no limit" |
| F-48 | `(a ; c` without and with a final line feed | `(a ; c`, line feed, `)`; no second line feed (R12) | mid: the closer is part of the comment | unit | `parinfer_test`: "a comment at the end is closed by a line feed before the closers" |
| F-49 | Input that ends in an open string, an open regex or a lone backslash: `(a "b`, `(a #"b`, `(a \` | An error that is not `MismatchedBracket` (R12) | mid: the closer becomes a character, `\)`, and closes nothing | unit | `parinfer_test`: "an open string or character is an error" |
| F-50 | `[\( 1`, `[\[ \] 1]`, `(\"`, `(\; 1`, `(\newline`, `(#"["`, `(a"b"` | Read as the lexer reads them (R12) | mid: valid source is refused | unit | `parinfer_test`: "characters, regexes and strings are read as the lexer reads them" |
| F-52 | Any prefix of a valid source, cut after a whole token | Output that starts with the input and that the reader accepts, or an error (R12); this includes `(a '`, `(a #_`, `(a ^:m`, `{:a`, `(a #` | mid: the REPL turns "go on typing" into a syntax error | unit | `parinfer_test`: 40 seeded sources cut at every byte, corpus files cut at ten, "input that closers alone do not make readable is an error" |
| F-53 | `(a]`, `)`, `(a))` | `error.MismatchedBracket` | mid: a typo is closed over | unit | `parinfer_test`: "the first bracket error of the text is the one reported" |

## Nesting limits and time on hostile input

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| F-54 | Each kind of bracket, prefix, `^m` chain and conditional at 512 / 513 levels, the innermost atom counted; a limit of 1, 2 and 3; 512 prefixes and 512 brackets cut at the end of input | Read / `Nesting too deep` at the first token past the limit with `failedAtEnd()` false, prefixes cut at the limit included, since no form can follow (R24); brackets cut there are incomplete, because closers can (R14). A debug build keeps to 8 MiB of stack | high: stack overflow from a file, or a prompt that waits for what cannot help | unit | `parser: 512 levels are read and the token at level 513 is refused`, `parser: a max_depth of 1, 2 and 3`, `parser: levels cut at the limit wait for more only when they can be closed`, `100k and 1M deep` |
| F-56 | 1 MB and 2 MB of: open brackets, closed nests side by side, each prefix, `#_ #_ … x x`, `#_x` side by side, `^:a` chains cut at the limit, `#?(:cljs 1)`; and one token of each size: name with and without colons and slashes, keyword, string with only escapes, comment, decimal, hexadecimal, radix and octal digits, ratio, exponent, float digits, character name | The second takes about twice as long, whole parse and stream read | high: quadratic time from a small file, in the tracker, the parser or a decoder | unit | part: the tracker's scanned bytes and candidates; neither the reader's parses nor its decoders |
| F-58 | 32 / 33 / 100,000 keys that tie in length and first and last bytes; long common prefixes; keys as vectors, sets and maps; sets nested in keys so that equal sets meet at every level: `X0 = 0`, `X(k+1) = #{[Xk 1] [Xk 2]}`, up to 1 MB | O(S log n) comparisons for S nodes and n keys | high: hostile data holds the reader for minutes | unit | "the duplicate-key check's work is bounded on adversarial literals", with equal sets and maps at every level since the merge of `qa-keys` |

## Holding the reader to its grammar and to the JVM

Here the user is the developer of the reader. A layer "tool" is a check of the build, not a test in `test/`.

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| V-1 | The corpus, the sources of the JVM table and random sources, read by the parser and by `grammar.edn` | The same answer, kinds and spans; only what the grammar's header lists differs | high: the grammar is wrong and nobody notices | model | none here: `oracle-reader` is in clz (V-5) |
| V-2 | `test/jvm/expected.txt` written again by `generate.clj` on Clojure 1.12.8; an entry of `DIFFERS` that differs no longer, or names no source of the table | The same file; the test fails for either entry | mid: the table drifts from its generator, or hides a fixed difference | jvm | the two tests of `jvm_reader_test`: a difference that is none, or of no line, fails, as does a table whose lines are not the cases of `generate.clj`. That Clojure still reads them so is checked by hand (for this review: the same file) |
| V-3 | `fuzz-tape` with each of the 15 classifier planes broken in turn, and with none | A mismatch for each within the 200,000 cases of CI; none without a fault | mid: a fuzzer that sees nothing | tool | `scripts/gate.sh`, check `fuzz`: 200,000 cases without a fault, then each fault within 1,000 |
| V-4 | A `test/*_test.zig`, or another file with a test, that `build.zig` does not list | The gate refuses the commit | mid: a suite that never runs looks green | tool | `scripts/gate.sh`, check `lists` |
| V-5 | This reader built into clz at the commit CI pins | It compiles, and `oracle-reader` and `test-reader` pass | high: the consumer breaks when its pin moves | integration | the CI job `consumer`; by hand at `9b78690` the pinned clz does not compile against this reader |
| V-6 | `scripts/refresh-corpus.sh` with a clean clz checkout, with a dirty one, with none | Files, `SOURCE` and the file count replaced together; refused with nothing changed | low: a corpus that is not what `SOURCE` says | tool | `CorpusTest` in `scripts/gate_test.py` |
| V-7 | The library compiled for x86_64 and aarch64, for a 32-bit target, and for a big-endian one | Compiles; parallel paths are sequential on 32 bits; the last stops with a message | mid: a target the README names does not build | tool | `scripts/gate.sh`, check `targets`: x86_64, 32-bit ARM and arm64 Linux, arm64 macOS, and s390x, which is refused (by hand: x86, wasm32 and Windows) |

## Suspicions

Found by reading and then run at `9b78690`.

1. `src/dup_keys.zig:576`: held, and mended since by `f461633`. Two equal sets were sorted before they were compared, so a set in a key was compared with its equal four times per level (F-58, once F-59): 106 KB took 1.4 s, 426 KB 22.9 s.
2. `src/form_tracker.zig:733`: held in part. Under `read_eval = .pass` the tracker loses no form, but `#=x ` gives its boundary only after the next form (F-35); in the rest of a refused form, `FormSkip` takes the next form with it.
3. `src/form_tracker.zig:794`: held. The limit is 512 whatever `Options.max_depth` is; past a lower one the error shows at the closer (F-38).
4. `src/form_tracker.zig:710`: held. An error under an open bracket shows at the closer, in a form never closed not at all (F-30).
5. `src/form_tracker.zig:507`: held. With the tracker's first allocation failing at the `(` of `(a) b`, the `feed` repeated with the same input has forgotten the bracket: `balanced`, and a boundary after `a` (F-21). Nothing leaks.
6. `src/form_tracker.zig:582`: held. The skip takes the keyword after `#_` for a feature (F-45).
7. `src/parser.zig:602`: held. 512 quotes and the end of input give `Nesting too deep` with `failedAtEnd()` true (F-54, once F-55).
8. `src/parinfer.zig:78`: held, and mended since by `91b1081`. Closers were appended behind a waiting prefix, an odd map, a comment and an open string (F-48, F-49, F-52).
9. `src/tape.zig`, added in the review: `Tape.build` with one allocator leaves its block indexes in the arena, 2.05 times the tape for 1 MB of code, where `features.md` says 1.3 for every tape (F-25).
10. `src/form_tracker.zig:343`, found by the simulator: the skip asks for the built-in features only, so after a depth error `#?(:bb 1)` with `features = .{"bb"}` takes the next form with it (F-45).

## Requirement trace

Bullets of `features.md` in their order within the section, with the rows that check them. The sections not listed are in [reading.md](reading.md).

| Section | Rows per bullet |
|---|---|
| Owning memory and surviving allocation failure | F-20, F-22; F-23; F-24; F-19, F-20, F-21; F-25 |
| Lexing large inputs | F-3, F-4; F-1, F-2; F-5, F-6, F-7 |
| Parsing in parallel | F-8, F-9, F-10, F-11; F-12, F-13, F-14; F-15, F-16; F-17; F-18 |
| Reading from a stream or a REPL | F-26, F-27, F-33, F-56; F-27, F-31; F-28, F-29, F-30, F-33, F-35, F-37, F-38; F-40; F-43, F-44, F-45, F-46; F-36, F-39 |
| Closing brackets for a user | F-47, F-48, F-49, F-50, F-52, F-53 |
| Holding the reader to its grammar and to the JVM | V-1; V-2; the `simulation` of [reading.md](reading.md); V-3; V-4; V-5; V-6 |
| Limits of the library | no row (nothing to test); R-90; R-93; V-7; V-1, V-5; no row (nothing to test) |

## Merged IDs

The number stays with its first row and is not given out again. No row was dropped without another taking its check.

| ID | Now in | Why |
|---|---|---|
| F-32 | F-26 | the same stream driver with other chunk sizes; F-28 takes them for sources with an error |
| F-34 | F-33 | one table of top-level conditionals reads both |
| F-51 | F-47 | the same appended closers, at 64, 65 and 100,000 levels |
| F-55 | F-54 | one table of shapes at the limit, closed and cut |
| F-57 | F-56 | one measurement of linear time over a list of sources |
| F-59 | F-58 | one more shape of key for the same bound; it is the shape that fails today |