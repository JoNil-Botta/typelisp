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

## Running

```sh
scripts/run-soundness-fuzz.sh --cases 500 --seed-start 1 --jobs 4 \
    --compiler target/stage0/typelisp --out-dir target/exp/soundness-fuzz
scripts/run-soundness-fuzz.sh --replay 42   # one seed, keeps its work files
```

`--compiler` defaults to `$TYPELISP_BIN`, then `target/stage0/typelisp`.
`--jobs` is capped at 4. The generator can also print one program:
`soundness-fuzz <seed> valid|invalid|expect`.

## Oracles

- Invalid twin: `check` exits 1, never a crash, and `build` agrees. The
  twin differs from the valid program by exactly one injected line, and the
  first diagnostic must carry the class's expected code (manifest column 4);
  a different code is a `reject-wrong-reason` failure. A right code whose
  primary span is not the injected line is the non-fatal
  `reject-wrong-span`, counted and listed in the summary (known source:
  #10955). An accepted violation is a soundness finding.
- Valid program: `check` accepts, `compile --verify-ir` is clean at opt 0
  and 2, and the program built at `--opt-level 0/1/2/s` exits 0 with the
  model's exact stdout while arena poisoning is enabled.

Failing seeds are copied to `<out-dir>/failures/seed_<n>/`. The run also
fails when the number of result rows differs from `--cases`. The
`soundness-fuzz-smoke` CI gate runs a fixed, known-clean seed range.

Not generated: let-bound `&mut` of a whole register-resident local (rejected
by design, SPEC 3.10) and by-value `Box` closure captures (check accepts but
lowering rejects them).
The use-after-closure-capture class never uses the `while` wrapper: a closure
captures its whole root by value, so a capture inside a loop is a second
(loop-carried move, E0211) violation.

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
reference (`arena-clone-ref`); use after a phase rewind or after
`destroy-safe!` (E0208). Shapes of the now-fixed #8171/#8173 holes carry the
issue number in the class name (`arena-forged-8171`,
`arena-bare-return-8173`, `arena-bare-store-8173`). They are rejected today,
so they stay in the default seeds. Shapes that need #6670/#6671/#6256/#6450
semantics are never generated. `arena-escape-field`/`-tuple` (#10955) and
`arena-forged-8171` (E0221 points at the enclosing `let`) are known
`reject-wrong-span` sources.

Two compiler bugs shape what is generated:

- An `in-arena` body ignores the binding's expected type, so
  `[t : (Box i64) (in-arena s (box 24))]` stores a 4-byte payload and reads 8.
  Box payloads allocated through `in-arena` are therefore written
  `(box (cast N : i64))`.
- In a `while` body, a lifetime-parameterized struct built from local borrows
  across an `if`/`match` join is rejected with E0205 ("does not live long
  enough"), although the same code outside a loop is accepted. A looped
  region therefore builds its views without a join.
