# clz-reader features

clz-reader serves the author of a Zig program that has Clojure source or EDN as bytes and needs it as a tree with positions, read as the JVM reads it. Two programs use it. clz, a Clojure interpreter in Zig, reads every script, `require`, `read-string`, `(read)` and REPL line through it and turns the tree into values itself. sedn, an EDN editor, works on the token tape, keeps the bytes it does not edit, and parses only to find errors. The reader grew inside clz and was carved out (`a3ecae7`, `1449e25`) so that it can be built, tested and versioned without the interpreter; it stops at the tree because the values depend on the embedder. The same author maintains it, so a second reader below is **the developer**, who changes it and has to know that nothing moved. Scope: Zig 0.17, no dependency but `std`, little-endian targets; CI runs on Linux, the suite also passes on arm64 macOS, and Windows is untested.

This file says what a caller may rely on, why, and where that came from. The project has no other specification. When sources disagree about what is read, Clojure 1.12.8 decides: `LispReader` for `Options.dialect = .source`, `clojure.edn` for `.edn`. The differences under *Accepted differences from the JVM* are the exception. After that come this file, `README.md` and the doc comments; what the code happens to do is never the reason to expect it, and where it does something else the line is under *Gaps*.

Every line below completes the sentence **"As a user I want to …"**, the user being that program's author; under *Holding the reader to its grammar and to the JVM* it is **"As the developer I want to …"**. Each line ends with its origin:

- a commit in this repository (`b49c23c`); the history before `a3ecae7` is clz's history of the same files;
- an issue of the clz tracker (clz#540), which is not public, so the number only ties a line to the commits and comments that carry it;
- `README`, `DEVELOPMENT` (`docs/DEVELOPMENT.md`), `ADR 0002` (`docs/adr/0002-reader-takes-a-scratch-allocator.md`), `grammar.edn`, or the doc comment of the file named;
- `JVM table`: `test/jvm/expected.txt`, what the two JVM readers make of 444 sources.

A chain such as `8cc66bf` → `658ad26` means each step replaced the one before; the line describes the last. A figure marked **here** was measured on 2026-12-25 at `11ca47b` with Zig 0.17.1 on arm64 macOS. Every other figure belongs to the origin named on its line and to that origin's build. Limits and gaps are listed at the end, so that an intention is not read as a guarantee.

## Terms

A *form* is one readable thing in the source; a *node* is its place in the tree (`ast.Ast`), named by a `NodeId`; a *root* is a top-level form. A *span* is a node's or token's byte range with 1-based line and column; a *lexeme* is the text of a token without its `:`, `::` or regex `#`. A *prefix* is a token that takes the form after it: `'`, `@`, `~`, `~@`, a backquote, `#'`, `^`, `#_`, `#tag`, `#=`. A *level* is one frame of the parser's recursion. The *long-lived* allocator holds what a result keeps, the *scratch* allocator what is freed before a call returns or at `deinit`. The *active branch* of a reader conditional is the first whose feature is active.

| Word | One meaning | The other |
|---|---|---|
| tag | `TokenTag`, `NodeTag`: the kind of a token or node | the symbol after `#` in `#inst "…"`, read as a `tagged_literal` node |
| boundary | in a stream (`form_tracker`): a top-level form may have ended here | in a parallel parse (`chunker`): the tape may be cut here |
| depth | levels in the parser, at most `Options.max_depth` | open brackets in `FormTracker`, not limited |
| balanced | `Status.balanced`: no bracket or string is open | complete: every prefix has its form too, which only a boundary says |
| discard | `#_` and the form it drops | a branch of `#?` that is not active: read, checked and dropped |

## Reading names and whitespace

- … have any name Clojure allows read as one token, in order that source with `:café`, `a:b`, `a'b`, `x#_y` or `:http://x.y/z` is neither refused nor cut in two. A name goes on through every byte except whitespace and `" ; @ ^ ( ) [ ] { }`, the backquote, `~` and `\`. sedn exposed the old, narrower set: an edit of `[:http://x.y/z 1 2]` lost half the keyword, `{:café 1}` was refused and `{test:jvm 1}` was taken for a map with an odd number of forms. (`b49c23c`, JVM table)
- … get `Invalid token: X` at a name the JVM refuses, in order not to pass on a symbol no Clojure program can hold. Refused are `a/`, `/a`, `//`, `a:`, `a::b`, `:::a`, `:` and `:a/1`; `/`, `...`, `a..b`, `%&`, `a:b:c` and `:a/b/c` are read. `int/1` to `int/9`, the array classes of Clojure 1.12, are symbols in `.source` only. A name whose bytes are not UTF-8 is an error as well. (`584fb2e`, `b49c23c`, JVM table)
- … have the whitespace of `Character.isWhitespace`, and the comma, separate forms, in order that a file with an ideographic space or a line separator reads as it does on the JVM. That is tab to carriage return, U+001C to U+001F, space, U+1680, U+2000 to U+2006, U+2008 to U+200A, U+2028, U+2029, U+205F and U+3000. The no-break spaces U+00A0, U+2007 and U+202F are not whitespace and belong to names, and so does a byte order mark. (`b49c23c`, JVM table)
- … read `nil`, `true` and `false` as nodes of their own kind, in order not to compare symbol names for them. (`aaf7d4c`)
- … have a `;` comment skipped up to the next line feed, in order to read commented source; its bytes are not checked, so a comment may hold invalid UTF-8. The tree has no node for it. (`README`, `b49c23c`)

## Reading numbers

- … have an integer as an `i64` when it fits and as a big integer otherwise, in order to lose no digit without paying for big numbers everywhere. `9223372036854775807` and `-9223372036854775808` are `integer` nodes; one more either way is a `big_int`, whose text is decimal without `+` or `N`. `N` forces a `big_int`: `0x1FN` is `31`, `-0N` is `0`. (`5dce8d1`, `c3fff08`, clz#603, `584fb2e`, JVM table)
- … write integers in octal, hexadecimal or any radix from 2 to 36, in order to read them as Clojure does: `0777` is 511, `0xFF` 255, `2r101` 5, `36rzz` 1295. A leading zero means octal, so `08` and `018` are errors while `08.5` and `08/2` are not. In every radix but ten the magnitude has to be below 2^128; a larger one is `Invalid number`. (`868fafc`, clz#540, `b49c23c`, `b32455b`, JVM table)
- … get a ratio reduced, and an integer when it divides, in order to compare numbers without a gcd of my own: `6/4` is `3/2`, `-4/2` is `-2`. `1/0` is `Divide by zero`. (`584fb2e`, JVM table)
- … have floats read as IEEE doubles and `M` literals kept as text, in order to decide the decimal type outside the reader: `1.e3` is 1000.0, `1e400` is infinity as on the JVM, `1E3M` is a `big_decimal` with the text `1E3`. A decimal whose scale does not fit an `int`, `1e99999999999M`, is `Invalid number` as on the JVM. (`584fb2e`, `b32455b`, JVM table)
- … read `##Inf`, `##-Inf` and `##NaN`, with whitespace, a comment, a discard or metadata allowed after `##` as on the JVM, in order to have every double writable. Another name is `Unknown symbolic value: ##Foo`. (`ef0697b`, clz#469, JVM table)
- … get `Invalid number: X` for the whole malformed atom, in order that `1x` or `1/2/3` never becomes two forms. A number starts at a digit, or a sign and a digit, and runs to whitespace or a macro character; `#`, `'` and `%` end it in `.source`, so `1#_2` is `1`, while in `.edn` it goes on past `'` and `%` and fails, as `clojure.edn` does. (`c3fff08`, clz#602, `b49c23c`, JVM table)

## Reading characters and strings

- … read a character literal by itself, by name or by code, in order to have the JVM's characters: any one code point up to U+FFFF (`\(` and a backslash before a space included), `\newline`, `\space`, `\tab`, `\return`, `\backspace`, `\formfeed`, `\uXXXX` and `\o0` to `\o377`. Anything longer is an error over the whole literal: `Unsupported character: \newlinea`, `Invalid unicode character: \u12`, `Invalid character constant: \ud800`, `Invalid octal escape sequence length: 4`, `Octal escape sequence must be in range [0, 377].` (`c354b19`, clz#122 → `584fb2e`, JVM table)
- … get a string's value with its escapes decoded, in order not to write that decoder twice. `\b \t \n \f \r \" \\`, four-digit `\uXXXX` with a surrogate pair joined into one code point, and octal `\0` to `\377` are known; a line feed inside a string stays. What may follow an octal escape of one or two digits is the dialect's: `"\1%"` is read in `.source` and is `Invalid digit: %` in `.edn`. `Parser.unescape` decodes for a caller that has only the token, as sedn does, and `Parser.unescapeIn` takes the dialect. (`584fb2e`, `46ded07`, JVM table)
- … be told which escape is wrong, in order to find it in a long string: the diagnostic stands at the start of the literal, and its message names the part, as in `Unsupported escape character: \q`, `Invalid digit: 8` or `Invalid character length: 2, should be: 4`. (`584fb2e`, JVM table)
- … have a regex body handed over as written, in order that the embedder's own engine compiles it: `#"\d+"` is a `regex` node with the text `\d+`. The reader does not check the pattern. (`375492f`)
- … keep bytes that are not UTF-8 inside strings, regexes and comments as they are, in order to read a file in another encoding without losing data; in a name, a number or a character literal they are an error. (**here**, measured with nine byte sources; `b49c23c`)

## Reading collections and rejecting duplicate keys

- … get lists, vectors, maps and sets as nodes with their children in source order, in order to print, edit or evaluate them in that order. A map's children are key, value, key, value. (`aaf7d4c`, `afe4c1f`)
- … have a map with an odd number of forms refused with `Map literal must contain an even number of forms` at its `}`, in order not to guess which value is missing. Forms are counted after `#_` and conditionals: `{:a #?(:cljs 1)}` is odd, `{#?@(:clj [1 2])}` is not. (`84a986e`, `868fafc`, JVM table)
- … have a key or set element that repeats an earlier one refused with `Duplicate key: X` at the repeat, in order that no entry is lost silently. Two are duplicates when their values are equal in Clojure: `1` and `1N`, `1.0M` and `1.00M`, `[1]` and `(1)`, `'x` and `(quote x)`, sets and maps in any order, `:b` and `:a/b` inside `#:a{}`, and a key with metadata and the same without. The check covers every literal: quoted, discarded, in metadata, in a branch that is not active. sedn's checks showed that `{1 :a 1N :b}` and `#{[1] (1)}` were accepted. (`868fafc`, clz#560 → `b49c23c`, JVM table)
- … never have a literal refused whose keys may differ once evaluated, in order that valid source always loads. Equal to nothing, not even to the same text, are `#()` with parameters, a syntax-quoted form, a regex, `##NaN`, `#=form` and, unless `Options.tagged_data` is set, a tagged literal. `::a` and the keys of `#::{}` are compared as written, because the caller resolves the namespace; `{::a 1 ::a 2}` is a duplicate, `{::a 1 :user/a 2}` is left to the caller. (`b49c23c`, `src/dup_keys.zig`)
- … read a literal with many or deeply nested keys in O(S log n) comparisons for S nodes and n keys, in order that hostile input cannot make the check quadratic. Up to 32 keys are compared pairwise, more are sorted; the sort needs no allocation up to 128 keys, and two nested sets or maps found equal once are not compared again. (`b49c23c`, `src/dup_keys.zig`)

## Attaching metadata

- … have `^m x` and `#^m x` read as a `meta` node with the children metadata and target, in order to merge metadata as the embedder's values require. `^:a ^:b x` nests, outermost first. (`aaf7d4c`, `afe4c1f`)
- … have metadata that is no symbol, keyword, string, map or vector refused with the JVM's sentence, in order to fail at the `^` and not in a later pass: `Metadata must be Symbol,Keyword,String,Vector or Map`, in `.edn` `Metadata must be Symbol,Keyword,String or Map` and no vector. (`b49c23c`, JVM table)
- … have metadata refused on a target that cannot carry it, in order to catch `^:a :b` or `^:a 1` while reading: `Metadata can only be applied to IMetas`. Symbols, collections and quoted or dereferenced forms can. A tagged literal is let through in both places unless `tagged_data` is set, because its reader function decides what it is. (`b49c23c`, JVM table)

## Reading tags, namespaced maps and discards

- … have `#tag form` handed over as a `tagged_literal` node with the tag symbol and the form, in order to apply my own data readers. No tag is built in, `#inst` and `#uuid` included. A tag with a dot is no exception: `#user.Point[1 2]` has the tag `user.Point`, and the caller builds the record. A tag that is no symbol is `Reader tag must be a symbol`; in `.edn` a tag that does not start with a letter is `No dispatch macro for: X`. (`3de3a2a`, `b49c23c`, JVM table)
- … treat tagged literals as plain data with `Options.tagged_data = true`, in order to match Clojure with `tagged-literal` as its reader function: `#{#a 1 #a 1}` is then a duplicate, and a tagged literal neither is nor has metadata. Under a tag numbers are equal only with the same type and scale, so `{#money 1.0M :a #money 1.00M :b}` is read. (`b49c23c`)
- … have `#:ns{…}`, `#::{…}` and `#::alias{…}` read as a `namespaced_map` node with the prefix as a symbol and the map as written, in order to qualify keys with the embedder's namespaces. The reader does not qualify them and does not know whether an alias exists. Whitespace or a comment may stand before `{`. Errors are `Namespaced map must specify a map` and `Namespaced map must specify a valid namespace: X`, which comes before any error in the map; `#::` is an error in `.edn`. (`e1510d4`, `b49c23c`, `5073b3b`, JVM table)
- … drop exactly one form with `#_`, in order to comment out a form in place. `#_ #_ 1 2 3` is `3`, `[#_ 1]` is `[]`; the dropped form must itself be readable, and `[#_]` or `#_` at the end is an error. (`5d6a803`, `dcef41a`, JVM table)
- … call `#=form` an error by default (`#= not supported`) or receive it as a `tagged_literal` with the tag `=` by `read_eval = .pass`, in order that reading never runs code unless the caller does it. It takes the form after it as every prefix does, read by the ordinary rules: `#=1` holds an integer, `#=(f)` a list, and `#=a/` is `Invalid token: a/`. In `.edn` it is always an error. (`8d20433`, `0db4ca0`)

## Resolving reader conditionals

- … have `#?(…)` replaced by its active branch, in order to load `.cljc` libraries. `clz`, `clj` and `default` are always active, and `Options.features` adds more, written without the colon; the first active feature in source order wins. With none active the conditional reads as nothing: `[1 #?(:cljs 2)]` is `[1]`, and `'#?(:cljs 1) a` quotes `a`. Inside the parentheses a `#_` and a conditional that reads as nothing are skipped wherever a feature or a form is expected, so `#?(:clj #_a b)` is `b` and `#?(:clj #?(:cljs 1) 2)` is `2`. (`84a986e`, `8d20433`, `fd301c9`, JVM table)
- … have `#?@(…)` splice the children of its active branch into the collection around it, or into the roots at top level, in order to vary part of a vector, a map or a file. That branch must be a list or a vector, with metadata or without; for any other form the error, at the branch, is `Spliced form list in read-cond-splicing must implement java.util.List`. (`68bf0c2`, `fb93fea`, `dad455a`, JVM table)
- … have the branches that are not active read in full, in order that a file does not depend on the platform for being well formed: `#?(:cljs 1x)` and `#?(:cljs {:a 1 :a 2})` fail as on the JVM. What follows the active branch is read as forms alone, not in pairs and not as features: `#?(:clj 1 2)` and `#?(:clj 1 :else)` are `1`. (`84a986e`, `584fb2e`, `fd301c9`, JVM table)
- … refuse conditionals with `read_cond = .reject`, or keep them with `.preserve`, in order to follow Clojure's `:read-cond` in `read-string` or to show a file as written. `.reject` and every conditional in `.edn` give `Conditional read not allowed`; `.preserve` gives a `tagged_literal` with the tag `?` or `?@` and the list between the parentheses, unevaluated and unpaired, and a body that is no list is the same error as when it is resolved. (`8d20433`, `85aeeb7`, `README`)
- … have a malformed conditional named, in order to correct it: `read-cond body must be a list`, `read-cond requires an even number of forms.`, `Feature should be a keyword: X`, `Feature name :else is reserved.` and the same for `:none`. A feature is read as any form first, so `#?(:a/ 1)` is `Invalid token: :a/` and `::clj` is a feature that is not active. Only an active feature needs a form: `#?(:clj)` is the error for an odd number, and `#?(:cljs)` reads as nothing. (`584fb2e`, `fd301c9`, JVM table)

## Reading `#()`

- … have `#(+ % %2)` read as `(fn* [p1__N# p2__N#] (+ p1__N# p2__N#))`, in order that the compiler needs no case for it. `%` is `%1`, `%&` becomes `& rest__N#` after the numbered parameters, and a gap is filled: `#(f %3)` has three. `%` inside a string, a character or a keyword is no parameter; inside nested collections, quotes and metadata it is. It counts where it is read, in a form that is dropped too, so `#(f #_%2)` has two parameters. (`f75639d` → `df59c4d`, `bba7c9f`, JVM table)
- … have parameter names that differ between two literals and stay the same between two reads, in order to cache compiled code: `N` is `Options.fn_id_base` plus the byte offset of the `#`. A caller that reads a text in pieces passes each piece's offset and gets the names of one read. (`df59c4d`, `src/parser.zig`)
- … have parameters refused past `%20` with `arg literal exceeds %20`, in order that `#(%999999999)` cannot allocate a parameter list of that length. `%0`, `%01` and `%x` are `arg literal must be %, %& or %integer`, and a `#()` inside another is `Nested #()s are not allowed`; the error stands at the symbol or at the inner `#(`, also in a form that is dropped. (`868fafc`, clz#583, `bba7c9f`, JVM table)

## Choosing a dialect

- … restrict the reader to EDN with `dialect = .edn`, in order that data files cannot carry code syntax. `'`, `@`, `~`, `~@`, the backquote, `#'`, `#(` and `#"` fail as `X not allowed in EDN`, `::a` and `#::` as `Invalid token: ::`; metadata, `#_`, `##Inf`, sets, tags and `#:ns{}` are read, as by `clojure.edn`. (`d4e0d4c`, `584fb2e`, `README`, JVM table)
- … read untrusted input without overflowing the stack, in order to get an error where a crash would otherwise be. A form past `Options.max_depth`, 512 levels by default, is `Nesting too deep` at the token that goes too far. Each collection, each prefix, each `^m`, each `#?(…)` and the innermost atom take one level, and `#?@` takes none beside its list: 512 nested empty vectors are read, 512 around a `1` are not (**here**). The limit is sized for a debug build on an 8 MiB main thread; a caller that raises it answers for the stack. (`868fafc`, clz#540, `1758045`)

## Locating forms and errors

- … find every node's place as a byte span with 1-based start and end line and column, in order to report, highlight or replace it in the source. The end is one past the last byte. A line ends at a line feed; a column counts bytes, so the `x` in `"é" x` is at 1:6. A prefix form ends where the form it takes ends, so the last `)` of `'#?(:clj a)` is outside it. `Ast.nodeStartingAt` goes from an offset back to a node, in a `#()` too. (`aaf7d4c`, `0ecaf5b`, `8cc66bf`, `4754196`)
- … get the first error of a source as one `Diagnostic`, in order to print a position and a sentence without a table of my own: `err`, `line`, `col`, `lexeme`, and `msg`, which `writeMessage` completes (`Invalid number: 1x`). The wording is the JVM's, apart from what *Messages that are not the JVM's* lists. `msg` is static text and outlives the parser; `lexeme` points into the source and does not outlive it. When `msg` is null, the caller words the error from `err` and `lexeme`, as for an unmatched bracket or the end of input. (`584fb2e`, `README`, `src/parser.zig`)
- … tell truncated input from malformed input with `failedAtEnd()`, in order to ask for more at a prompt and to stop at a typo. It is true when the input ends inside a form that more of it can complete: an open bracket, string or regex, a lone `\`, or a prefix that waits for its form, `#:n` included. It is false for an error that nothing after it can repair, also when that error is the last thing in the input: `#?@(:clj 1)`, `"\q abc` without its quote, or 512 prefixes, which leave no level for their form. (`d4e0d4c`, `dad455a`, `src/parser.zig`)
- … ask for the parser's error at a point a faster reader has reached (`firstErrorAt`), in order that a late failure is not paid for with a second whole parse. The precondition is that everything before that point is valid; the diagnostic is then the one a whole parse gives, in O(the form there). `false` means that the parser finds nothing wrong there, or that it cannot tell without the forms around that point, as at a `#?@` and where a `#(` or a `%` comes before the error; the caller then parses the whole. (`317bee0`, clz#587, `47eee8d`)

## Owning memory and surviving allocation failure

- … give the reader its memory explicitly, in order to know what a result keeps. The tape-first and parallel entry points take a long-lived and a scratch allocator, both used only from the calling thread; the scratch one must have a real `free`. Before the split, transient state stayed in the caller's arena: on a 524 KB corpus the arena fell from 44.6 MB to 14.0 MB with a scratch peak of 3.6 MB. `Parser.init` takes one allocator, for a caller whose arena dies with the parse. (`73c7669`, clz#481, clz#489, `ADR 0002`)
- … keep the tree after `Parser.deinit`, in order to free the parser at once. The tree owns copies of its names and strings and is freed by its own `deinit`. `Parser.init` builds and owns its tape; `initFromTape` borrows one, which must outlive the parser and not the tree. (`8cc66bf`, `73c7669`)
- … avoid those copies with `borrow_source = true`, in order to read short values cheaply. Names, big numbers, regexes and strings without escapes then point into the source, which must outlive the tree. (`d4e0d4c`, `src/parser.zig`)
- … get `error.OutOfMemory` and no leak when an allocation fails anywhere, in order to run under a memory cap; the tape and parallel-parse suites fail each allocation in turn. A parallel path that runs out of memory falls back to the sequential one, so only that one's failure is returned. (`73c7669`, `src/par_parse.zig`, `src/par_tape.zig`)
- … have a tape cost no more than it holds, in order that large files fit. Built in a fresh arena by `Tape.buildScratch`, with a scratch allocator of its own, a tape leaves at most 1.3 times its own size there. `Tape.build` has one allocator for both, so past 128 KiB of source its block indexes stay in the arena too: 1 MB of code left 2.55 times the tape (**here**). `par_tape.build` leaves 2.4 times on purpose, because making room for all columns at once cost it 4–6% of its time. (`2b032c1`, clz#567, `src/tape.zig`)

## Lexing large inputs

- … lex the whole input once into a tape of tags, starts and ends, in order to parse it, share it between readers or edit by token, as sedn does. The tape ends with exactly one `.eof`, starts never decrease, spans do not overlap, and `newlines` holds every line feed, those in strings included. A source of 2^32−1 bytes or more is `error.SourceTooLarge` before any byte is read. (`8cc66bf`, `src/tape.zig`)
- … have that done with vector instructions where the CPU has them, in order to spend little on lexing: the indexed build was 2.3–2.5 times as fast as the scalar one. It works in blocks of 64 bytes, with NEON on aarch64, SSSE3 on x86_64 when the CPU reports it at run time, and portable vectors elsewhere. The tape is the same, token for token, on all of them. (`658ad26`, `b7d832d`, clz#468, `a662bad`, clz#471)
- … build the tape on a worker pool with `par_tape.build`, in order to use the other cores from 64 KiB of source. The result equals `Tape.build`; strings that span a split are lexed again from the exact state, so no input is misread. It is sequential with no pool, below the threshold, when the pool is busy, when only one range comes out and when memory runs out. (`1758045`, clz#478)

## Parsing in parallel

- … parse a tape on a worker pool with `par_parse.parseAllAstPar` and get the sequential tree, in order that turning it on changes nothing but the time. The tree is equal element by element (node ids, payloads, children, roots), and an error is the sequential diagnostic. It was 3.2–3.8 times as fast as the sequential parse. (`5e6e506`, `README`)
- … hand it any input, in order not to choose the path myself. It parses in parallel from 4096 tokens, in chunks of at least 256 tokens cut between top-level forms, and falls back to the sequential parse without a pool, below that size, when the pool is busy, on unbalanced brackets or any error, for one single large form, when a chunk nests past 128 levels, and when memory runs out. `parseAllAstParTuned` says which of these happened. (`5e6e506`, `73c7669`, `src/par_parse.zig`)
- … share one `WorkPool` for both phases, in order to start threads once. It has min(CPUs, 10) − 1 workers with 2 MiB stacks, small enough to start under a finite address-space limit. `tryAcquire` never blocks: a second caller gets `false` and works alone. `run` takes up to 65,535 items, lets the caller work too and returns when all are done. `on_start` runs once on each worker, for a QoS class or a name. (`1758045`, clz#476, `28f5cc2`, `DEVELOPMENT`)
- … create the pool only when an input is large enough, in order that small programs start no thread. `LazyWorkPool` creates it once; if that fails, or there is one CPU, it stays off and everything is sequential. (`1758045`, `28f5cc2`)
- … wait for slow workers without burning a core, in order to behave on a busy machine: the caller spins 32,768 iterations and then sleeps on a futex. (`3b856c4`, clz#474, `f019ee8`)

## Reading from a stream or a REPL

- … learn after each byte whether a top-level form may have ended (`FormTracker.feed`, `feedOne`), in order to parse once per form and not once per byte. `boundary` never misses the end of a form; it may announce one that is none, and the parser then decides. Each call passes the whole input so far, extending the last one, and every byte is scanned O(1) times. After an error of either, the tracker is good for `reset` and `deinit` only: part of the input may have been applied, and the same input fed again can miss a bracket (**here**). (`d4e0d4c` → `f53537b`, clz#480)
- … parse exactly `input[0..end]` at a boundary, in order not to take `12` for a number when `123` is still arriving. `end` covers final tokens only: a name or number at the end is final once something ends it, a bracket or closed string at once. A chain of prefixes waits for all its forms, so `#_#_#_…` costs one parse of the chain. (`1b02a18`, `a279f5d`, clz#552)
- … see an error at top level as soon as the bytes that make it are there, in order that a prompt does not hang on input that can no longer be right. `probe` names a short span to parse on its own, `probe_depth` the level it starts at and `probe_role` what its form must be (metadata, a target, a `##` name, never valid); `Role.fits` checks it. `cond` marks a closed `#?(…)`, and the caller reports with `resolveCond` whether it read as a form. Past `Options.max_depth` there is a boundary as well. An error inside an open bracket or string shows only when the top-level form around it closes, `(08 x)` at the `)`; a mismatched bracket shows at once, and the nesting limit may show late where brackets and prefixes alternate, as in `['['['`. A prompt that wants to know sooner parses what it has at the end of a line and asks `failedAtEnd()`: when that is false, more input does not help. (`1b02a18`, `c3fff08`, clz#599, `b49c23c`)
- … know whether brackets and strings are open (`bracketStatus`), in order to choose a continuation prompt. `incomplete` holds the offset of the innermost opener or open string; `invalid` holds both brackets of the first mismatch and stays, since more input cannot repair it. `\(`, `#"("` and brackets in comments do not count, and depth is not limited. It looks at brackets and strings only, so `'`, `#_` and a lone `\` are `balanced`; that a form is complete is what `boundary` says. (`f97be6c`, clz#48 → `f53537b`, clz#480)
- … drop the rest of a form refused for its depth (`FormSkip`), in order that its inner part is not read, or run, as forms of its own. It takes a byte at a time and returns null until the form has ended, then the bytes that belong to the next one. Memory is constant (an atom is cut at 64 held bytes) except for a small frame per open conditional; bracket kinds are not checked, so any closer closes. (`868fafc`, clz#540, `c3fff08`, clz#599)
- … track what I parse, in order that both stop at the same byte: `FormTracker.opts` and `FormSkip.init` take the `parser.Options` of the reads. The dialect says where a number ends, `max_depth` where the input is refused, and `features` which branch of a conditional a skip takes. `reset` keeps them, and `features` is borrowed until `deinit`. (`b49c23c`, `8d20433`, `DEVELOPMENT`)

## Closing brackets for a user

- … have the closers that are missing at the end of an input appended (`parinfer.indentMode`), in order to accept `(+ 1 2` from a person at a prompt. Indentation is not looked at. The innermost bracket closes first, after a line feed if the input ends in a comment, and input that lacks no closer comes back unchanged; the caller owns the copy. Any number of brackets may be open. (`f97be6c`, `30fc301`, clz#48 → `91b1081`)
- … get only text back that the reader accepts, in order to evaluate it without a second check. Otherwise the error says why: `MismatchedBracket`, `UnterminatedString` (a regex too), `UnterminatedCharacter` after a lone `\`, and `Unreadable` where closers do not help, because a form is missing (`(a '`, `{:a`) or the input is wrong as it stands (`(08`). `indentModeWith` takes the `Options` the text will be read with. A text nested past their `max_depth` is returned although a parse refuses it. (`91b1081`)

## Holding the reader to its grammar and to the JVM

- … keep the grammar as data in `grammar.edn`, in order to check the hand-written parser against something else that runs. It is a context-free grammar over code points, without a separate lexer; its header lists what such a grammar cannot say and the parser checks after reading (duplicate keys, metadata targets, number ranges). clz's Earley engine runs it over the corpus and over random sources and compares kinds and spans (`zig build oracle-reader` there). (`2e22542`, `b49c23c`)
- … compare every reading with the JVM's, in order to notice a difference before a user does. `test/jvm/generate.clj` writes what `LispReader` and `clojure.edn` answer to 444 sources, and `test/jvm_reader_test.zig` checks both dialects against it. Its `DIFFERS` list may name accepted differences only: a leading `'` in EDN, `#!`, `%21`, a branch `'(1)` under `#?@`, and integers of 2^128 or more. (`b49c23c`, `7668c8d`)
- … read random programs against a model of what this file says, in order to find what no one thought to write down. `test/reader_sim_test.zig` generates them from fixed seeds, half with one error at a random place, and compares the tree, values, spans, `nodeStartingAt`, `failedAtEnd` at cuts and the first error; a failure prints its seed and case. (`788466d`)
- … fuzz the vector lexer against the scalar one with `zig build fuzz-tape`, in order to trust code that differs by CPU. It runs 10,000,000 cases by default from the seed `0x471`; `--cases` and `--seed` change that, `--fault` breaks one classifier plane to show that the fuzzer notices, and `--fault all` does so for each in turn. **here**: 200,000 cases without a mismatch, and `--fault ws` caught in the first case. (`a662bad`, clz#471)
- … run everything that needs no clz with `zig build test`, in order to check a change from this repository alone. **here**: all pass but the SSSE3 test, which is skipped on arm64. (`faf8ec7`, `1449e25`)
- … have CI run clz's own reader suites and oracle against a proposed change, in order that the consumer's failures show before its pin moves. CI uses one fixed clz commit, so unrelated clz work cannot change the result. (`f5a3371`, `feca01b`)
- … refresh the frozen corpus with `scripts/refresh-corpus.sh`, in order to test on current Clojure source; `test/corpus/SOURCE` records the commit it came from. (`a07831f`, `DEVELOPMENT`)

## Known limits

### Accepted differences from the JVM

These are decided, so a test expects them. Where a line says "the JVM", it means both of its readers, or `LispReader` alone for syntax EDN does not have.

- In EDN `'` starts no symbol: `'a` is an error, where `clojure.edn` reads a symbol named `'a`.
- `#!` starts no comment. It is an error where it stands, in `.source` as in EDN.
- `#user.Point[1 2]` is a tagged literal in both dialects, as for `clojure.edn`; `LispReader` builds the record, and refuses to when `*read-eval*` is false.
- Nothing may stand between `#` and its tag: `# a 1` is an error, as for `clojure.edn`, where `LispReader` reads `#a 1`. In EDN nothing may stand between `#:` and the namespace either: `clojure.edn` reads `#: a{}`, and `LispReader` does not.
- A comment may stand between `#?`, `#?@`, `#:ns` or `#::` and the bracket, where the JVM allows whitespace only (`grammar.edn`).
- `#:n` at the end of input is unfinished, `failedAtEnd()` being true, because its map can still follow; the JVM says `Namespaced map must specify a map`.
- A comment, and a line, ends at a line feed and not at a carriage return alone, so `b` in `a\rb` is at 1:3 where the JVM says line 2.
- `::alias/x` and `#::alias{}` keep the alias, whether or not it exists; duplicates that only show once it is resolved are the caller's to find.
- A digit that is not ASCII starts a symbol, so `٣` is one; the JVM says `Invalid number: ٣`. Whitespace is the only Unicode table the reader carries.
- A tag may start with any character that is not ASCII, as in `#€a 1`; the JVM fails past U+00FF with an exception of its own, `Index 8364 out of bounds for length 256`.
- An integer with a magnitude of 2^128 or more is an error in every radix but ten, octal and hexadecimal included.
- A numerator that does not fit an `i128` or a denominator that does not fit a `u128` is an error (`grammar.edn`, `Ratio` in `src/ast.zig`).
- One half of a surrogate pair alone in a string is an error, because the tree holds UTF-8 (`Parser.unescapeFault`, `grammar.edn`).
- `#{##NaN ##NaN}` is read; the JVM finds one boxed object twice.
- Two equal syntax-quoted keys are read, although the JVM refuses them when they hold no `x#` (`src/dup_keys.zig`).
- With `tagged_data`, sets and map keys under a tag are compared as strictly as the rest under it, so `#{#t #{1} #t #{1N}}` is read; the JVM goes back to `=` there and finds a duplicate, though not for `#{#t #{1.0M} #t #{1.00M}}` (`src/dup_keys.zig`).
- A syntax-quoted form may be metadata and may have it, because what it becomes is the caller's to say. The JVM expands it first and then refuses `` ^`a b `` and `` ^:a `:b ``.
- `:clz` is an active feature beside `:clj` and `:default`, so `#?(:clz 1 :clj 2)` is `1` for every embedder (`84a986e`, `ACTIVE_FEATURES` in `src/parser.zig`).
- `#?@` at top level splices into the roots; the JVM refuses it (`68bf0c2`).
- `#?@` where exactly one form belongs, as in `#_#?@(:clj [1 2])`, `'#?@(…)` or a branch of `#?`, is an error. The JVM takes the first element there and leaves the others in the collection around it.
- `#?@` does not splice the list that a prefix form stands for: `#?@(:clj '(1 2))` is an error, where the JVM splices `quote` and `(1 2)`, and so is `@a` or a syntax-quoted list as the branch.
- A list whose head is the symbol `Object.` is read with the head `clz/sentinel`, in both dialects and under a quote, because clz has no Java objects (`251899a`, `Parser.parseListAst`). That holds for a list as written, so `#(Object.)` keeps the name.
- `%21` and above are refused in `#()` (`868fafc`, clz#583), and nesting past 512 levels is (clz#540); the JVM reads both.
- Regex patterns are not compiled, so `#"("` is read.

### Messages that are not the JVM's

There is no message, `msg` being null, for an unmatched bracket, for the end of input, in a string or character too, for a `#` that starts no form (`# a`, `#1a`, `#[1]`), for half a surrogate pair, and for a `#?@` where one form belongs. Where a message quotes the source it does so as written, while the JVM prints the value it read: `Duplicate key: "a"` for `Duplicate key: a`, `:a` for `:n/a` in `#:n{:a 1 :a 2}`, `Unknown symbolic value: ## Foo` for `##Foo`. `Nesting too deep` and `arg literal exceeds %20` belong to limits the JVM does not have. The others:

| Source | Message | JVM |
|---|---|---|
| `@a`, `~a`, `~@a` or a backquote in EDN | `@ not allowed in EDN` | `Invalid leading character: @` |
| `#'a`, `#(a)`, `#"a"` in EDN | `#( not allowed in EDN` | `No dispatch macro for: (` |
| `#?(:clj 1)` in EDN | `Conditional read not allowed` | `No dispatch macro for: ?` |
| `#=a` | `#= not supported` | `EvalReader not allowed when *read-eval* is false.`, in EDN `No dispatch macro for: =` |
| `::a`, `#::{}`, `#::a{}` in EDN | `Invalid token: ::` | `Invalid token: ::a`, `Invalid token: :`, `Namespaced map must specify a valid namespace: :a` |
| `37r1` | `Invalid number: 37r1` | `Radix out of range` |
| `2r2` | `Invalid number: 2r2` | `For input string: "2" under radix 2` |
| `1e99999999999M`, `1e-2147483648M` | `Invalid number: 1e99999999999M` | `Too many nonzero exponent digits.`, `Exponent overflow.` |
| `#<a>` | `No dispatch macro for: <` | `Unreadable form` |
| `#?(:clj)` | `read-cond requires an even number of forms.` | `read-cond starting on line 1 requires an even number of forms` |
| `#:n{:a}` | `Map literal must contain an even number of forms` | `Namespaced map literal must contain an even number of forms` |
| `#:a/{}` | `Namespaced map must specify a valid namespace: a/` | `Invalid token: a/` |
| `#:"a"{}` | `Namespaced map must specify a map` | `Namespaced map must specify a valid namespace: a` |
| `#: a{}`, `#:: a{}` in `.source` | `Namespaced map must specify a map` | `Namespaced map must specify a namespace` |
| `#:{}`, in `.source` `#: {}` | `Namespaced map must specify a valid namespace: ` with no name | the same with `null`, in EDN `{}`; `Namespaced map must specify a namespace` |

### Limits of the library

- The tree has no nodes for comments and whitespace, and nothing writes a tree back to text (`README`).
- Columns count UTF-8 bytes; a caller that shows them to a person who typed `é` converts them. The JVM counts UTF-16 units.
- Only one error is reported per read; the parser does not recover and go on.
- A big-endian target does not compile; on a target without 64-bit atomics every parallel path is sequential (`README`, `DEVELOPMENT`).
- `DIFFERS` and `zig build test` do not cover the grammar: the oracle and the lowering suites are in clz, which is not public, and CI's fixed clz commit is older than `b49c23c`. Windows is untested; CI is Linux only (`README`).
- The Zig API changes without deprecation and no release is tagged (`README`).

### Gaps

Each was reproduced on the source shown. None is on the accepted list, so a test expects the second half of the line. All three concern a stream; a source read whole is not affected.

- `FormSkip` knows the built-in features and not `Options.features`. With `bb` among them, 540 quotes and `#?(:bb 1) 2 3` give the error and then `3`, so the form `2` is lost; expected are `2` and `3`.
- `FormTracker` does not know the caller's `max_depth`. With 64, the error at the 65th open bracket shows only when the brackets close, or after 512 levels; expected is a boundary at the 65th.
- `feedOne` given `1x ;c`, a line feed and `"` in one piece answers with an `end` of 6, the start of the open string; expected is 2, the end of the last final token.
