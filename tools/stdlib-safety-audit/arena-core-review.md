# Arena and core-macro review

The baseline is the checked import closure at `a60c95e15`. All 128 configuration
rows point to profile `linux-0`, including the 64 Windows configurations. For
each shard owner, the profile's `decl` records give the definition and checked
effect. Its `call`, `extern-link` and reachability records supply the observed
edges. An Arena extern identifies the interface in `stdlib/arena.tl`. Its ABI
symbol alone supplies no implementation proof.

| Source family | Checked declarations | Rows in this review | Remaining scope |
| --- | ---: | ---: | --- |
| Arena | 27 | 16 functions and 8 externs | Three data declarations (`Arena`, `ArenaMark`, `ArenaPhase`) remain type identities. Compiler-owned extent forms need separate checked usage roots. |
| Core macros | 16 | 16 ordinary macro declarations | All templates need expansion attribution. The graph also records a blocked call closure for `for`. |
| Runtime | 0 | 0 | Observe the executable's implicit runtime prelude, including target and build variants. |
| FFI | 0 | 0 | Add a checked root importing `stdlib.ffi` for the C-byte and C-string families and their helper declarations. |
| Profile | 0 | 0 | Add a checked root importing `stdlib.profile`, including platform clocks, allocation hooks and compile-profile state. |

For sizing the missing roots, the same source revision contains 69 distinct
runtime function names, 20 extern names and four globals. FFI has 21 function
names and one enum. Profile has 20 function names, six extern names and three
globals. These counts include ordinary helper declarations, descend through
top-level cfg and unsafe wrappers, omit test forms and merge alternative
definitions of the same kind and name. The generated owner keys, active
variants and boundary reachability for those files await observation.

## Arena (#7465)

The 24 callable rows include 16 ordinary declarations and eight unsafe public
APIs. Only `function:stdlib.arena/raw-handle` is submitted. Its body reads
the stored i64 field. The positive case observes a live branded owner's word.
The edge case observes zero through a typed default-sentinel handle. Neither
operation changes arena state. The contract ends at the returned integer.

The remaining 23 callable rows carry open obligations. In particular:

- The eight externs need target-specific calling convention and runtime behavior
  evidence. Creation also needs allocation and failure-path evidence. The
  small-reservation hook has no wrapper witness in this slice.
- The typed constructors and observers need lifetime, sentinel and state
  coverage. Equality tests exercise matching identities during nested extents.
  Distinct valid arenas and distinct marks still need direct comparison
  evidence.
- Raw interop fixtures check unsafe admission. Admission proves nothing about
  the origin or lifetime of an input word. Manual switching requires balanced
  restoration. Manual destruction and rewind require quiescence and the correct
  owner or issuing mark. Cross-function balancing work belongs to #6256 when
  an extent crosses a call boundary.
- Phase and safe invalidation fixtures exercise pre-phase survival, rejection
  of later-generation uses, and atomic join handling. Full owner/alias coverage,
  generation freshness, reclamation arithmetic and restoration across exits
  remain open. The integration suite also exercises compiler forms such as
  `in-arena` and `with-escape`. Their expansion, cleanup and restoration paths
  need checked usage roots for nested extents and exits.

The check-fail anchors identify sites inside existing safety fixtures. Their
registered diagnostic in `tests/safety/manifest.d/arena-raw-interop.manifest`
or `arena-brands-phases.manifest` establishes the intended check. For example,
the phase case expects a moved-value diagnostic and the atomic destruction case
expects the outstanding worker to be joined or released. These references
describe specific checker obligations, separate from runtime behavior.

## Core macros and absent runtime owners (#7464)

The 16 ordinary macro rows remain blocked. The source contracts cover boolean
short-circuiting, conditional branches, compound-place evaluation, iteration,
field projection, box access and clone-out. The six bootstrap bridge names
also have source owners. Their expansion or admission cannot be classified
from spelling alone. The fixture assertions for predicate counts, empty
sources, compound indices and range shadowing exercise particular expansions.
For a semantic proof, the observer must join each exercised expansion to its
template, generated operations and target configuration. The generated vector
specializations in this profile belong to the vector generator.

All runtime, FFI and profile declarations still need their own roots, including
ordinary declarations that call unsafe functions transitively. After adding
the roots, review the emitted owner, effect and available configuration before
writing a shard. For FFI, inspect the present unsafe declarations and the open
#7647 against the emitted effects. For profile, check both compile-profile
settings and each platform implementation. The source census and Arena extern
links leave those obligations open.

To integrate the shards after the generator lands, run
`scripts/verify-stdlib-proof-ledger.sh --refresh-gaps`, then `--regenerate`
and `--verify` on the integration revision. Review the generated diff against
the new closure before committing the shared ledger and issue snapshot.
