# TypeLisp differential fuzzer and optional rustc borrow oracle

`main.tl` is a seeded, reproducible TypeLisp program generator for compiler
differential testing. `rustc_oracle.tl` is an optional dev-only paired
ownership/borrow generator that emits matching `.tl` and `.rs` files for local
cross-checking against `rustc`.

## Differential fuzzer

Run the default 500-seed campaign via the thin POSIX wrapper:

```sh
scripts/run-diff-fuzzer.sh --seeds 500
```

Options:
- `--seeds N` (default `500`)
- `--seed-start N` (default `1`)
- `--compiler <path>` (default `target/stage0/typelisp`)
- `--jobs N` (parallel workers; auto-detected by default)
- `--verify-ir` / `--no-verify-ir` (IR verification enabled by default)
- `--out-dir <dir>` (default `target/exp/diff-fuzzer`)
- `--campaign <classic|valid|neg|all>` (default `all`): `classic` is the
  original nine-profile seed mapping (seed `N` generates exactly the program it
  generated before the negative mode existed), `valid` cycles all twelve valid
  profiles, `neg` mutates every seed, and `all` mutates every fourth seed and
  cycles the valid profiles over the rest.

Each valid seed checks:
1. `typelisp check` vs `typelisp build` accept/reject agreement.
2. `typelisp compile --verify-ir` across optimization levels 0, 1, 2 and `s` (when enabled).
3. Exact exit-code and stdout parity across `--opt-level 0`, `1`, `2` and `s`.
4. Exact `--backend-mode scalar` vs `--backend-mode avx2` parity on SPMD seeds (when the host CPU supports AVX2).
5. Active `tl_arena_poison_enable` execution without traps/crashes on arena,
   enums and generic seeds; enums and generic seeds also report the
   `profile.alloc-live` balance around a scoped arena and fail on a leak.
6. Trap seeds must trap (exit >= 128) with the runtime's `tl: ` trap line on
   stderr and the same exit status, stdout and trap message at
   every optimization level; their in-bounds near misses must run normally.

Generated profiles cover arithmetic/casts/match, nested `while`/`for` with
multi-latch `continue`/`break`, `Box`, `__tl_dyn-array`
(`array-ref`/`set!`/`array-length`/`__tl_array-push!`), structs, `&`/`&mut`
borrows, scoped `with-arena`/`with-scratch`, first-class arenas
(`arena.make`/`in-arena`/`with-escape`/`destroy-safe!` with a
`profile.alloc-live` balance folded into the result), closures (scalar,
reference and `&mut` captures, immediate invocation, struct-field function
values), nested `slice-view`/`slice-mut-view` views with explicit `(& view)`
weakening and `for [i (&mut xs)]`/`for [i (& xs)]` passes, implicit cleanups
(`with` across early-return/`if`/`match`/loop, `let` discharge, with the exact
cleanup count in the reported output), SPMD `foreach`/`spmd-reduce` kernels,
enums with owning payloads (`String`, `Box`, struct, nested boxed enum) moved
through match arms, `_` arms, early returns and struct envelopes
(`enums`), wrapping `i64`/`i32`/`u8` arithmetic followed by one division,
remainder, shift-count, array, negative-index, slice-range, slice-index,
dyn-array or array-write trap or its near miss (`traps`), and comptime-type
template functions (`[comptime T : type]`) taking, picking, borrowing (`&`,
`&mut`) and transforming `i64`, `String`, struct and `Box` arguments
(`generic`).

The generator's `--mode` selects one profile kind: `arith`, `loops`, `borrow`,
`arena`, `spmd`, `mixed`, `closures`, `views`, `cleanup`, `enums`, `traps`,
`generic`, `neg` or `neg-control`; the default `auto` picks one of the nine
classic profiles from the seed.

### Negative (mutation) mode

A negative seed takes the valid `arena` (#7861) or `closures` (#7862) program
for that seed and injects one `mut-probe` function, called from `main`, that
commits exactly one named violation:

| Kind | Variants |
|------|----------|
| `escape-return` | `return` of a fresh `String` out of the scope; by-value `ByteBuf` result of `with-arena`; reference to a scope-local struct |
| `escape-field` | `set!` of an outer struct's `String` or `Box` field |
| `escape-closure` | `set!` of an outer closure variable; closure in a struct field returned; closure handed to a callee that stores it in a global; capturing closure returned from the scope |
| `escape-callee-store` | callee stores the `String` in a global; through an `&mut` struct parameter; `Box` into a global; through a function-value parameter |
| `use-after-destroy` | `String`, `Box` and a struct borrow used after `arena.destroy-safe!` |
| `use-after-rewind` | `Box` and `String` used after `arena.rewind-safe!` |
| `mut-capture-alias` | `&mut` capture live across a read, a `&` borrow, a direct write, or a whole-array copy of the owner |
| `moved-owner-capture` | closure captures a `String`, struct or `Box` already moved into a binding, call or struct |
| `send-borrowed-arena` | channel send of an ordinary-arena value or a scope-allocated value; `destroy-safe!` after sending; thread spawn of a closure made inside the scope |

The escape kinds pick `with-scratch` or `with-arena`, and the site is placed
plain, under `if`, in a `for` loop, in a `match` arm, in an immediately invoked
lambda, under an enclosing `with-arena`, or after an early-return guard. The
manifest label names all of it, for example
`neg-escape-field.v1.loop.scratch`. `--mode neg-control` emits the same
program with the violation replaced by its valid counterpart (`seed_N.ctl.tl`
in a batch).

A mutant passes (`rejected`) when `check` and `build` both exit 1 with one of
the ownership/region diagnostic codes the manifest records for its violation
kind (escape kinds `E0205`, `mut-capture-alias` `E0207`, use-after and
moved-owner kinds `E0208`, `send-borrowed-arena` `E0205`/`E0212`/`E0217`) and
its control is accepted. An accepted mutant (`accepted-mutant`) is a soundness
finding; a crash, a non-1 exit, a `check`/`build` disagreement or a rejection
with another code (`reject-wrong-code`, such as a parse or type error) also
fails. A rejected control (`control-invalid`) means the mutation template
itself is wrong and fails its seed.

## Optional local rustc differential oracle

`rustc` is never a build dependency. When `rustc` is installed locally, run:

```sh
scripts/run-rustc-oracle.sh --seeds 100
```

If `rustc` is absent from `PATH`, the script skips cleanly with exit code 0.
When `rustc` is available, it compares `typelisp check` against
`rustc --crate-type lib` accept/reject verdicts across 8 paired ownership and
borrow categories and reports the exact agreement rate.
