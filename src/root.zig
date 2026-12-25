//! clz-reader: Clojure and EDN source text to a syntax tree.
//!
//! Two stages. Stage 1 lexes the whole input into a token tape (`tape`,
//! SoA offsets into the source; `tape_index` is its SIMD front end and
//! `par_tape` the multi-threaded build). Stage 2 parses the tape into an
//! index-based AST (`parser`, `ast`; `par_parse` is the multi-threaded
//! parse). Nothing here knows a runtime value model: turning the AST into
//! values is the embedder's job.
//!
//! The grammar of record is `grammar.edn` at the package root.
//! Allocation: every entry point takes its allocators (docs/adr/0002).

/// Tokens: tags and the scalar lexer the tape is checked against.
pub const lexer = @import("lexer.zig");
/// Stage-1 product: the token tape, line/column lookup.
pub const tape = @import("tape.zig");
/// Stage-1 SIMD token-start index.
pub const tape_index = @import("tape_index.zig");
/// Stage 1 over a `WorkPool`.
pub const par_tape = @import("par_tape.zig");
/// Stage-2 product: the index-based tree and its side tables.
pub const ast = @import("ast.zig");
/// Stage 2: recursive descent over a tape; literal decoders.
pub const parser = @import("parser.zig");
/// Stage 2 over a `WorkPool`.
pub const par_parse = @import("par_parse.zig");
/// Bracket pair table over a tape.
pub const pairs = @import("pairs.zig");
/// Top-level split points for the parallel parse.
pub const chunker = @import("chunker.zig");
/// Duplicate map/set key detection on the AST.
pub const dup_keys = @import("dup_keys.zig");
/// Pre-spawned workers for the parallel stages.
pub const work_pool = @import("work_pool.zig");
/// Allocation helpers that skip the safe-build `undefined` fill.
pub const unpoisoned = @import("unpoisoned.zig");
/// Incremental form-completeness tracking over a byte stream.
pub const form_tracker = @import("form_tracker.zig");
/// Skips the rest of a form a stream read rejected.
pub const form_skip = @import("form_skip.zig");
/// Appends the closers a text lacks at its end.
pub const parinfer = @import("parinfer.zig");
