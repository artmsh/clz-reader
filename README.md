<h1 align="center">clz-reader</h1>
<p align="center">Clojure and EDN reader for Zig programs: source text in, an index-based syntax tree with line and column out.</p>
<p align="center">
  <b>Stage:</b> beta · <b>Target:</b> personal · <b>License:</b> <a href="LICENSE">Apache-2.0</a>
  <br>
  <a href="#installation">Installation</a> · <a href="#usage">Usage</a> · <a href="#comparison">Comparison</a> · <a href="docs/DEVELOPMENT.md">Development</a>
</p>

```clojure
(defn shout [s] #?(:clj (str/upper-case s) :cljs s))
```

```text
list 2:1
  symbol 2:2 defn
  symbol 2:7 shout
  vector 2:13
    symbol 2:14 s
  tagged_literal 2:17
    symbol 2:17 ?
    list 2:19
…
```

<p align="center"><sub>Part of the tree the <a href="#usage">Usage</a> example prints for one form, read with <code>read_cond = .preserve</code>.</sub></p>

> [!WARNING]
> **Beta.** The Zig API changes without deprecation: parser options and the work-pool hook changed in October 2026, and no release is tagged, so pin a commit. clz and sedn depend on it, and CI runs the tests, a 200,000-case slice of the stage-1 fuzzer and clz's own reader suites on every push and pull request to `main`. It leaves beta with a tagged 1.0 whose API is held stable.

## Rationale

clz, a Clojure interpreter in Zig, needs to read Clojure source the way the JVM reader does: `#()` becomes `fn*`, numbers and characters decode to the values the JVM reads, and `1x` fails with the JVM's `Invalid number: 1x`. The Zig EDN libraries listed under [Comparison](#comparison) read EDN only, so clz grew its own reader, held to an executable grammar (`grammar.edn`) and built for large inputs with a SIMD lexer and a parallel parse. It was carved out of clz into this package so that it can be built, tested and versioned without the interpreter, and so that other Zig tools read the same syntax; [sedn](https://github.com/artmsh/sedn), an EDN editor, is the second consumer. The reader stops at the syntax tree, because turning forms into values depends on the embedder's value model (in clz that is a separate lowering pass).

## Features

- Reads the full Clojure reader syntax, including syntax quote, `#()`, metadata, reader conditionals, tagged literals, namespaced maps, regexes, ratios and big numbers; `Options.dialect = .edn` restricts it to EDN. Names may hold any character that Clojure allows in one (`:café`, `a:b`, `:http://x.y/z`), and whitespace is `Character.isWhitespace` plus the comma.
- Is held to the JVM's own answers: a table of 444 sources with what `LispReader` and `clojure.edn` 1.12 read from each, or that they fail, runs with the tests in both dialects.
- Gives every node a byte span with 1-based line and column, and reports the first error with its line and column and, where the reader has a message for it, the JVM's wording; [docs/features.md](docs/features.md#messages-that-are-not-the-jvms) lists the messages that differ.
- Resolves `#?` and `#?@` against `:clj`, `:clz`, `:default` and caller-supplied features, or keeps them unresolved with `read_cond = .preserve`; `read_eval = .pass` hands `#=form` to the caller.
- Lexes with NEON on arm64 and an SSSE3 classifier on x86_64 (picked at run time), checked against the scalar lexer by a differential fuzzer.
- Builds the tape and parses on a caller's worker pool (the tape from 64 KiB, the parse from 4096 tokens) and returns a tree element-wise equal to the sequential parse, falling back to it when the input does not split.
- Rejects map keys and set elements that Clojure finds equal (`1` and `1N`, `[1]` and `(1)`, `:b` and `:a/b` in `#:a{}`; with `tagged_data` also equal tagged literals).
- Tells a REPL after each byte whether a top-level form may have ended (`form_tracker.FormTracker`) and which bracket or string is still open (`bracketStatus`), and appends the closers missing at the end of an input (`parinfer`).

## Comparison

Compared with two Zig EDN libraries, at [edn-data](https://github.com/archaistvolts/edn-data) tag 0.15.1 and [zeal](https://github.com/earthfail/zeal) v0.0.3, from their READMEs.

| | clz-reader | edn-data | zeal |
|---|---|---|---|
| Reads | Clojure source and EDN | EDN | EDN |
| Result | index-based syntax tree with spans | `Result` tree, or a typed `T` via `parseFromSlice(T)` | `Edn` values |
| Tagged literals | `tagged_literal` nodes | handler per tag | handler per tag (`data_readers`) |
| Comments and whitespace | no nodes | kept with `Options.whitespace` | not stated |
| Writes EDN back | no | `formatter(src)` | `Edn.serialize` |
| Comptime parsing | no comptime entry point | `parseFromSliceComptime` | not stated |
| License | Apache-2.0 | MIT | GPL-3.0 |

A program that reads EDN configuration or data into Zig structs, at run time or at comptime, and may write it back, is better served by edn-data; clz-reader fits when the input is Clojure source or when positions matter.

## Installation

Requires Zig 0.17.0 or later (`minimum_zig_version`); the package has no dependency beyond `std`. There are no tagged releases; `zig fetch` pins the current commit in `build.zig.zon`:

```sh
zig fetch --save git+https://github.com/artmsh/clz-reader
```

```zig
// build.zig
module.addImport("clz_reader", b.dependency("clz_reader", .{
    .target = target,
    .optimize = optimize,
}).module("clz_reader"));
```

Optimize mode is per module: pass the consumer's, or a `safe` program will carry a `debug` reader.

## Usage

This program prints an outline of every form it reads:

```zig
const std = @import("std");
const reader = @import("clz_reader");
const Ast = reader.ast.Ast;

pub fn main() !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();

    const source =
        \\(ns demo (:require [clojure.string :as str]))
        \\(defn shout [s] #?(:clj (str/upper-case s) :cljs s))
        \\{:id #uuid "00000000-0000-0000-0000-000000000000", :tags #{:a :b}}
    ;
    const opts: reader.parser.Options = .{ .read_cond = .preserve };
    var p = try reader.parser.Parser.init(arena.allocator(), source, opts);
    const tree = p.parseAllAst() catch |err| {
        const d = p.diag.?;
        std.debug.print("{d}:{d}: {s}\n", .{ d.line, d.col, d.msg orelse @errorName(err) });
        return err;
    };
    for (tree.roots()) |id| outline(&tree, id, 0);
}

fn outline(tree: *const Ast, id: reader.ast.NodeId, depth: usize) void {
    const n = tree.node(id);
    for (0..depth) |_| std.debug.print("  ", .{});
    std.debug.print("{t} {d}:{d}", .{ n.tag, n.span.start_line, n.span.start_col });
    switch (n.tag) {
        .symbol => std.debug.print(" {s}", .{tree.symbolName(id)}),
        .keyword => std.debug.print(" :{s}", .{tree.keywordValue(id)}),
        .string => std.debug.print(" \"{s}\"", .{tree.stringValue(id)}),
        else => {},
    }
    std.debug.print("\n", .{});
    switch (n.tag) {
        .list, .vector, .map, .set, .tagged_literal => {
            for (tree.children(id)) |c| outline(tree, c, depth + 1);
        },
        else => {},
    }
}
```

```text
list 1:1
  symbol 1:2 ns
  symbol 1:5 demo
  list 1:10
    keyword 1:11 :require
    vector 1:20
      symbol 1:21 clojure.string
      keyword 1:36 :as
      symbol 1:40 str
…
map 3:1
  keyword 3:2 :id
  tagged_literal 3:6
    symbol 3:6 uuid
    string 3:12 "00000000-0000-0000-0000-000000000000"
  keyword 3:52 :tags
  set 3:58
    keyword 3:60 :a
    keyword 3:63 :b
```

With `#{:a :a}` in place of `#{:a :b}` the read fails at the second `:a`:

```text
3:63: Duplicate key
```

For large inputs build the tape with `par_tape.build` and parse it with `par_parse.parseAllAstPar`; both take an optional pool and are sequential below `par_tape.MIN_BYTES` and `par_parse.MIN_TOKENS`.

Every entry point takes its allocators. The parallel and tape-first paths take two: a long-lived one for what the result keeps and a scratch one, with a real `free`, for transient state ([ADR 0002](docs/adr/0002-reader-takes-a-scratch-allocator.md)). `Parser.init` is the single-allocator convenience for a caller whose arena dies with the parse. The worker pool's threading model is in [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md#threads).

Reading is two stages, a token tape and then a tree, with an explicit boundary so that a caller can keep, share or parallelize either; the module map is in [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md#shape).

## Scope

Built for clz and sedn and published as-is: issues on GitHub are read, but no response or fix is promised. It suits Zig programs that need Clojure or EDN source as a tree with positions; for EDN data straight into Zig structs see [Comparison](#comparison).

## Limitations

- The oracle that holds the parser to `grammar.edn` (an Earley engine) and clz's reader suites live in clz, which is not public; outside the author's CI only `zig build test` and the fuzzer run.
- It differs from the JVM reader in some corners: `#!` is an error and starts no comment, a record literal (`#user.Point[1 2]`) is a tagged literal the caller builds the record from, and a `'` that starts a form is an error in EDN, where `clojure.edn` reads it as part of a symbol. The list is in [docs/features.md](docs/features.md#accepted-differences-from-the-jvm).
- The tree has no nodes for comments and whitespace, and nothing writes a tree back to text.
- The parallel paths need 64-bit atomics (`work_pool.SUPPORTED`); on a 32-bit target they compile to the sequential ones.
- CI runs on Linux only. The suite also passes on macOS arm64, where the SSSE3 test is skipped; Windows is untested.

## Development

```sh
zig build test
zig build fuzz-tape -- --cases 200000
```

```text
Build Summary: 27/27 steps succeeded; 273/274 tests passed (1 skipped)
```

`zig build test` reads `test/corpus/`, a frozen snapshot of clz's `.clj` sources; `fuzz-tape` is the stage-1 differential fuzzer, built safe, and 200,000 cases is the slice CI runs. The other build steps, the corpus refresh procedure and the CI gate against clz are in [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

`hooks/install` puts a merge gate into a clone (`hooks/install --check` says whether it is in force): `main` then moves only to a commit that passed `scripts/gate.sh`, which takes a minute or two, so run it on the branch before merging. `git -c core.hooksPath=/dev/null …` bypasses the gate for one command; what it checks is in [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md#the-merge-gate).
