# Reader parse paths take a long-lived and a scratch allocator

Status: accepted (2026-10-01, decision D1 on clz#489; implemented with clz#489 and clz#481). Written in clz before the reader left it: `AGENTS.md`, `edn_builtins`, `main.zig`, `bench-reader` and the commit named below are clz's.

## Context

Every reader call site handed stage 1 and stage 2 one allocator, the caller's `parse_arena`. An arena's `free` reclaims only the most recent allocation, so anything the reader freed mid-build stayed reserved until the arena died: par_tape's slab, `jobs`, `conts` and `offs`; par_parse's pair table, chunks and per-chunk arrays; and on an OOM or `chunk_failed` fallback, whatever the parallel attempt had allocated before it gave up. As reported in #489 (build mode and script not recorded there), the parallel parse of the then 459 KB corpus left 38.8 MB of arena against 18.5 MB for the sequential one, and the Linux `--max-memory` floor for a 1.2 MB script rose from 192M to 196M; these are not comparable with the measurements under Consequences. AGENTS.md requires every allocation to flow through a caller-supplied allocator, so the reader could not quietly pick a better allocator for its transient state on its own.

## Decision

Reader parse paths take two caller-supplied allocators. The long-lived one (normally the arena) receives what outlives the call: the tape's arrays, the AST's tables, `Ast.owned` and the par_parse slab block it keeps, since atom slices point into that block. The scratch one must have a real `free`; the session and `require` sites pass the arena's `child_allocator`. It receives transient state, freed before the call returns: par_tape's split points, slab, jobs, relexed ranges and offsets; par_parse's pair table, chunks and per-chunk plans and states; and the sequential parser's `child_stack`.

Since clz#567 the sequential stage 1 takes the pair too, as `Tape.buildScratch(allocator, scratch, source)`: its block indexes for a source past 128 KiB go to the scratch, and `Tape.build(allocator, source)` is the single-allocator convenience.

The signatures are `par_tape.build(allocator, scratch, source, pool)`, `par_parse.parseAllAstPar(allocator, scratch, tape, opts, pool, diag)` and `Parser.initFromTape(allocator, scratch, tape, opts)`. A caller whose whole allocation dies with the call may pass one allocator for both roles: `edn_builtins.readAttempt` passes its per-call scratch arena twice, because the tape and the AST it reads one form into are discarded on return. `Parser.init(allocator, source, opts)` is the single-allocator convenience for such callers (the `main.zig` boot and script checks, tests).

Inside par_parse the long-lived allocations are ordered so that a fallback frees them last-in-first-out: the slab block is the last long-lived allocation before the per-chunk parse, and the final tables come after it and are freed in reverse on OOM. An arena therefore reclaims a failed parallel attempt's slab block and tables in place, and the sequential parse that follows starts where the attempt started. That does not make the footprint equal to a plain sequential parse: the arena may now hold a larger buffer, and the sequential parse's list growth fragments it differently. The PR review measured an input whose every chunk failed (`#(%20)` × 3000, before plans counted `%N`) at 36.8 MB of arena against 31.3 MB on main.

## Alternatives rejected

**Reorder the allocations so the arena's LIFO free reclaims everything.** This needs no new parameter, but every transient allocation would have to be freed in exact reverse order of allocation, interleaved with the long-lived ones the result keeps. The tape is built before the parse and outlives it, so par_tape's slab, freed after the tape's final arrays are allocated, can never be the most recent allocation; the same holds for the pair table under the parse's final tables. The invariant would also be invisible at call sites and break silently on the next reordering.

**A reader-private allocator** (the reader choosing `page_allocator` or a general-purpose allocator for its scratch). It would fix the stranding without touching callers, but it contradicts the AGENTS.md rule that all allocations flow through a caller-supplied allocator, and it would hide from tests and embedders (the iOS library, the bench) where the reader's memory comes from. Two explicit parameters keep the rule literally true and let a test pass a counting or poisoning scratch.

## Consequences

The arena now holds only what the AST keeps. On the 524 KB bench corpus a parallel read's arena falls from 44.6 MB to 14.0 MB, with a 3.6 MB scratch peak that is returned before compilation starts (`zig build bench-reader` memory probe, ReleaseSafe). On x86_64 Linux the smallest `--max-memory` at which `clz --bench-read --no-cache` reads a 1.2 MB corpus, with the pool running, falls from 115 MiB to 72 MiB (ReleaseSafe `zig build dist` binaries, `ac689e1` against this change). With the arena's child as scratch, each transient allocation is an `mmap` and its free a `munmap`; that cost now lands in `read.tape` and `read.parse` instead of the arena `deinit` in `read.free`. A scratch must be safe to use from the calling thread only; workers never allocate from it.
