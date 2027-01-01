# Known inaccuracies

Every known case, measured against instrumented execution counts (`nyc`), which
observes rather than infers. Reproduce with `pnpm run test:model`,
`pnpm run test:fuzz` and `node tools/bench.mjs`.

Anything below that is a _deviation_ rather than an inaccuracy, meaning a place
zcov deliberately answers differently from istanbul, is declared in
`test/model.mjs` with the reason and the reference source that justifies it. The
suite fails on an undeclared difference, and also on a declared one that stops
happening, so this list cannot drift from what the code does.

Reporting code that never ran as covered hides risk, so the fuzzer allows none of
it: it fails if one line, function or branch that `nyc` never counted is reported
as covered, on shapes including labelled `break`/`continue`, `for-of`, optional
chaining, destructuring, nested functions and `throw`/`catch`. Five cases get past
its default seeds: [code a block never reached](#code-a-block-never-reached),
[code that waited during a dump](#code-that-waited-during-a-dump) and
[minified code](#minified-code), which it does not build, and code after
[an early return](#code-after-an-early-return) or
[a loop that makes functions](#code-after-a-loop-that-makes-functions), which other
seeds do hit. [Dead loop bodies](#dead-loop-bodies) cause the opposite error, code that
ran reported as uncovered, which wastes a reader's time rather than hiding risk.

Rate, bundled or not: 9 of 23,657 lines (0.04%), 6 of 11,359 branches, 0 of 1,224
functions. The suite reports 13, which is the same thing counting a branch
disagreement once per line rather than once per branch. Two fixed corpora are
exact.

## Dead loop bodies

Every one of the nine is a statement after a loop whose body never ran.

```js
for (let i = 0; i < 0; i++) {  //  body never executes
  later(() => i);
}
return total;                  //  runs, reported as uncovered
```

V8 miscounts what follows two kinds of loop: a `for (let …)` with a function inside
it, and a `for…in` over `null` or `undefined`. When the body never ran, V8 says the
code after the loop did not either, and joins the two into one zero range. That
range runs to the next one V8 emits, or failing that to the end of the _enclosing_
range, and swallows what follows the loop. Control flow recovers some of it, most often
what comes before a later `if`, `switch` or loop whose body ran on lines of its own. The
rest of the block mostly reads as dead, even statements V8 counted right, since nothing
runs after code that never did. Six of the nine are the `return` a function ends with.

Clipping the range back to the body has now been tried four times and is wrong
every time. The reason is that V8 omits a nested counter whose count matches its
parent's, so where a dead loop sits inside an already-dead region the body gets
no range of its own, and the outer range's overshoot is the only record that the
body is dead. Clipping deletes that record: the last attempt guarded on the
loop's header having been reached, which is sound in itself, and still traded
these 9 for 47 lines and 7 branches reported as covered that never ran.

Not to be confused with the opposite move, which is right. Where the range is a
_continuation_ counter, one recorded at a statement boundary rather than for a
block, its end can only be too short. Widening it to the end of the enclosing
statement list can only lower a count, unless V8 set it too high, as it does after
[a loop that makes functions](#code-after-a-loop-that-makes-functions), or counted
nothing around it, as it does for
[code that waited during a dump](#code-that-waited-during-a-dump).

## Code a block never reached

```js
try {
  fails();                     //  throws
  after();                     //  never runs, reported as covered
} catch {}
```

V8 counts a block when it is entered, not each statement in it. Unless a `return` or
another jump marks the place, code the block never got to keeps the block's count:

- code after an expression that throws, such as a call, `null.x` or a `let` read
  before its declaration;
- code after a call that never returns, such as `process.exit()`, in every function
  waiting on it;
- the body of a function whose parameters throw, and class fields after one that
  throws;
- the body of a generator called but never iterated;
- a module loaded but never evaluated, because one imported before it threw;
- the first operand of `||`, `&&` or `??` in an expression that was skipped: a
  default nobody used, the right of a `??=`, the arguments of `o?.m(…)` when `o` is
  null, or a loop's condition or update after a `break`. Only the second operand has
  a count of its own.

`c8` reads the same ranges and counts these lines the same. `nyc` gets them right by
counting as the code runs, which is why matching instrumentation exactly is not
reachable by inference, and why static exit accounting was not worth building.

## Code after an early return

```js
function f(a) {
  if (!a) { return 0; }        //  one call of two
  const b = a > 1 ? 2 : 3;
  if (b) { return b; }         //  every time, though skipping it is reported as taken
  return 1;
}
f(0);
f(1);
```

V8 ends the count of what follows an early exit at the next range it emits, here an
arm of the conditional, and zcov puts back the rest. When the block before it ran
exactly as often, V8 joins the two into one range, and nothing is left to show where
the second began. The code after that range then reads the count of the enclosing
block. The eight default seeds of the fuzzer never hit this. The next 96 do, on 22
branches and 4 lines, out of 281,555 lines.

## Code after a loop that makes functions

```js
const later = [];
for (let i = 0; i < 3; i++) { later.push(() => i); }
if (later.length) { later.pop(); }  //  runs once, though skipping it is reported as taken
```

After a `for (let …)` with a function inside it, V8 counts what follows once for each
pass instead of once. That makes 3 here, so the `if` looks skipped twice, and the lines
after the loop count too high. When there was no pass at all, V8 counts
[zero](#dead-loop-bodies). The next 96 seeds hit this on 4 branches.

## Code that waited during a dump

```js
setTimeout(() => v8.takeCoverage(), 5);
await sleep(30);               //  the dump is taken here
if (failed) {
  retry();                     //  never runs, reported as covered
}
finish();
```

Each dump starts V8's counts over. Code that resumes after an `await` or a `yield` is all
the next dump counts of its function, which did not start again and reads zero. V8 leaves
out a block that did not run there, since the function around it reads zero as well, and
zcov gives the block the count of the code that resumed. It takes a program that
collects its own coverage while it runs, with `v8.takeCoverage()` or the inspector.

## Minified code

```js
if (!ready) wait();            //  never runs, though this is the side reported as taken
else start();

if (p) return p * 2;           //  returns
return 0;                      //  never runs, reported as covered
```

zcov reports what the output does, and a minifier writes other code than the source has.
The `if` becomes `ready ? start() : wait()`, with its sides in the other order. The two
returns become `return p ? p * 2 : 0`, whose one `return` belongs to either line: the
minifier in Vite 8 maps it to the last. Returns of the same value share that value too, and
an `if` with no `else` becomes `ready && start()`, which has no side for skipping it.

The fuzzer does not minify. With the minifier in Vite 8.4.6, its default seeds report 294
lines as covered that never ran, and too many sides of a branch as taken on 34 more, out of
23,657. With esbuild's, those are 11 and 17.

## Bundler-deleted code

A source may contain code the bundler removes, such as a deliberate
temporal-dead-zone probe or a debug-only branch. zcov reports what actually
ran; an instrumented oracle over the _source_ reports what the source says. Two
disagreements on one real workload are this, and zcov is arguably right.

## Not line coverage

Default parameters are left out of the report unless V8 proves they were
skipped. V8 emits ranges only for code that did not run, so a default being used
is undetectable; a zero range covering the expression does prove it was skipped,
and that case is reported as not-taken. The range of a default that is itself a
function counts its calls, so a zero there does not prove it. Where there is no other
range the branch is omitted rather than guessed at in either direction, so it neither
helps nor hurts the percentage. c8 and Vitest's engine report taken, which is a
fabrication and their single largest source of branch false positives: 2,400 on one
corpus where zcov has 0. The cost is a smaller branch denominator than theirs.

Functions are exact. 1,224 of 1,224 agree with instrumentation across the fuzz
corpus, in both directions, and 38 hand-written constructs, which is every method
shape there is, agree on line, count, `FNF` and `FNH`.

Private methods are counted, and istanbul does not count them. Its visitor
registers `ClassMethod` and `ObjectMethod`
(`istanbul-lib-instrument/src/visitor.js:638,642`) and babel parses `#m() {}` as
`ClassPrivateMethod`, which is not in the list. On
`class A { pub() {} #priv() {} usePriv() {} }`: zcov `FNF:3`, c8 `FNF:3`,
ast-v8-to-istanbul `FNF:3`, nyc `FNF:2`. zcov follows the majority, so its
function total is higher than nyc's for a class with private methods.

Methods are named rather than `(anonymous_N)`. istanbul reads
`node.id?.name ?? node.name` (`visitor.js:380`), and a babel method node has
neither, because the name is in `.key`. zcov emits the name, byte-identical to
what c8 emits for the same input. No count changes.

Files no JavaScript parser can read, such as `.vue` and `.svelte`, take their
line denominator from what the source map anchors rather than from a parse, so
they report fewer lines than c8 does for the same input. zcov reports the lines
that are code; c8 also counts template lines. One that never loaded has no
anchors either, so there is nothing to take a denominator from: it is named under
the table as "not analysed" and left out of the totals rather than given a
made-up one.

`nyc`'s `ignoreClassMethods` has no equivalent, so a method that config would
drop is reported. It is the only thing in istanbul's own corpus zcov still
counts lines for that istanbul does not, two lines across 191 cases, and
`pnpm run test:corpus` prints the count.
