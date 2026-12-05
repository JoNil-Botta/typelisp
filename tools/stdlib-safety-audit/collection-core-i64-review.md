# Collection proof review at `a60c95e15`

Of the nine modules in #7466, this import closure observes source declarations
from `stdlib.vector` and `stdlib.eq`. The two shards cover all 32 observed
owners from those modules, including generated items. Only the core/i64 length
and capacity observers have submitted contracts. The other 30 owners carry
open obligations. The issue remains open. [Issue scope and acceptance](https://github.com/JoNil-Botta/typelisp/issues/7466)

## Scope by module

| Module | Expected source declarations | Observed source | Observed generated | Reviewed owners | Outstanding coverage |
| --- | ---: | ---: | ---: | ---: | --- |
| vector | 2 | 2 | 16 | 18 | Full capability, other element and cleanup specializations |
| eq | 14 | 14 | 0 | 14 | Equality adapter modules, derived owner hooks and attributed helper expansions |
| byte_buf | 55 | 0 | 0 | 0 | Allocation, copies, shared/exclusive views and derived clone |
| byte_buf_core | 22 | 0 | 0 | 0 | Public storage representation, live extent and indexing |
| string | 49 | 0 | 0 | 0 | Borrowed text, materialization, raw copies and configuration-specific implementations |
| text_buf | 8 | 0 | 0 | 0 | Facade, writer capability and declarations emitted by the owned family |
| text_buf_family | 6 | 0 | 0 | 0 | Owned store, growth, cleanup and generated builders |
| hashmap | 4 | 0 | 0 | 0 | Generated maps, probing, rehash, key/value borrows and exclusive entries |
| hash | 25 | 0 | 0 | 0 | Key hashing, owner hooks and generated adapters |

The source denominator counts distinct (declaration kind, name) pairs in
top-level source at the producer revision. It descends through `unsafe`,
`begin` and production `cfg` forms, excludes test forms and `cfg test`, and
counts alternative definitions once. It includes types and callable helpers.
Macro invocations and declarations inside quoted templates have no entry in
this denominator. Their materializations must be counted from the compiler.
The producer enumerates 124 source files and checks 198 declarations in its
root closure. All 128 configurations share profile `linux-0`.

### Generated identities

For `(vector.vector i64 core)` the Copy-element core branch contributes one
struct, 13 functions (including `get` and the storage helpers), and the two
place macros. All 16 expected items have a checked `decl` and a proof row.
Their generator is `stdlib.vector/vector` and their common specialization key
is `stdlib.vector:stdlib.vector/vector(type_i64;syntax:sym:string_4_99_111_114_101)`.
The item column identifies each member. The struct's span is 0:0. The keys
use declaration kind and qualified name across import aliases and targets.
The generator macro and its bounds-trap extern are distinct source owners.
The checked effect of the extern is ordinary and its link name is
`tl_oob_abort`. Its target-specific nonreturning ABI remains blocked.

The `call`, `operation` and `reaches-operation` records in the profile join
directly on those owner IDs. For example, `push-ref!` reaches `grow`, which
calls `allocate-slots` and the recursive unsafe `copy-range!`. Their direct
observations include `surface:__tl_make-array`, `surface:ptr-read` and
`surface:ptr-offset`. The push wrapper itself observes `surface:ptr-write!`.
The shared view calls `slots` and `len` and observes `surface:slice-view`;
the exclusive view observes `surface:slice-mut-view`. Primitive classification
awaits the authority join. A type identity or compiler-listed macro alone
supplies no witness of an expanded runtime path. The source vector macro has
six observed calls into the comptime module, namely `expr-list-cons`, `expr-list-nth`,
`expr-string`, `expr-string-value`, `expr-var` and `type-expr`. These support
syntax construction and remain separate owners outside the nine-module census.

## Contracts and evidence

The shards have 31 safe-wrapper rows (including the aggregate invariant and
macro contracts) and one unsafe-public-api row for `copy-range!`. The 75
owner/risk records cover memory validity (19), lifetime and ownership (19),
resource state (16), aliasing (13), untrusted input (7), and ABI (1). A dash
in an evidence column leaves that witness open.

- `len` reads one signed field. Its contract promises the stored value.
  `capacity` reads the typed backing extent. The fixture checks empty length,
  nonempty length, and capacity with spare backing and at saturation.
- The compact-vector fixture also checks the zero-request clamp, empty
  shared and exclusive slices, fallback at negative and one-past-live indices,
  set inside and outside the prefix, growth at capacity, and direct growth
  with an exclusive borrow. After growth it observes the backing extent and
  the live slice length separately. A write through the mutable slice is
  observable on the owner after the view's last use. The indexed-place tests
  record evaluation counts and operand order for both mutation macros.
- #10631 added checked doubling before allocation in `grow`. In
  `push-ref!`, an in-bounds index leaves room to advance the length and the
  full-vector branch calls that checked growth path. The unit-element trap
  fixture exercises the same generated core branch without a large
  allocation. The i64 rows stay blocked under #7466 for the typed slot-byte
  bound and the live-prefix requirements of direct `grow` calls. Raw-copy
  callers must establish the live aligned source range, writable destination
  extent, disjoint access and lifetime through the last read. A small
  successful copy through growth gives partial evidence. The adversarial
  raw-copy witness is open. [Overflow fixture](../../tests/safety/vector_growth_overflow_trap.tl) · [Collection proof obligations](https://github.com/JoNil-Botta/typelisp/issues/7466)
- The public `Vec` representation and backing accessor need a provenance and
  aliasing argument for ordinary callers. Valid uses establish the observed
  values. They leave outstanding the borrow conflict and invalidation cases
  across backing replacement, allocation failure, and independent validation
  at public helper boundaries. Cleanup bitmaps, abandoned consuming iteration,
  disjoint splits and sort scratch need their own checked specializations.
- The 14 equality owners are source macros. The existing aggregate and opaque
  owner fixtures exercise comparison of struct fields, enum tags and payloads,
  tuples, fixed arrays, counted operands and owner hooks. The check-fail
  fixtures cover unsupported types, collisions, owner scope and hook
  signatures. Ten equality macro owners have `blocked-call-closure` in the
  profile. All 14 await checked expansion attribution and evidence for
  ordinary direct invocations of their helpers. The core vector does not
  instantiate full-mode equality operations.

## Verification and integration

In an isolated producer tree, overlay these two row shards, their evidence
shards, the integration fixture and its manifest. Run
`scripts/verify-stdlib-proof-ledger.sh --refresh-gaps`, then `--regenerate`
and `--verify`. The producer must resolve every selected test line and join
each owner to a checked effect. Repeating the check on a renamed length
owner must reject the unknown proof owner. Changing an assertion selector
must reject the unresolved evidence line. Refresh the shared gap list and
generated ledger on the integration revision.

The producer matrix typechecks Linux and Windows profiles. The compact fixture
runs natively on Linux and typechecks for Windows. Full generated/native-TLCI
parity, native Windows execution, family-wide allocation/copy/lookup/iteration
measurements, full tests and bootstrap remain part of #7466 acceptance.

For the focused Linux integration run, set `TYPELISP_BIN` to the producer's
stage0, set `TYPELISP_INTEGRATION_LOCAL_CHANGED_FILES` to the three paths
below (space-separated), and run `scripts/verify-integration.sh --shard default`.
All three cases returned their manifest result of 42.

- `tests/integration/collection_core_i64_contract.tl`
- `tests/integration/stdlib_eq_aggregate.tl`
- `tests/integration/owner_eq_hash_opaque.tl`

Stage0 also ran all three inline cases in
`tests/inline/vector_core_capabilities.tl`. Those cases supply supplementary
coverage because the producer's inline evidence IDs resolve under `stdlib/`.
Each of the seven cited check-fail fixtures produced its registered diagnostic.
The new fixture passed `fmt --check`. The first unmodified `--verify` took
94.95 seconds and peaked at 1,168,932,864 bytes under a 2 GiB cap. This
measurement includes building the verifier tools.
