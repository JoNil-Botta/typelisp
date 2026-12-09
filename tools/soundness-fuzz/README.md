# Typed ownership soundness generator

`main.tl` is a seeded, replayable generator of TypeLisp programs that stress
the ownership checker. Every seed yields two programs from one generation
pass:

- a **valid** program whose expected stdout (`out=<value> hits=<cleanup-sum>`)
  is computed by the generator's own model, and
- an **invalid twin**: the same program plus exactly one injected snippet of a
  named violation class (use-after-move, move-while-borrowed,
  mut-borrow-alias, double-move-across-branch, use-after-cleanup,
  borrow-outlives-owner, move-in-loop, arena-escape, ...).

Programs combine nested places (structs, tuples, fixed arrays, `Box`, enums
with payloads) with partial moves, reinitialization, `&`/`&mut` borrows,
`replace!`, closures, implicit cleanup owners (`with`, `let` discharge,
ownership transfer) and control flow (`if`, `match`, `while`,
`while true` with `break`/`continue`, early `return`). The model tracks each
place's static state (initialized, moved, maybe-moved) and run-time value
and only emits operations the static state admits.

## Families

A seed names its family: `seed = family * 1000000 + index`. `main.tl`
dispatches on the family. [DESIGN.md](DESIGN.md) gives the grammar, the model
rules, the bounds and how expectations are derived.

| Family | Seeds | Module | Grammar | Invalid-twin classes |
| ------ | ----- | ------ | ------- | -------------------- |
| 0 | 0-999999 | `main.tl` (#10933) | the core ownership generator described above | the 20 classes above |
| 1 | 1000000-1999999 | `place_cf.tl` (#7781) | Box owners in nested struct/tuple/enum places; moves, partial moves, reinit, `replace!` in if/match joins, arms of type `never`, loops with break/continue/return arms | use after move/join/break/match move, whole use after partial move, use in a diverging arm (E0208); move reaching a backedge or `continue` (E0211) |
| 2 | 2000000-2999999 | `borrow.tl` (#7859) | family 1 plus let-bound `&`/`&mut`, a reference chosen through a join, a borrow across a loop, borrowed `match`, per-iteration borrows, reference and lifetime-parameterized struct holders, auto-borrow and reborrow at `(& T)`/`(&mut T)` formals | move, write, `&mut` or read conflicting with a live borrow, including through a backedge, or with a two-phase `&mut` argument (E0207); use of a moved place inside a borrow construct (E0208); a reference or struct field outliving its referent's scope (E0205) |
| 3 | 3000000-3999999 | `cleanup.tl` (#7860) | cleanup-owning structs and enums bound by `with`, nested `with` and counted loops left by fallthrough, `return`, `try`, `break` and `continue`; exact cleanup order and count | move of the owner or an owned field, in a leaving arm, escape, capture, aggregate store, undischarged `let`, `let` taking the owner (E0211); use after cleanup (E0208) |
| 4 | 4000000-4999999 | `arena.tl` (#7861) | nested `with-arena` regions holding Box-backed cells and borrows two aggregate levels deep, first-class arenas with phases, rewind, `with-escape`/`with-scratch` clone-out; a poisoned-memory canary | region value escaping to a binding, field, tuple, enum, closure, result or `in-arena` store; clone-out of a reference; #8171/#8173 shapes; use after rewind or `destroy-safe!` (E0208) |
| 5 | 5000000-5999999 | `conc.tl` (#7862) | escaping and non-escaping closures with by-value and `&`/`&mut` captures, typed spawn/join, `spawn-i64-vec` arena tasks, bounded channels with one sender; confluent by construction | capture of a moved place, double join, use after send (E0208); escaping reference capture, spawned reference (E0205); cleanup-owner capture (E0211); non-sendable spawn captures (E0217) |
| 6 | 6000000-6999999 | `metamorphic.tl` (#7863) | core seed `n` re-emitted through hygienic macros, `for` loops and `: Decls`-spliced declarations | the core seed's class and code, unchanged |

## Running

```sh
scripts/run-soundness-fuzz.sh --cases 500 --seed-start 1 --jobs 4 \
    --compiler target/stage0/typelisp --out-dir target/exp/soundness-fuzz
scripts/run-soundness-fuzz.sh --replay 42   # one seed, keeps its work files
```

`--compiler` defaults to `$TYPELISP_BIN`, then `target/stage0/typelisp`.
`--jobs` is capped at 4. The generator can also print one program:
`soundness-fuzz <seed> valid|invalid|expect`. A failing seed is shrunk with
`--reduce` (see Reducer).

## Oracles

- Invalid twin: `check` exits 1, never a crash, and `build` agrees. The
  twin differs from the valid program by exactly one injected line, and the
  first diagnostic must carry the class's expected code (manifest column 4);
  a different code is a `reject-wrong-reason` failure. A right code whose
  primary span is not the injected line is the non-fatal
  `reject-wrong-span`, counted and listed in the summary (known sources:
  #10955 E0205 field stores, #11145 E0221, #11147 E0211 cleanup owners,
  #11155 E0217 spawn captures). An accepted violation is a soundness finding.
- Valid program: `check` accepts, `compile --verify-ir` is clean at opt 0
  and 2, and the program built at `--opt-level 0/1/2/s` exits 0 with the
  model's exact stdout while arena poisoning is enabled.

Failing seeds are copied to `<out-dir>/failures/seed_<n>/`. The run also
fails when the number of result rows differs from `--cases`. The
`soundness-fuzz-smoke` CI gate runs fixed, known-clean seed ranges: 16 core
seeds from 219 and 8 seeds from the start of each of families 1-6.

Not generated: let-bound `&mut` of a whole register-resident local (rejected
by design, SPEC 3.10) and by-value `Box` closure captures (check accepts but
lowering rejects them).
The use-after-closure-capture class never uses the `while` wrapper: a closure
captures its whole root by value, so a capture inside a loop is a second
(loop-carried move, E0211) violation.

## Reducer

`soundness-fuzz --reduce <seed> <compiler> <stdlib-root> <out-dir>
[--max-candidates N] [--max-seconds S]` shrinks one failing seed to the
smallest case with the same failure class (`reduce.tl`). It reduces the
generation, not the text: every family draws each choice through
`gen.gen-range!`, the generator state records the draw sequence (as offsets
`v` in `lo + v`), and a `gen-replay` state takes its draws from a given
sequence, reducing each modulo the draw's span and drawing 0 once the
sequence is exhausted. No family keeps a second stream: family 6 records the
core pass's draws, then `gen-reseed!` restarts the family seed's stream for
the strategy draws, recorded after them, so a replayed family-6 case is still
the rewrite of the core case its prefix generates. Every candidate is therefore a well-formed case whose
expectation and expected error code the model recomputes. Recording never
changes a draw, so the default output of every family is unchanged.

The oracle is the one of `scripts/run-soundness-fuzz.sh`, run through stdlib
process with a 20 s timeout per run (a stopped run has status 124). The
reduced side is the valid program when it fails, else the invalid twin (a
`reject-wrong-span` twin counts as failing here). Its class is the verdict
without line numbers and observed output (`valid wrong-result:opt=2`,
`valid VALID-REJECTED:E0205`, `invalid reject-wrong-span
class=arena-escape-field`, ...); an invalid-twin class also keeps the injected
violation class. A seed that passes is refused, and a seed that classifies
differently on a second run is reported as nondeterministic.

Passes delete blocks of 8, 4, 2 and 1 draws, zero such blocks, and halve and
decrement single draws, repeated until a round keeps nothing. The search moves
to a candidate only when its consumed draw sequence is shortlex smaller and
its class is identical; a pair text already rejected is not run again. The
result is the same-class case with the fewest failing-side lines seen (on a
tie, the shortlex-smaller draws), starting from the original, so it is never
larger than the original, also when the budget stops the search. The budget
defaults to 1000 classified candidates and 1800 s; `complete=no` in
`class.txt` marks a result cut short by it. The floor is the family's
smallest program: families 0 and 4 keep at least two scenarios (about 110-130
lines).

`<out-dir>` (its parent must exist) receives `reduced.tl` (the failing
program), `twin.tl` (the other program of the pair), `original.tl`,
`choices.txt`, `class.txt` (class, verdicts, line and draw counts, expected
stdout) and `manifest.txt`, a `tests/safety/manifest.d/` row to add with the
file: `check-fail` located at the injected line for a twin, `check-ok` for a
rejected valid program, else `run-exit` 0 (`run-exit` does not compare
stdout; see `expect=` in `class.txt`). `soundness-fuzz --replay-choices
<out-dir>/choices.txt valid|invalid|expect` regenerates the case.
## Family 3: cleanup

Seeds 3000000..3999999 (`cleanup.tl`, #7860) exercise cleanup-owning
aggregates and `with` scopes across every exit edge.

- **Grammar.** Owners `Leaf` (`(:cleanup note)` id), `Mid` (`tag`, two
  `(:owned)` `Leaf`s), `Top` (`(:cleanup note)` id, `(:owned)` `Mid` and
  `Leaf`) and the enum `Slot` (`One Leaf` | `Pair Mid i64 Leaf`), bound by
  one to three bindings of a `with`. Bodies read owner fields (direct paths,
  `&` borrows, a borrowed `match`), close and reinitialize an owned field on
  one line, nest `with` up to three deep and counted loops two deep, and
  leave through fallthrough, `return`, `try` propagation, `break` and
  `continue`. An initializer may fail through `try`, only in its first
  operand (before any cleanup-owning temporary exists).
- **Model.** `note` folds each cleaned leaf id into a positional hash and a
  counter; the valid program prints `out=<results mixed with the hash>
  hits=<cleanup calls>`. An owner cleans its leaf ids in reverse flattened
  declaration order (SPEC 4.7.1: reverse field and payload order, nested
  owners first); a `with` cleans its completed bindings in reverse on every
  exit of its body, and a binding whose initializer propagated a failure is
  not cleaned and stops the later ones (SPEC 5.19). A missing, doubled or
  misordered cleanup is a wrong result. A loop body is generated once: its
  draws are taped on the first walk and replayed per model iteration.
- **Invalid twins** name the innermost `with`'s owner: moving it or an owned
  field (only at the body's end, since a later read would report E0208
  first), moving it in an arm that leaves by `return`/`try`/`break`/
  `continue`, a `with` result escaping, lambda capture, storing it in a
  tuple, an ordinary `let` that never discharges (#6947), a `let` taking the
  owner, and a use after its cleanup (E0208). All others carry E0211.
  Storing in a tuple and a `let` taking the owner report at the enclosing
  `let`, so they count as `reject-wrong-span`.
- **Bounds.** One to three scenario functions, each with two top-level item
  lists and a closing `with`; at most 24 nested items per scenario.

## Family 4: arena

Seeds `4000000..4999999` come from `arena.tl` (#7861): arena lifetimes,
rewind and escape in the currently supported subset. Each scenario nests
`with-arena` regions holding Box-backed `Cell`s, and stores borrows of them
two aggregate levels deep (`Deep` over `View`, `Pick` over a tuple over
`View`), chosen across an `if`/`match` join. A region may be a loop body left
by `break`/`continue`, or be left early by `return`. Scenarios also use a
first-class arena: `in-arena`, `arena.phase`/`rewind-safe!`, `with-escape`
and `with-scratch` clone-out, helpers that take it bare or branded, and
`destroy-safe!`.

Oracle: a canary. A value is copied out (a scalar or a clone-out result), or
kept in an outer region or an earlier phase. The region then ends or rewinds,
a new allocation with different contents reuses the memory (poisoning is on),
and the kept value is read through `canary`. A match counts 1 hit and a
mismatch 1000, so `hits` is exact. The emitted `mix` also folds bits above 20
into `out`, so a clobbered high half changes `out`.

Invalid classes: a region value leaking into an outer binding, struct field,
tuple field or enum (`arena-escape-local|field|tuple|enum`); a closure
capture (`arena-escape-closure`, `-ref-closure`); a `with-arena` result
(`arena-escape-result`, and `arena-region-return` at top level); an
`in-arena` value stored outward (`arena-escape-in-arena`); clone-out of a
reference (`arena-clone-ref`; the rule comes from
`tests/safety/adversarial_arena_escape_reference_result_reject.tl`, SPEC 5.16
does not state it yet); use after a phase rewind or after
`destroy-safe!` (E0208). Shapes of the now-fixed #8171/#8173 holes carry the
issue number in the class name (`arena-forged-8171`,
`arena-bare-return-8173`, `arena-bare-store-8173`). They are rejected today,
so they stay in the default seeds. Shapes that need #6670/#6671/#6256/#6450
semantics are never generated. `arena-escape-field`/`-tuple` (#10955) and
`arena-forged-8171` (E0221 points at the enclosing `let`) are known
`reject-wrong-span` sources.

Two compiler bugs shape what is generated:

- #11143 (soundness): an `in-arena` body ignores the binding's expected type, so
  `[t : (Box i64) (in-arena s (box 24))]` stores a 4-byte payload and reads 8.
  Box payloads allocated through `in-arena` are therefore written
  `(box (cast N : i64))`.
- #11144: in a `while` body, a lifetime-parameterized struct built from local borrows
  across an `if`/`match` join is rejected with E0205 ("does not live long
  enough"), although the same code outside a loop is accepted. A looped
  region therefore builds its views without a join.

## Family 5: concurrency

Seeds `5000000..5999999` come from `conc.tl` (#7862): non-escaping and
escaping lambdas with by-value captures of nested places, `&`/`&mut` captures
of `n0` or `n0.pt`, moved `String` captures called before the owner is
reinitialized, typed `(thread.handle i64)` spawn/join of 1-3 tasks,
`thread.spawn-i64-vec` tasks that allocate in an atomic arena, and bounded
`(sync.channel i64)`/`(sync.channel String)` rings with one sender, each
block under a plain, `if`, `match` or bounded `while` wrapper. Valid programs
are confluent by construction: task results arrive only through joins in a
fixed order, channel receives follow the one sender's FIFO order, and results
that share a channel are reduced with `+`; so any difference between the
opt-level runs is a `wrong-result`. Invalid classes: `capture-moved`,
`double-join`, `use-after-send` (E0208), `escape-ref-capture`,
`spawn-reference` (E0205), `cleanup-owner-capture` (E0211) and the spawn
crossings `spawn-default-string`, `spawn-box`, `spawn-ordinary-arena`,
`spawn-closure`, `spawn-cleanup-owner` (E0217).

Not generated: channels or closures captured by a safe spawn (E0217 by
design; cross-thread channels need the unsafe raw-snapshot transport), a
second call of a closure with a non-Copy capture (the call consumes it), and
cleanup owners captured by a valid closure (E0211). The E0217 spawn-capture
classes report `reject-wrong-span`: the diagnostic points at the enclosing
statement of the function body rather than the spawn.

## Family 6: metamorphic macro

Seed `6000000 + n` (`metamorphic.tl`) is core seed `n` re-emitted: the same
model program, expectation, violation class and code, but written through an
emission strategy drawn from the family seed's own stream, restarted after the
core draws, so the core bytes are those of seed `n`. The wrap column records
`<strategy>+<core wrap>`:

- `macro-expr`: one-line statements wrapped in an `Expr` macro and
  `take`/`peek`/`bump` operands passed through macros, each used once.
- `macro-twice`: statements and `mix` operands used several times (in both
  arms of an `if`).
- `macro-shadow`: statements and operands under macro binders named like the
  caller's `acc`, `o`, `k`, `e` and `i`; hygiene keeps the result unchanged.
- `macro-seq`: runs of scenario statements through a variadic macro.
- `macro-body`: a whole scenario body through a typed or `Expr` macro.
- `for-loop`: the core `while` loops (and the twin's loop wrapper) as `for`
  over `iterator.range` / `range-inclusive`.
- `comptime-decl`: one-line prelude declarations spliced by a `: Decls`
  macro. Scenario functions are not: an expression macro inside a
  `: Decls`-spliced function body cannot see the function's parameters
  (#11151).
- `macro-mix`: all of the above together.

The expectation of the generated form is the core one by definition, so any
failure of a family-6 seed whose core seed passes is a `metamorphic-mismatch`;
`soundness-fuzz <n> valid` and `soundness-fuzz <6000000+n> valid` print both
sources. The rewrite is line-based on the core invalid twin and sends the
injected line's output to the twin only, so the twin is still the valid
program plus one line, and a statement-level wrap of that line keeps it on
that line.

Known failure: a `use-after-closure-capture` twin under `macro-shadow` (or
`macro-mix`) is rejected with E0211 instead of E0208, because a
macro-introduced binder named like the captured local breaks the caller
lambda's capture (#10963). Such seeds (e.g. 6000014) report
`reject-wrong-reason` until #10963 is fixed.
