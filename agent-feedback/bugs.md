# Suspected Bugs

Out-of-scope defects noticed while working on something else. Format and rules: [README.md](README.md).

## Deeply nested expressions overflow the stack and kill the whole run

`src/scan.zig` › `flattenLogical` | 2026-07-26 | impact:med | effort:med

Two unbounded recursions crash the published binary with SIGSEGV rather than costing one script.
zcov's own is `flattenLogical`, which recurses once per operand: `var x = 1` followed by 150,000
`||1` segfaults (Debug shows the recursive frames at `scan.zig:972`), while 120,000 is fine. The
other is inside yuku's parser and fires much earlier — `(((...1...)))` nested 8,000 deep, 20,000
nested arrays, objects, `if`s or arrows all segfault, with the Debug trace in
`parser/syntax/expressions.zig`. Both matter because a stack overflow is not catchable: `scanOne`'s
`catch` around `scan.prepare` handles a parse *error* gracefully, but this takes the process down and
loses every other script's coverage. Suggested direction: make `flattenLogical` iterative with an
explicit stack, and either raise the worker stack via `std.Thread.SpawnConfig.stack_size` or ask yuku
for a depth limit that returns an error. Re-check by scoring a dump over a file generated with
`"var x = 1" + "||1".repeat(150000)`.

## The `--all` walk never sees symlinked sources

`src/cli.zig` › `report` | 2026-07-26 | impact:low | effort:low

The denominator walk keeps only `entry.kind == .file`, so a symlinked source file is skipped and a
symlinked directory is never descended into — silently, with no "not analysed" entry. Monorepo
setups that link packages into a tree lose those files from the denominator while the README
promises `--all` "parses every JavaScript or TypeScript source matching the include patterns".
Loaded symlinked files still report (V8 names the real path), which makes the gap inconsistent as
well as silent. Suggested direction: stat symlink entries and treat file targets as files, or at
minimum list them as not analysed. Re-check with `ln -s <file>.js src/linked.js` under the root:
it appears nowhere in the table.

## A source map's `sourcesContent` is never used

`src/scan.zig` › `prepare` | 2026-07-26 | impact:med | effort:high

A map may carry its originals inline in `sourcesContent`, and for a generated-only
artifact that is the only copy there is. zcov always looks for the file on disk,
so such a source is listed as "not analysed" and contributes nothing. This is a
gap rather than a wrong number, and closing it means threading the embedded text
through the denominator walk, which currently reads from disk by path. Decide
precedence against an on-disk copy before starting. Re-check with a bundle whose
map has `sourcesContent` and whose sources do not exist.

## Segment-derived counts take a maximum across processes where the rest sum

`src/cli.zig` › `scanOne` | 2026-07-26 | impact:low | effort:low

A line recovered only from mapping-segment evidence keeps the largest count any
one process saw, while lines, functions and branches saturating-add across
processes. Duplicating a dump therefore leaves such a line at `DA:1,1` where a
directly-hit line would read 2. Only the magnitude is affected, never the
covered/uncovered verdict, which is why no suite caught it. Suggested direction:
keep the per-set maximum, then add across sets (`src/scan.zig` › `scoreSet`) and
workers the way `record` does.
Re-check by reporting one dump, then the same dump twice.

## Ranges V8 joined are read as one block

`src/scan.zig` › `continuationReach` | 2026-12-31 | impact:med | effort:high

V8 joins two ranges that touch and have the same count (`MergeConsecutiveRanges` in its
`src/debug/debug-coverage.cc`), then drops a nested one that has its parent's count, so where a
block ended is lost. `continuationReach` restores a continuation only when it still starts where a
statement ends. One joined to the block before it stays cut at the next range V8 emits, and what
follows reads the count around it: [ACCURACY.md](../ACCURACY.md) › "Code after an early return".
Widening the joined range as well fixes most cases and breaks others, because V8's own count after a
`for…in` over `null` or a `for (let …)` with a function inside is wrong ("Dead loop bodies").
Suggested direction: rebuild each block's count from the AST in the order V8 merged them, rather than
widening ranges one at a time. That could also replace the forward rule in `src/cli.zig` ›
`walkOne`, which takes everything after dead code for dead: without the rule, seeds 1 to 32
disagree on 66 lines and branches instead of 92, but report one more as covered. Re-check with
`node test/fuzz.mjs $(seq 9 104)`, which reports 30 lines and branches as covered that never ran, 4
of them after a loop that makes functions.

## Two one-line branches at column 0 are folded into one

`src/cli.zig` › `foldCoarse` | 2026-12-31 | impact:med | effort:med

`if (a) t = 1; else if (b) t = 2; else t = 3;` at column 0 of a script with no map reports one group
with both arms taken, where `nyc` has two, [0,1] and [1,0] for `a = 0, b = 1`. The fold is for a map
that names no columns, which puts an entry at column 0 beside the same entry placed precisely by
another script. It takes any entry at column 0 for one of those, so a real group there is added to
the one later on its line: an arm that never ran reads as taken. Suggested direction: fold only an
entry that came from a map with no other column on that source line. Re-check by running that line
after `let t, a = 0, b = 1;`.

## Arms a minifier turned around keep the output's order

`src/scan.zig` › `collectItems` | 2026-12-31 | impact:med | effort:med

[ACCURACY.md](../ACCURACY.md) › "Minified code". A source always has the arm
taken when the condition holds first, and a map places each arm's own code, so a group whose second
arm maps to before its first was turned around and its counts could be swapped back. An `if` with no
`else` gives nothing to compare. Re-check by minifying `if (!a) f(); else g();` with esbuild and
comparing with `nyc` on the source.

## A parenthesized operand starts a branch group of its own

`src/scan.zig` › `collectItems` | 2026-12-31 | impact:low | effort:low

`(a && b) || c` reports two groups of two arms where istanbul reports one of three: `nested_logical`
and `flattenLogical` do not look through parentheses, which babel drops. Every count is right and the
branch total is one higher. Looking through them changes totals people already have, so decide that
before starting. Re-check by comparing `BRDA` records for that expression with `nyc`.

## A block that did not run after an await reads as covered in a later dump

`src/scan.zig` › `applyContinuations` | 2026-12-31 | impact:med | effort:high

[ACCURACY.md](../ACCURACY.md) › "Code that waited during a dump". When `v8.takeCoverage()` runs while a
function waits, the next dump has a continuation for what resumes, inside a function whose own count
is zero. V8 ends the continuation at the first block that did not run and then drops that block,
because its zero is the function's. Widening the continuation puts the block back under its count.
Leaving it as V8 wrote it, where the function's own count is zero, trades one error for another: over
8,755 fuzzed lines after an `await`, 950 that never ran no longer read as covered, and 201 that ran
after a `?:` or an `&&` read as never run. Suggested direction: past the end V8 gave a continuation, a
block V8 left out has the count of the range around the continuation, so the AST has to say where
blocks are, as for the joined ranges above. Re-check by running
`setTimeout(() => v8.takeCoverage(), 5); await sleep(30); if (failed) { retry(); } finish();` over
several lines: `retry()` never ran.

## A module imported with a query reads as never run

`src/cli.zig` › `readScript` | 2026-12-31 | impact:med | effort:low

`await import("./lib.mjs?v=1")`, which tests use to load a module afresh, reports every line of
`lib.mjs` as never run, or leaves the file out with `--no-all`. V8 names the script by its whole URL,
and `readScript` takes `lib.mjs?v=1` for the file's name. A fragment does the same. Suggested
direction: cut a `file://` URL at its first `?` or `#` before decoding it, since either character in a
file's own name is percent-encoded there. Re-check by calling a function of a module imported that
way: `c8` counts the call.

## A branch has another number in each report

`src/cli.zig` › `realMain` | 2026-12-31 | impact:med | effort:med

Groups are numbered after the default parameters nothing proved are left out, and from whatever the
scripts of that run held, so a branch is block 2 in one report and block 1 in another. A test suite
split over machines uploads one `lcov.info` each, and Codecov, which matches branches by those
numbers, calls a side nobody took covered when two reports number it differently: 61 of 28,555 lines
in Marko's suite split in three, or 0.2% too much coverage. Suggested direction: number from the
source's own parse, unproven defaults included, which also gives every block the number `nyc` gives
it. That parse exists for a script V8 ran and for a file nobody loaded; one reached only through
bundles needs it too, since a bundler drops branches it can settle. Re-check with
`function pick(size = 1) {}`, `if (process.env.USE) pick();` and `if (process.env.NEVER) pick();` on
lines of their own, run with and without `USE`: the last `if` has to keep its number.

## A later dump is read one character off when a byte order mark was both kept and dropped

`src/cli.zig` › `restoreMark` | 2026-12-31 | impact:low | effort:med

A dump taken after an earlier one can leave out the script's own range, which is what shows whether
Node dropped the file's byte order mark, so it goes by the script's other dumps. Where the file was
imported, which drops the mark, and required as well, which keeps it, by one process or two, the
later dump of the second takes the first's answer. It needs such a file, loaded both ways, and a
program that calls `v8.takeCoverage()` itself. Two ways out were built and taken back: going by the process that
wrote the dump, whose id another container can share, and going by where V8 starts each function,
which differs by kind of function and by Node version. Re-check with a `lib.js` that opens with a
mark and holds `function ran() {` and `}function idle() {` on its first two lines: one run imports
it, another requires it, takes a dump and calls `ran`, and `idle` has to read as never called.
