# Soundness generator design

This document describes the generator in this directory: its case identity,
how a case is produced and bounded, and how each case's expected outcome is
derived. The rules come from SPEC 3.10 (references and borrows) and 4.7.2
(moves, joins and loops), never from running the compiler under test. A case
the compiler disagrees with is a failure of the generator, the model or the
compiler. It is never skipped.

## Case identity

A case is named by one non-negative seed: `seed = family * 1000000 + index`
(`gen.family-span`). `main.tl` dispatches `generate-case` on
`family = seed / 1000000` and rejects seeds of families it does not know. The
family number versions the grammar. A family's seeds keep producing the same
bytes once a sweep or CI gate relies on them: a grammar change that would move
existing seeds goes into a new family number. Family 0 (`main.tl`) is pinned
by the `soundness-fuzz-smoke` gate.

A case is three outputs of one generation pass: the valid program, the invalid
twin, and a manifest row `seed class wrap code expect`. `class`, `wrap` and
`code` are single tokens. `expect` is exactly `out=<int> hits=<int>`.

## Deterministic generation order

`gen.gen-init` scrambles the seed into the state of the stdlib linear
generator. Every choice is then one `gen-range!` draw, taken in source order
as the program text is emitted front to back. There is no hash-map iteration,
clock, environment input or retry that depends on the compiler, so a seed
always produces the same bytes on Linux and Windows. `soundness-fuzz <seed>
valid|invalid|expect` replays one case. `--batch` writes a range of cases.

## Typed grammar (families 1 and 2)

Every generated function `sc<j> [k : i64] : i64` declares the same typed
places:

```
[o : Out (Out 1 (In 2 (box v0)) (tuple 4 (box v1)))]   ; struct, nested struct, tuple
[b : (Box i64) (box v2)]                               ; register-resident Box local
[t : (Tuple (Box i64) In) (tuple (box v3) (In 3 (box v4)))]
[e : Slot (Full (box v5) n)]                           ; enum with a Box payload
[acc : i64 0]
```

There are ten places: five `Box i64` leaves (`o.a.bx`, `(tuple-ref o.tp 1)`,
`b`, `(tuple-ref t 0)`, `(tuple-ref t 1).bx`) and five composites (`o.a`,
`o`, `(tuple-ref t 1)`, `t`, `e`). Each place has a leaf mask over ten leaves:
the five boxes, the enum payload, and the Copy fields `o.a.tag`, `o.id`,
`(tuple-ref o.tp 0)` and `(tuple-ref t 1).tag`. Two places overlap exactly
when their masks intersect, which is the SPEC 3.10 prefix/extension relation
on this tree.

Statements:

- place operation on place `p`: read through `(& p)` or call-site auto-borrow,
  move (`take`/`take-in`/...), reinitialize (`set!` with a constructor),
  `replace!`, take-then-reinit, `(bump (&mut p) d)`, a two-phase
  `(bump (&mut p) (peek (& p)))`, and a by-value `match` that moves one field;
- `if`/`match` join over `k`, where at most one arm ends in `return`;
- `while` loop (`(while (< i N) ...)` or `(while true ... (when (> i N)
  (break)))`) whose body holds place operations and guarded arms
  `(when (= i C) ops... (break|continue|return))`;
- family 2 only: borrow constructs, holders and the two-phase and escape
  lines (see below).

Arms of `if` and `match` hold statements again, up to the depth bound. A loop
body never holds a loop or a join (only guarded arms and, in family 2,
borrows), so the loop counter `i` is never shadowed.

## Place and move-state rules (model)

Each leaf carries a static state (initialized, moved, maybe-moved) and a
run-time value. An operation is emitted only when the static state admits it:

- Reads, moves, `replace!` and `&mut` require every leaf of the place
  initialized. Reinitializing assigns a whole place in any state.
- A move marks the place's leaves moved. A by-value `match` moves only the
  leaf its pattern binds (SPEC 4.7.2 match scrutinees), and the enum match
  leaves the payload maybe-moved. Moving a composite also moves its Copy
  fields, so reinitializing `o.a.bx` after moving `o` does not make `o.a`
  usable again.
- Join: an arm of type `never` (it ends in `return`, `break` or `continue`)
  does not reach the join (SPEC 4.7.2, #7854). The arms that complete
  normally join leafwise: equal states stay, different states become
  maybe-moved.
- Loops: a move that reaches the backedge is rejected (SPEC 4.7.2). The body
  and continue arms therefore use only state-preserving operations
  (take-then-reinit, `replace!`, reinitializing an initialized place). Break
  and return arms may move anything. The post-loop state joins the entry state
  (zero trips and normal exit) with every break arm. Return arms reach
  nothing.
- Borrows (family 2): a live shared borrow of a place denies moving or
  writing every overlapping place. A live mutable borrow denies every direct
  access to them. Disjoint siblings stay free. SPEC 3.10 (non-lexical
  lifetimes) keeps a borrow live until the last use of a reference carrying
  it: a later use on *some* path from a point keeps it live there. Valid
  programs respect this rule: they never access a place against a borrow
  that a later use on any path may still need. The invalid twin is stricter.
  It inserts a borrow conflict only at points where a use of the borrow
  follows on *every* path, so the conflict is certain whatever the checker's
  path precision. The one documented exception is the backedge (class 12,
  `backedge-write-while-borrowed`): a write at the end of a loop body whose
  borrow is used again at the start of the body. The use follows only on the
  backedge path, not on the loop exit, which is enough under the some-path
  rule.

## Expectations

The valid program's expectation is computed by running the model on the same
operation sequence, with `k` known per function: the taken arm of each join
updates the run-time values, loop bodies are journaled once and replayed per
executed iteration, and `return` arms record the function result. The program
prints `out=` (the `mix` of the function results) and `hits=` (the sum of the
`hits` increments of the executed return arms).

The invalid twin is the valid program plus exactly one line inserted at a
statement boundary. Each case draws a countdown and a target class. At every
boundary after the countdown, the model collects the violations it can prove
there, and the first boundary that proves the target class receives the line.
After 25 more boundaries any proven class is accepted. At the last boundary
of the last function, one is forced. The class fixes the expected code:

| Code  | Classes |
| ----- | ------- |
| E0208 | use-after-move, use-after-join, use-after-break, use-after-match-move, partial-move-whole-use, use-in-diverging-arm |
| E0211 | move-in-loop (end of a loop body), move-before-continue |
| E0207 | move-while-borrowed, write-while-borrowed, mut-borrow-while-shared, read-while-mut-borrowed, backedge-write-while-borrowed, mut-borrow-alias, twophase-conflict |
| E0205 | ref-outlives-scope, view-outlives-referent |

Only the inserted line may be wrong, and it must be the first error. So a
backedge move is offered only for a place the loop body has not touched yet.
An earlier use in the body would otherwise be reported first as a use of a
value moved on the previous iteration. A borrow conflict inside a loop is a
write or `&mut`, never a move, because a move there would also be a backedge
move.

## Bounds

| Bound | Families 1 / 2 |
| ----- | -------------- |
| functions per case | 2-4 |
| top-level statements per function | 3-7 / 3-6 |
| join nesting depth | 2 (`max-depth`) |
| statements per normal / diverging arm | 0-2 / 1-2 |
| loop trip count `N` | 0-5; guards `C` in 1-5 |
| loop body items | 1-4; guarded arm 1-3 operations |
| loop nesting | none (a loop body holds no loop) |
| loop journal | 64 entries; items stop at 48 (40 for borrow items) |
| borrow nesting (family 2) | 2; borrow body 1-4 items, borrowed-match arm 0-3 |
| values | initial 1-49, constants below 40; `mix` keeps `out` below 2^20; doubling only outside loops |
| output | one line `out=<int> hits=<int>` |

## Family 1: nested places and control flow (`place_cf.tl`, #7781)

Seeds 1000000 and up. The grammar and model above, without borrows. Each
case's invalid twin is a use after a move, a join, a break path, a by-value
match or a move in a diverging arm, a whole use after a partial move, or a
move that reaches a backedge (loop end or continue arm). Valid cases cover the
matching accepted shapes: a use after a join whose moving arm diverges, a
reinitialization in the only normal arm, a move in a break or return arm
followed by a use later in the body, and take-then-reinit across iterations.

## Family 2: borrows crossing moves and control flow (`borrow.tl`, #7859)

Seeds 2000000 and up. Family 1's statements inside borrow constructs:

- `(let [rN (& p)] body... use)` and `(let [rN (&mut p)] ...)` on a projected
  place. Reads go through `(& T)` formals (explicit or a shared reborrow of a
  `&mut`). Writes go through `(bump (&mut (deref rN)) d)`, `(set! (deref rN)
  ...)` and `(set! rN.bx ...)`. A final `(bump rN d)` hands the `&mut` to the
  callee at its last use.
- `(let [rN (if (< k C) (& p1) (& p2))] ...)`: both places stay borrowed.
- a borrow held across a loop and not used after it. The body starts with a
  use and reaches the backedge, so it is live there. Break and return arms are
  not live, so they may move the borrowed place.
- `(match (& p) ...)` on `t`, `o.a`, `(tuple-ref t 1)` and `e`. The bindings
  are shared references, used at the end of the arm.
- loops whose iterations each create their own borrow.
- holders: `(let [rN (& leaf)] ...)` or a lifetime-parameterized struct
  `(defstruct ViewB (:lifetimes a) (r (& a (Box i64))))` built as
  `(let [vN (ViewB (& leaf))] ...)` from a borrow of a Box leaf (`o.a.bx`,
  `(tuple-ref t 1).bx`, ...). The body reads through `rN` / `vN.r` and the
  holder is read at its end, with values from the model. Outside loops a
  `(when (< k C) (set! rN (& leaf2)))` (or `vN.r`) may first move it to the
  other Box leaf of the same root. Later reads see the leaf of the taken
  path, and both leaves stay borrowed to the end. Before that join the first
  leaf is not borrowed on every path, so no conflict with it is inserted
  there. Reassignment stays within one root: the checker types a reference
  binding with its referent's root, so a borrow of another root is a type
  error even though both outlive the holder. A reassigned `rN` is read only
  through `(peek rN)`: a `deref` of it is the checker's unsupported
  joined-loan construct (E0211, docs/ownership-ir.md). A holder is never
  reassigned inside a loop body: a struct built from borrows chosen across a
  join inside `while` is falsely rejected (#11144).
Body statements cross the borrow with sibling and prefix partial moves, joins,
diverging arms and loops. The invalid twin inserts a conflicting move, write,
`&mut` or read where the borrow is live (including a write at the end of a
loop body that the borrow reaches through the backedge), or a use of a moved
place inside a borrow construct. Three more classes are single lines that fit
almost any boundary, so the any-class fallback takes them only when nothing
else is proven there:

- `twophase-conflict` (E0207, SPEC 3.10 two-phase mutable call borrows): the
  invalid twin of `(bump (&mut p) (peek (& p)))`. Its later argument moves
  `p` or a prefix (never in a loop, where the move would also reach the
  backedge), writes `p` or a prefix with `(begin (set! q ...) 1)`, or takes
  a second `(bump2 (&mut p) 1)`. `p` and the prefix are initialized and not
  borrowed.
- `ref-outlives-scope` and `view-outlives-referent` (E0205, SPEC 3.10
  "Storage outlives its borrows"): a reference to an inner-scope local
  `(let [xq ...] (& xq))`, or a `ViewB` built from one, assigned to the
  enclosing holder (`(set! rN ...)`, `(set! vN.r ...)`, `(set! vN ...)`)
  whose last use follows, which crosses the holder body's joins, loop exits
  and backedges; outside holders, the same value chosen through an `if` join
  against a borrow of a readable Box leaf, bound and read. A plain
  `(set! rN (& xq))` is not used: it fails the assignment's lifetime
  coercion first (E0210, SPEC 3.10.3).
