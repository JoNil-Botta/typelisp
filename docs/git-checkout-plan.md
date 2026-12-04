# Native Git checkout preflight

Resolve the revision with `git_object_core.git-object-resolve-verified-commit`.
It verifies the selected commit and decodes its root from those same bytes.
Pass the returned `GitVerifiedCommit` to `git_checkout_plan_core.build-plan`
with `v1-limits` or caller-tightened limits. The planner's entry point binds
the commit and root through that value.

Pass a lookup and the digest for the commit's object format as direct
arguments. Lookup takes canonical lowercase hex and a byte ceiling. It checks the ceiling
before allocating a record and returns `OverLimit` for larger objects. Each
successful response carries a typed Git object and its declared decoded length.
The planner checks kind, format, ID, length and the Git preimage digest. A
logical lookup is charged even when the source provides cached data. The digest
adapter is responsible for selecting the correct hash and returning its raw
bytes. Adapters keep their object data stable for the duration of a call.
Lookup and digest can allocate their outputs in the active traversal scope.
Any adapter state that survives the call must live in source-owned storage.
The planner calls both inside its scratch scopes, so the checker rejects a
call that passes one that stores an allocation where it would outlive an
arena scope, such as a global.

## Reading a plan

- `plan-commit` and `plan-root` borrow the bound identities, including the
  object format. `plan-domain` and `plan-schema` identify the inventory
  grammar. `plan-limits` and `plan-usage` expose the applied limits and totals.
- `entry` borrows a row at its stable zero-based preorder index. The index must
  be below `plan-usage.entries`. `entry-parent` returns the typed `Root`
  sentinel or `Directory index` for an earlier directory. The staging root is
  represented by the header.
- `entry-component` borrows the exact admitted name. Materializers address
  children using this component and the parent index. `entry-path` borrows
  the slash-framed inventory path for inventory and diagnostics.
- `entry-kind`, `entry-depth` and `entry-id` describe each row.
  `entry-subtree-end` is the exclusive end index of a directory's subtree.
  Empty directories have an end index one greater than their own index. Files
  carry `-1` for the end index and have their verified length in
  `entry-blob-length`. Root children are at depth one.
- `inventory-bytes` borrows the canonical v1 byte stream. Lowering a limit
  while still accepting the commit yields the same stream. The common codec
  emits the preflighted stream after the planner accounts for its exact size.
- `verify-planned-blob` checks a fresh lookup of a file's object, made with
  the planned ID and length as the ceiling. It checks the planned ID, kind,
  length and digest before returning bytes. Use this inside the
  materializer's per-file write scope.

The traversal expands a shared tree at each path and rejects an ID repeated
among the active ancestors. Names go through portable component admission and
the parent-scoped collision index. An error returns the logical entry index
(`-1` for the root), depth and at most 16 bytes each of escaped object and
component context. Admission and collision failures carry their originating
classes. Plans retain only metadata and serialized inventory bytes. Traversal
frames reclaim decoded trees and blob verification temporaries, and the
transaction arena reclaims the rows and collision index used during planning.

## Limits and work

`v1-limits` caps depth at 128, expanded entries at 100,000, and dereferences
at 100,001 including the root. Tree payloads total at most 64 MiB. File
payloads are capped at 256 MiB each and 2 GiB per logical checkout. Portable
components have caps of 255 UTF-8 bytes, 255 UTF-16 units and 16,384 key bytes.
The path cap is 4,096 bytes. Aggregate path and component bytes are capped
at 64 MiB, collision key bytes at 128 MiB, and frozen allocation at 256 MiB.
Frozen allocation counts aligned row, identity, path, component and inventory
storage. Each row owns its exact component spelling and full path. The path
and component budget charges both logical lengths.

Each expansion and repeated blob reference consumes its full logical share of
the corresponding byte budgets. The working collision index has an independent
fixed 768 MiB arena allocation ceiling for geometric growth. Lookup callbacks
receive the remaining byte ceiling for the referenced object. For a tree this
includes the byte limit imposed by remaining work.

The work ceiling is 512,000,000 units. The fixed schedule reserves work before
each respective stage.

| Operation | Units |
| --- | ---: |
| Logical object dereference | 1 |
| Decoded tree payload | 16 per byte for framing, order checks and identity verification |
| Active ancestor comparisons | Object ID width per ancestor |
| Expanded entry | 1 |
| Original component inspection | 4 per byte, plus collision accounting |
| Path construction, staging and copying | 4 per byte |
| Collision probing and storage | The index's fixed input, transition and growth charges |
| Inventory emission | 1 per header and record byte |

The collision charge includes both original and key input bytes and bounds
its radix comparisons and transitions. Blob verification is bounded by the
separate per-object and aggregate blob budgets. `plan-usage` reports the
charged work, retained names, transient collision allocations and wire size.
