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
