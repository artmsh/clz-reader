# Scenarios: what is read

The rows say what must happen when a source is read: which tree, which values, which positions, which first error. They come from `docs/features.md`, from the lead's rulings (R1 to R31, cited in brackets) and from Clojure 1.12.8, which decides for `.source` (`LispReader`) and `.edn` (`clojure.edn`) wherever *Accepted differences from the JVM* in `features.md` is silent. "As the JVM" means the same forms, the same values and, where this reader has a message, the same message.

*Layer*: **unit** is one parse of one string; **model** is a seeded generator whose expectations come from the requirements; **jvm** compares with the two JVM readers over a table or a batch. *Covered by* names a test only where its assertions would fail; "part" says what is left out. `JVM table` is the test "reads what the JVM's readers read" over `test/jvm/expected.txt`, which compares values and the bare fact of an error, never a message or a position. `atoms` is "parser: an atom the JVM reader rejects fails with its message", which compares messages and no positions. `simulation` is "simulation: random programs and faults read as the model says" in `test/reader_sim_test.zig`, which compares trees, values, spans and, for one fault at a random place, message, place and lexeme. Rows `F-…` and `V-…` are in [running.md](running.md).

## Names and whitespace

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| R-01 | Put each ASCII character at the start, inside and at the end of `ab`, `:ab` and `a/b`, in both dialects | As the JVM: one name, a name and another form, or an error | high | jvm | part: JVM table has about 20 of the 128 characters |
| R-02 | Read each malformed name: `a:`, `a::b`, `:::a`, `a/b:`, `:a:/b`, `/a`, `a/`, `//`, `a/1b`, `x/0`; and `x/1` to `x/9` in both dialects | `Invalid token: X` with the whole name, colon included, at its first character; `x/1` to `x/9` are read in `.source` and refused in `.edn` | mid | unit | part: atoms has the message for three of the ten, and one position, `:a/`; JVM table has `x/1` and `x/9` |
| R-03 | `a` and `b` with each code point from U+0000 to U+FFFF between them | Two forms exactly where `Character.isWhitespace` holds or for a comma; one name for U+00A0, U+2007, U+202F, U+FEFF and U+0085, and for a digit past ASCII, which may also start one [R10] | high | jvm | part: JVM table has 20 code points |
| R-04 | A byte sequence that is not UTF-8 (lone 0x80, 0xFF, cut short at the end of input, overlong, a surrogate in three bytes, past U+10FFFF) in a name, keyword, tag, `#:ns`, number and character | An error at that atom; no crash, and nothing after it is misread | high | unit | part: atoms has message and lexeme in `.source`; no position, not in `.edn` |
| R-05 | The same bytes in a string, a regex and a comment, and a string or comment that ends in the middle of a character | String and regex hold the same bytes, the comment is skipped, later spans are right | high | unit | part: "scalar payloads match reader behavior" has a lone byte, a cut character and a surrogate, not each kind in each place |
| R-06 | `nil`, `true`, `false` alone, as part of a name (`nil?`, `true:a`, `nil/a`), as a keyword, a tag and a `#:` prefix | A node of its own kind only when alone; a tag or prefix is an error | mid | jvm | part: JVM table lacks `nil/a`, `:nil`, `true.` |
| R-07 | A `;` comment, holding brackets, quotes and a carriage return, between each two neighbouring tokens, `#?` or `#:ns` and their bracket included [R2], and at the end without a line feed | It ends at the line feed only and separates like a space | mid | model | simulation; JVM table for the end without a line feed |

## Numbers

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| R-10 | 2^63−1 and 2^63, −2^63 and −2^63−1, in decimal, hexadecimal, octal and radix 2, 16 and 36 | `integer` inside the range, `big_int` with decimal text outside, the same value in every notation | high | jvm | "an integer in any radix but ten has up to 128 bits", "a big zero has no sign…" |
| R-11 | A magnitude of 2^128−1 and of 2^128 in hexadecimal, octal and each radix but ten | Read at the first, `Invalid number` at the second [R8] | mid | unit | "an integer in any radix but ten has up to 128 bits" |
| R-12 | `N` after decimal, octal, hexadecimal, zero with a sign, a ratio, a float and a radix number | `big_int` for the first four, `Invalid number` after a ratio or float; in a radix `N` is a digit | mid | jvm | part: no octal or radix case |
| R-13 | A leading zero: `08`, `-08`, `08N` against `08.5`, `08e1`, `08M`, `08/2`, `00`, `0x`, `0X1f` | Octal for integers only: the first three are errors, the others as the JVM | mid | jvm | part: no `08.5`, `08e1`, `08M` |
| R-14 | Radix 2 to 36, each with its largest digit in both cases and with the digit after it; radix 0, 1, 37 and `08r1` | The value, or `Invalid number` | mid | jvm | part: "numeric spellings follow…" has 8, 36 and 2 |
| R-15 | Ratios with either sign that reduce, that divide to an integer in and past 64 bits, `0/n`, `n/0`, `0/0`, and a part at and past `i128` or `u128` | Lowest terms, `integer` or `big_int`, `Divide by zero`, `Invalid number` past the limit | mid | jvm | part: nothing past the limit, no `0/0` |
| R-16 | Doubles that are hard to round: halfway cases, 17 and 40 digits, the smallest subnormal, the largest double, just past it, `-0.0`, `1e-400` | The bits of `Double/parseDouble` | high | jvm | part: JVM table has easy ones only, `1e5` and `1.5` |
| R-17 | `M` after an integer, a decimal and an exponent, with `+`; a scale at and past the range of `int` | The text without `+` and `M`; past the range an error, as the JVM [R9] | mid | jvm | "the scale of a decimal fits an int", JVM table |
| R-18 | A malformed number of each kind, alone and between forms, followed by each ASCII character, in both dialects | The whole atom in `Invalid number: X`; `#`, `'` and `%` end a number in `.source`, and in `.edn` only `#` does | high | jvm | part: JVM table has nine such pairs |
| R-19 | `##` before `Inf`, `-Inf`, `NaN` with space, comment, discard, metadata or a conditional between; before any other form | The double, spanning from the `##`; `Unknown symbolic value: ##Foo` or `Invalid token` | mid | jvm | part: JVM table, simulation for the span; no conditional between |

## Characters and strings

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| R-25 | A character literal for every code point up to U+FFFF, for each name, `\o0` to `\o377`, and one code point past U+FFFF | The code point; the last is `Unsupported character: \X` | mid | jvm | part: JVM table has about 20 |
| R-26 | A character literal followed by each ASCII character (`\a"`, `\(a`, `\;a`, `\a#`, `\a'`) | As the JVM: a macro character that ends a token ends it, any other makes one long literal | high | jvm | part: JVM table has 13 |
| R-27 | Each escape of a string next to plain text, at both ends, and next to another escape; octal of one to three digits before a digit, a quote, and each whitespace and macro character of the dialect, ASCII or not | The decoded value; `"\18"`, `"\400"` and `"\1a"` fail as on the JVM, and in `.edn` so do `%`, `'`, `@`, `~` and the backquote after a short octal (`Invalid digit`) [R26] | mid | jvm | part: "what ends a short escape in a string is the dialect's", JVM table; not every pair of escapes |
| R-28 | A wrong escape in the third line of a string, and in a character literal in the middle of a line; one half of a surrogate pair in a string | The diagnostic stands at the first character of the literal, and the message names the part; the lone half has no message | mid | unit | part: simulation has the place and message of a wrong escape and character; a lone half has no position |
| R-29 | A regex with `\"`, a line feed, `\\` before the closing quote and an invalid pattern | The body as written; the span starts at the `#` and ends after the quote | mid | unit | part: simulation; no `\\` before the closing quote |

## Collections and duplicate keys

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| R-35 | Random nesting of lists, vectors, maps, sets and prefixes with every separator, or none where none is needed | The generated tree: kinds, order of children, values | high | model | simulation |
| R-36 | A map with an odd number of forms, also after a discard, an empty conditional or a splice | `Map literal must contain an even number of forms` at its `}` | mid | unit | part: simulation, also after a discard; no conditional or splice |
| R-37 | Two keys equal in Clojure and written differently, in a set, a map, a `#:ns{}` map and as a nested key | `Duplicate key: X`, with X as written, at the first key that repeats an earlier one | high | jvm | "parser: a map or set literal with a repeated key…", "…is one the JVM finds equal…", "a hash of one tree is not taken for another's", JVM table |
| R-38 | Two keys that are not equal, or whose value the reader cannot know (`1` and `1.0`, `#(f %)` twice, a regex twice, `##NaN` twice, a syntax-quoted form twice, `::a` and `:user/a`, `#=x` twice, a kept conditional twice) | Read | high | jvm | part: no `#=`, no kept conditional |
| R-39 | Big decimals as keys: `1e3M` and `1000M`, two exponents near the `int` limit, 10,000 digits | Equal or not by value, in time linear in the text | high | unit | part: JVM table has small ones |
| R-40 | 32 and 33 keys, 128 and 129 keys, with the repeat first, last, and nested in the last key | The same answer on both sides of each threshold | mid | model | part: simulation; no repeat nested in the last key |
| R-41 | A duplicate in a map that also holds a later error, before and after the `}` | The first error as the JVM meets it: a map is checked when it closes, so an error inside it wins | mid | jvm | "a duplicate key is one the JVM finds equal, and is named as written" |

## Metadata

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| R-45 | `^` and `#^` with each form metadata may be, chains of three, metadata on metadata | `meta` nodes with the children metadata and target, outermost first, spanning from the `^` | mid | model | simulation; metadata on metadata in the JVM table alone |
| R-46 | Metadata of each other kind, in both dialects | The JVM's sentence for the dialect, at the metadata form; a syntax-quoted form is taken [R11] | mid | unit | part: simulation has message and place of a number and a list in `.source`; JVM table the bare error |
| R-47 | Each kind of form as the target | Read, or `Metadata can only be applied to IMetas` at the target; a syntax-quoted form is taken [R11] | mid | jvm | part: simulation has message and place of a number and a keyword; JVM table the bare error for seven kinds |
| R-48 | A discard, a comment and an empty conditional between `^`, metadata and target | Skipped, as the JVM | mid | jvm | simulation |

## Tags, namespaced maps and discards

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| R-52 | `#tag form` with a name of each shape, `#user.Point[1 2]` and `#user.Point{:x 1}` included [R5], glued, spaced, and with a comment, discard or empty conditional before the form | A `tagged_literal` of the symbol and the form; `Reader tag must be a symbol`; in `.edn` `No dispatch macro for: X` unless a letter or a character past ASCII follows [R15] | mid | jvm | part: JVM table, simulation; the message for `#1` in `.edn` is not checked |
| R-54 | `#!x`, `#<x>` and a `#` followed by a space or a comment, before another form, in both dialects | An error where the `#` stands; the next form is not taken as an argument [R4] | high | unit | "#! and #< are errors where they stand, in either dialect", JVM table |
| R-55 | `tagged_data` off and on, for a duplicate, metadata and a target, with nested tags, with sets and maps under a tag, and for `#=form` | Off: read. On: refused as metadata and as a target, but for `#=form`; compared as the JVM compares tagged literals, by `.equals`, and so all the way down [R16]: `#{#t 1 #t 1}` is a duplicate, `#{#t 1 #t 1N}` and `#{#t #{1} #t #{1N}}` are read | mid | unit | "parser: tagged_data makes tagged literals data to the checks", "under a tag, data is equal as Java's equals has it", "#=form can have metadata and be it…" |
| R-56 | `#:ns{…}`, `#::{…}` and `#::alias{…}` with keyword, symbol, `_/x`, already qualified and other keys, and space or a comment [R2] before the `{` | A `namespaced_map` of the prefix as a symbol and the map as written; qualified by the caller it is the JVM's map | mid | jvm | simulation, JVM table |
| R-57 | `#:a [1]`, `#:a/b{}`, `#:{}`, `#::{}` in `.edn`; a prefix that is no namespace before a map that is malformed or cut short; in `.edn` a space between `#:` and the name | The three messages of `features.md`, at the prefix or at the form that is no map; the prefix is reported before anything in the map [R23]; the space is an error in both dialects [R25] | low | unit | part: "the namespace of a #:ns{} is checked before its map", JVM table; `#:{}` without its message |
| R-58 | `#_` before each kind of form, chained, doubled across a comment, last before a closer, before an empty conditional | Exactly one form is dropped, and the next one when the conditional yields none; `[1 #_]` fails at the `]` | high | jvm | simulation, "discard placement and dangling discard" |
| R-59 | A discarded form that is itself wrong: `#_1x`, `#_{:a}`, `#_#{1 1}` | The error of that form | mid | jvm | simulation |

## Reader conditionals

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| R-65 | Several active features in either order, `:clz` among them [R14], a caller's feature, none | The first active one in source order; nothing when none is | high | unit | "clz beats clj", "a caller's feature is active…", "no match returns null" |
| R-66 | `#_x` or an empty conditional before a feature, before its form, after its form, and as its only form | Skipped; an active feature without a form is `read-cond requires an even number of forms.` [R1, R22] | high | jvm | "#_ and a conditional that yields nothing are skipped inside a conditional", simulation, JVM table |
| R-67 | `#?@` first, in the middle and last in a list, vector, set, map, `#()`, `#:ns{}` and at top level [R14]; empty; nested in another splice; a branch `^:a [1 2]`, and one with another prefix, `'(1 2)` | The children stand in place, with their own spans, metadata on the branch looked through; another prefix is `Spliced form list …` [R19] | high | model | simulation, "a branch with metadata splices its elements" |
| R-68 | `#?@` where one form is needed: after `'`, `^`, `#tag`, `#_`, as a branch of `#?` | An error without a message at the `#?@`, `failedAtEnd()` false [R20] | mid | jvm | "an error without a message where one form is needed" |
| R-69 | Each kind of error inside a branch that is not active, and an unknown tag, a regex and a `#=` there | The errors of forms are reported; what the JVM leaves uninterpreted in a suppressed branch is not | mid | jvm | simulation |
| R-70 | `.reject` and `.preserve` over each conditional above, at top level, nested and as a map key or value; `#?[1]` and `#?@[1]` under `.preserve` | `Conditional read not allowed` at the `#?`; or a `tagged_literal` `?` or `?@` of the list as written, one form each; a body that is no list has the message of `.allow` [R27] | mid | unit | part: nested, top level and "a conditional without a list fails as one that is read"; no key or value |
| R-71 | `#?[1]`, `#?(1 2)`, `#?(:clj)`, `[#?@(:clj 1)]`, `#?@(:clj 1)` at the end of input; the features `:a/`, `:`, `1x`, `(a)` and `::clj` | The message at the offending form; `failedAtEnd()` false [R3]; a feature is read as a form first, so the first three are the errors of those forms, `(a)` is named whole, and `::clj` is an inactive feature [R21] | high | unit | "a feature is a form, read by the ordinary rules", "failedAtEnd is false for what no more input repairs…", simulation for the places |
| R-72 | `:else` and `:none` as features, before and after an active one | `Feature name :else is reserved.` where the JVM checks it [R6] | low | jvm | ":else and :none are reserved where a feature is read", JVM table |
| R-73 | Forms after the active branch: unpaired, a feature alone, a form that is no keyword; an inactive feature alone | After the active branch the rest is read and checked as forms, not in pairs and not as features; an inactive feature alone is nothing [R22] | low | jvm | "after the active branch forms are read, not features and not in pairs", simulation, JVM table |

## #()

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| R-76 | `%`, `%1`, `%3` alone, `%&`, in every collection, prefix, tag and metadata inside the literal | `(fn* [p1__N# …] body)` with the gaps filled and `& rest__N#` last; the body's spans are those of the source | high | jvm | simulation, "`#()` reads as the JVM's `fn*` form…" |
| R-77 | `%3` only in a discarded form, or only in a branch that is not active | The parameters the JVM makes: a `%` counts where it is read [R18] | mid | jvm | "a % of a #() counts and is checked where it is read…", JVM table |
| R-78 | `%20` and `%21` [R14]; `%0`, `%01`, `%x`; a literal in a literal, also in a branch that is not active or a discard | The messages of `features.md` at the symbol, where it is read [R18], or at the inner `#(` | mid | unit | "a % of a #() counts and is checked where it is read…", "`#()` rejects %N past MAX_FN_ARG…", simulation |

## Dialects and options

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| R-80 | Each source-only construct in `.edn`, at top level and nested, with something wrong after it | `X not allowed in EDN` or `Invalid token: ::` at the construct, not at what follows | mid | unit | part: "edn dialect rejects source-only syntax" has no position |
| R-81 | One program without source-only syntax, read in both dialects | The same tree and spans | mid | model | simulation |
| R-82 | `read_eval = .pass` before a list, a symbol, a number, a keyword, `nil`, a malformed name, with and without a space | Tag `=` and the form that follows, read by the ordinary rules [R7]; always an error in `.edn` and by default; F-35 has the same in a stream | mid | unit | "the form after #= is read by the ordinary rules", "rejected unless the caller asks for it" |
| R-85 | `fn_id_base` of 0 and 57 for a program read whole and in pieces | The same parameter names | low | unit | "`#()` reads as the JVM's `fn*` form…" |
| R-86 | `(Object.)`, `(Object. 1)`, `'(Object.)`, `[Object.]`, `(f Object.)`, `(^:a Object.)`, `#(Object.)` | Only the bare head of a written list becomes `clz/sentinel`, spanning `Object.` [R14]; the body of `#()` keeps `Object.` [R29] | low | unit | "`Object.` at the head of a written list is `clz/sentinel`" |

## Positions and diagnostics

| ID | State and action | Expected | Risk | Layer | Covered by |
|---|---|---|---|---|---|
| R-90 | Every kind of node after tabs, `é`, a four-byte character, CR LF, a lone CR, a string of three lines | Start at the first byte of the form, prefix included, end one past its last; a prefix form ends where the form it takes ends [R30]; columns count bytes [R14], lines count line feeds | high | model | simulation |
| R-91 | The parent of each node | Its span covers its children's, siblings do not overlap and stand in source order (but for the nodes made for `#()`, which carry the span of the literal); `nodeStartingAt` finds the outermost node at each start, in a `#()` too [R17], and nothing between | mid | model | simulation, "nodeStartingAt finds the forms of a #()" |
| R-92 | One fault of each kind put at a random place of a valid program | `err`, `msg`, `lexeme`, `line` and `col` of that fault, whatever stands around it; the message is the JVM's or on the list of `features.md` [R13, R31] | high | model | part: simulation; `err` is not compared |
| R-93 | Two faults of different kinds in one program | The one the JVM reports first | mid | jvm | part: "deepest token wins on second line" |
| R-95 | A closer too many, too few and of the wrong kind, at each depth of a program | `UnexpectedToken` at the closer, or `UnterminatedCollection` at the end of input, without a message | mid | model | part: simulation; for a missing closer `failedAtEnd()` alone |
| R-97 | An empty source, only space, only comments, only discards, only empty conditionals | No roots, no diagnostic | low | unit | part: "top-level no-match produces zero roots" |

## Suspicions

Found by reading and then run. Numbers 1 to 5 and 7 to 12 held. Number 6 did not (the JVM refuses these with the same message), nor did 14; 13 is a matter of wording, the levels themselves are counted alike.

1. `src/parser.zig:697`: a feature is taken from its token without the check every other keyword gets, so `#?(:a/ 1 :clj 2)` and `#?(: 1 :clj 2)` may read as `2` (JVM: `Invalid token: :a/`).
2. `src/parser.zig:693`: a feature that is no keyword is reported by its first token and before it is read: `#?((a) 1)` names `(`, `#?(1x 1)` is not `Invalid number: 1x`, `#?(::clj 1)` is refused where the JVM reads nothing.
3. `src/parser.zig:746`: a splice looks at the node's own kind, so `[#?@(:clj ^:a [1 2])]` may fail although its value is a vector; so may `[#?@(:clj '(1 2))]`, a list of two on the JVM.
4. `src/parser.zig:645`: `#?@` where one form is needed (`[#_ #?@(:clj [1 2])]`, `['#?@(:clj [a b])]`, `[^#?@(:clj [:a b])]`, `[#?(:clj #?@(:clj [1 2]))]`) fails without a message; the JVM takes the first element and splices the rest after the form.
5. `src/parser.zig:1094`: the parameters are collected from the finished body, so a `%3` in `#(f #_%3)` or `#(f #?(:cljs %3 :clj 1))` may not count, and `#(f #_%x)` and `#(f #_%21)` may be read.
6. `src/parser.zig:1145`: `%` runs on as a name does, so `#(f %1%2)`, `#(f %1'a)` and `#(f %1#_x)` may be `arg literal` errors; the JVM reads a number after the `%`, which ends at a macro character. `%1N` and `%+1` are numbers there as well.
7. `src/parser.zig:1021`: the keys of a namespaced map are compared before its prefix is checked, so `#:a/b{:x 1 :x 2}` may be a duplicate key where the JVM reports the namespace.
8. `src/parser.zig:950`: `#:a{:b}` is an odd `Map literal`; the JVM says `Namespaced map literal must contain an even number of forms`.
9. `src/parser.zig:1020`: `#:"a"{}` and `#: a{}` may ask for a map; the JVM names the namespace.
10. `src/parser.zig:720`: with `.preserve`, `#?[1]` fails without the message that `.allow` gives, and the JVM gives it in both.
11. `src/parser.zig:900`: the rewrite of `(Object.)` sits in the list function only, so `#(Object.)` may keep `Object.`.
12. `src/parser.zig:561`: `failedAtEnd()` looks at the token the diagnostic stands on. Any message placed at the current token after the wrong form was read is at the end of input when that form was last: the splice of [R3], and whatever else uses `failMsg` after a parse.
13. `src/parser.zig:602`: a conditional and its branch each take a level and `#?@` takes none, which `features.md` does not say; `[1]` with `max_depth = 1` fails at the `1`.
14. `src/lexer.zig`, `readCharacter`: a character literal goes on through `#`, `'` and `%` in both dialects; `clojure.edn` has no `%` macro and may differ from `LispReader` after `\a%`.

## Requirement trace

Bullets of `features.md` in their order within the section, with the rows that check them. The sections not listed are in [running.md](running.md).

| Section | Rows per bullet |
|---|---|
| Reading names and whitespace | R-01; R-02, R-04; R-03; R-06; R-05, R-07 |
| Reading numbers | R-10, R-12; R-11, R-13, R-14; R-15; R-16, R-17; R-19; R-18 |
| Reading characters and strings | R-25, R-26; R-27; R-28; R-29; R-04, R-05 |
| Reading collections and rejecting duplicate keys | R-35; R-36; R-37, R-41; R-38; R-39, R-40, F-58 |
| Attaching metadata | R-45, R-48; R-46; R-47 |
| Reading tags, namespaced maps and discards | R-52, R-54; R-55; R-56, R-57; R-58, R-59; R-82, F-35 |
| Resolving reader conditionals | R-65, R-66; R-67, R-68; R-69; R-70; R-71, R-72, R-73 |
| Reading `#()` | R-76, R-77; R-85; R-78 |
| Choosing a dialect | R-80, R-81; F-54 |
| Locating forms and errors | R-90, R-91; R-92, R-93, R-95, R-97; F-41; F-42 |
| Accepted differences from the JVM | R-80; R-54; R-52; R-54, R-57; R-07, R-56; F-41; R-07, R-90; R-38, R-56; R-03; R-52; R-11; R-15; R-28; R-38; R-38; R-55; R-46, R-47; R-65; R-67, F-33; R-68; R-67; R-86; R-78, F-54; R-29 |
| Messages that are not the JVM's | R-92 |
| Gaps | no row (none is known) |

## Merged IDs

The number stays with its first row and is not given out again. No row was dropped without another taking its check.

| ID | Now in | Why |
|---|---|---|
| R-30 | R-27 | the same table of octal escapes and what follows them |
| R-53 | R-52 | one shape of tag name among the others |
| R-60 | R-57 | one table of prefixes that are refused |
| R-83 | F-54 | the same limit, shapes and positions |
| R-84 | F-24 | the same option and the same two checks |
| R-94 | F-41 | the same prefixes and the same function |
| R-96 | F-42 | the same function and the same three places |
| R-98 | F-41 | the malformed half of the same check |
