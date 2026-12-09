# Standard library family evidence

Source revision `6557f479dbd0530dc2b26047009a67fc22589780`. The expanded import roots and baseline contracts come from `d6ca29494c1bb215c51af206c93f4a1def7ed4be`. Counts below use distinct checked owner IDs across targets and production configurations. A blocked contract counts as reviewed but still has outstanding obligations.

## Original import closure

| Module | Original owners | Submitted after join | Blocked | Unreviewed |
|---|---:|---:|---:|---:|
| arena | 27 | 6 | 21 | 0 |
| clone | 11 | 0 | 0 | 11 |
| comptime | 111 | 0 | 0 | 111 |
| core_macros | 16 | 0 | 16 | 0 |
| eq | 14 | 0 | 14 | 0 |
| main | 1 | 0 | 0 | 1 |
| vector | 18 | 2 | 16 | 0 |

The main entry is the audit root. The comptime module contributes 91 functions and 20 type declarations. The eleven clone macros enter through the import closure. None of these becomes a reviewed collection or Arena contract simply by appearing in that graph.

### The 67 unresolved call sites

Each entry gives the source call-head line and column and the spelling at that position on this base. The generated place macros point into the generator in `stdlib/vector.tl`. Each spelling joins exactly one numeric CTFE registration in `src/compiler_builtin_ids.tl` and the matching `surface:` policy row. All 19 owners remain unresolved in the original ledger.

| Macro owner | Call heads |
|---|---|
| `clone/clone-borrowed-value` | `685:14 array-dynamic?`, `737:16 type-cleanup-owning?`, `768:16 type-key` |
| `clone/clone-nominal-value` | `355:22 type-cleanup-owning?`, `360:26 type-key`, `364:35 type-nominal-module`, `365:33 type-nominal-name`, `489:30 type-key`, `498:29 type-kind`, `511:22 type-key` |
| `clone/clone-tuple` | `88:22 tuple-element-count` |
| `clone/clone-value` | `536:21 type-kind`, `539:12 type-kind`, `568:25 type-kind` |
| `clone/gen-clone` | `948:16 type-nominal-name`, `956:10 type-cleanup-owning?`, `960:12 type-key` |
| `core_macros/for` | `701:32 type-key`, `711:32 type-key`, `716:28 enum-variant-payload-count`, `737:38 type-kind`, `741:40 array-element-type`, `742:40 type-cleanup-owning?`, `852:28 enum-variant-name`, `1248:32 type-cleanup-owning?`, `1253:34 type-cleanup-function` |
| `eq/enum-eq-dispatch` | `220:30 enum-variant-count` |
| `eq/enum-eq-payloads` | `176:34 enum-variant-payload-count` |
| `eq/eq` | `526:13 type-kind`, `528:14 array-dynamic?`, `530:62 type-key`, `533:13 type-kind` |
| `eq/eq-ref` | `34:11 type-kind` |
| `eq/eq-value` | `41:11 type-kind` |
| `eq/gen` | `475:16 type-nominal-name` |
| `eq/inline-eq` | `128:11 type-kind`, `151:12 array-dynamic?`, `153:60 type-key`, `165:58 type-key` |
| `eq/owner-hook-name` | `373:25 function-param-count`, `378:23 type-kind`, `378:34 function-return-type`, `384:23 type-kind`, `384:34 function-param-type`, `390:14 type-key`, `392:18 function-param-type`, `399:14 type-kind`, `399:25 function-param-type`, `406:14 type-key`, `408:18 function-param-type`, `420:51 type-key` |
| `eq/struct-eq-fields` | `55:22 struct-field-count`, `72:18 type-key` |
| `eq/tuple-eq-elements` | `89:22 tuple-element-count` |
| `vector.generated.core.i64/push!` | `981:16 expr-mut-call1`, `981:32 expr-var` |
| `vector.generated.core.i64/set!` | `979:16 expr-mut-call2`, `979:32 expr-var` |
| `vector/vector` | `214:18 type-cleanup-owning?`, `217:33 type-nominal-module`, `218:31 type-nominal-name`, `242:26 array-dynamic?`, `260:50 tuple-element-type`, `273:50 struct-field-type`, `292:36 enum-variant-payload-type`, `971:15 comptime-error`, `982:13 comptime-error` |

The runtime call observer consults `tc-call-builtin-name` and the checked function table. The CTFE evaluator separately unwraps macro hygiene records and normalizes helper IDs in `ctfe-eval-call` in `src/compiler_ctfe.tl`. Its branches for expression construction, reflection and comptime errors can evaluate these spellings. In particular `expr-var` and the place-call constructors also have stdlib declarations. A sound observer needs to retain the selected evaluator or native-template dispatch and the generated owner at expansion. A source-column join does not establish shadowing, selected implementation or emitted runtime effects. All 67 sites and their transitive gaps stay visible.

## Expanded families

| Issue | Checked owners | Submitted | Blocked | Unreviewed |
|---|---:|---:|---:|---:|
| #7464 | 172 | 7 | 165 | 0 |
| #7465 | 27 | 6 | 21 | 0 |
| #7466 | 537 | 7 | 500 | 30 |
| #7467 | 394 | 7 | 198 | 189 |
| #7468 | 1016 | 1 | 255 | 760 |
| #7470 | 265 | 4 | 261 | 0 |

Counts use checked module namespaces, including generated descendants. The collection denominator includes string_utf8 and text_buf_borrowed. The I/O row covers the nine modules named in #7468. The concurrency row includes atomic and concurrency_registry. Adjacent transport, filesystem facade and Windows-specific helpers still require their own reachable-boundary audit. A checked type or pure helper may have no path to unsafe substrate. These counts do not measure unchecked specializations.

Across these roots the replay observes 3,738 owners, 408 distinct unresolved call-site keys in 237 owners, and 792 owners with at least one blocked call closure. The independent family join gives 32 submitted, 1,507 blocked and 2,199 unreviewed owners. The original 198 break down into eight submitted, 67 blocked and 123 unreviewed. Adding review records does not resolve a single call edge.

| Issue | Reviewed owner/risk pairs | Missing positive | Missing adversarial | Owners with blocked call closure | Unreviewed owners with witnessed boundary path |
|---|---:|---:|---:|---:|---:|
| #7464 | 443 | 327 | 402 | 42 | 0 |
| #7465 | 70 | 39 | 50 | 0 | 0 |
| #7466 | 1,429 | 1,293 | 1,353 | 114 | 6 |
| #7467 | 540 | 376 | 490 | 150 | 47 |
| #7468 | 715 | 511 | 633 | 252 | 307 |
| #7470 | 866 | 804 | 850 | 14 | 0 |

For the last column, start within each profile at owners of unsafe declarations, foreign links and direct operations classified unsafe by the checked surface policy. Follow resolved caller edges backward before taking the union across profiles. An unresolved edge can conceal further paths. Among the five additional IP/HTTP codec namespaces in the archived #7467 handoff, 63 unreviewed owners have witnessed boundary paths. In fs_rooted, fs_rooted_windows and io_caller_result combined, 16 additional unreviewed owners have such paths. [Codec scope](codec-caller-result-review.md) · [I/O scope](io-fs-env-os-coverage.md)

## What the submitted contracts establish

- **FFI.** The two exposed byte readers consist of one signed byte-pointer displacement and one read. The writer displaces, narrows the signed value to u8 and writes once. Each declaration is unsafe. The caller supplies live storage and provenance, must keep the displacement representable and within the allocation, and must exclude conflicting access. Each function returns a scalar or unit and stores no pointer. The fixture allocates three initialized bytes, reads in both directions from the middle byte and writes 511 to the middle. It checks the resulting 255 and both adjacent sentinels. Three separate compile checks use pointers to valid storage and require the unsafe-call diagnostic. These diagnostics witness the effect boundary. Runtime alias and lifetime validity remain caller obligations. [Bodies](../../stdlib/ffi.tl) · [Byte-access fixture](../../tests/integration/ffi_byte_observers.tl) · [Effect controls](../../tests/safety/manifest.d/ffi-byte-observer-effects.manifest)
- **Arena.** The two unsafe raw constructors wrap a single word. The mark projection returns that word. Arena equality calls the two handle projections, and mark equality calls the two mark projections. None of those five bodies dereferences a handle, creates a brand or changes the active arena. The runtime case checks a live owner and view, a distinct owner, the inactive sentinel, a same-mark round trip, and distinct positions separated by an actual allocation. The raw construction compile controls distinguish the unsafe interop boundary from the typed projections. The three data declarations also have representation rows. Their wider ownership and invalidation contracts remain blocked. [Arena declarations](../../stdlib/arena.tl) · [Identity fixture](../../tests/integration/arena_identity_observers.tl) · [Rows](rows.d/arena.tsv)
- **Collections.** The two newly joined buffer length observers project the signed logical length through a shared borrow. Neither reads backing storage. The new independent fixture exercises empty and nonempty buffers, exclusive updates, finish-then-grow ownership, and a collision lookup after tombstone creation and reuse. The archived non-JSON variant contributes 472 rows with 272 generated identity pins. The nine named modules, their two buffer/string helpers and 30 JSON vector owners comprise 537 owners on this base. [Fixture](../../tests/integration/collection_storage_contract.tl) · [Generated identities](identities.d/collection-expanded-hashmap.tsv)
- **Decimal parsing.** The length check guards the first byte. Each subsequent read has an index strictly below the borrowed byte length. Incrementing that index cannot exceed the length. The accumulator is nonpositive to include the signed minimum. Before multiplying by ten and subtracting a digit, the parser compares against the quotient and remainder of the signed limit. After overflow it continues checking for the first invalid byte. The result carries only a number or a tagged error with an optional scalar offset. The fixture checks both extrema, sign-only input, overflow and the byte offset of an invalid digit following overflow. [Parser and inline cases](../../stdlib/string.tl) · [Boundary fixture](../../tests/integration/parse_i64_contract.tl)
- **Formatting.** The byte classifier tests the five named controls before the delimiter and then tests printable ASCII. The width function has three return values and no arithmetic depending on byte position or buffer extent. The fixture checks all 65,536 byte/delimiter pairs against a table of named controls, including when a control is also the delimiter. It checks the width of literal, hex and out-of-range class codes. This supplies no output-buffer, UTF-8 or hook-lifetime proof. [Implementation](../../stdlib/format.tl) · [Exhaustive fixture](../../tests/integration/format_byte_classes.tl)
- **Time.** For Linux, valid nanoseconds produce a fraction from zero to 999. The seconds guard precedes multiplication, and the remaining signed headroom is checked before addition. For QPC, split the counter into quotient and remainder. In the slow fraction path, after each bit of 1000 the pair of accumulators represents the quotient and remainder of the processed prefix times the original remainder, divided by frequency. Comparing against frequency minus the current remainder avoids overflowing a doubling or addition. The running quotient is at most 999. For FILETIME, validate both unsigned 32-bit halves, combine in u64, divide by 10,000 and subtract the epoch offset only after checking the lower bound. Maximum FILETIME yields 1,833,029,933,770,955 ms. This row concerns conversion of scalar samples. Host clock acquisition and ABI output pointers have separate rows. [Conversion](../../stdlib/time.tl) · [Boundary fixture](../../tests/integration/time_sample_conversion.tl)

## Current blockers and issue disposition

| Issue | Production findings and unmet acceptance |
|---|---|
| #7464 | #7647–#7651 are closed. Runtime allocator/trap/OS and process-entry ABI, raw callback effects, TLS, profile-disabled behavior and concurrent storage still require per-risk evidence. The 16 core-macro contracts still need expansion ownership and drift checks. FFI allocation/copy paths need checked length-plus-one, initialization, lifetime and failure-before-write evidence. The submitted byte helpers do not call those paths. |
| #7465 | #6670 and #8171–#8173 are closed. #6450 and #6671 remain open for phase generation and propagated rewind effects. #6256 concerns cross-function extent balancing. Manual invalidation needs exclusive/quiescent ownership and balanced switching. Atomic handoff, destroy/rewind, nested restoration across exits, stale generations and the target ABI still have open pairs. Zero unreviewed declarations coexist with 21 blocked contracts. |
| #7466 | #7945, #8915 and #7546 are closed. See the collection growth update for remaining arithmetic and storage obligations. The 30 independent-route omissions in this snapshot are the two generated 15-owner Json/JsonMember core families. The complete archived option has 112 owner/risk pairs and 30 identity pins for them. Four place macro owners track #10494. Fresh stage3 with its matching Linux sysroot fails the original fixture with E0502 on generated Json/push! at opt0 and opt2. The same fixture returns 42 on forced source and builds Windows PE on this Linux host. Further obligations include cleanup-owning construction and iteration, borrowed map entries, generation drift, and additional key/value/sort/split specializations. |
| #7467 | #7700–#7702 are closed and #7466 supplies underlying buffer obligations. Of 189 unreviewed owners in the three primary namespaces, 47 already have observed boundary paths, including format expansion and callable JSON assertion helpers. Remaining proofs include checked output at each append, pointer/address behavior, floating extremes, deep and split-input JSON, fully initialized partial-decode handling and hook effect/ownership on generated/native paths. |
| #7468 | The landed registry synchronizes initialization and slot transitions. The audit still needs evidence for original-owner identity across reuse and cached-buffer lifetime. #7609 concerns generation-checked handles and #7058 concerns Windows errors. Missing proofs include short/interrupted I/O, precision of status and partial writes, rooted Linux and Windows confinement under races, inherited env snapshots, full failure wiping and DLL lifetime. |
| #7470 | #7717 and #7742 are closed. #7753 landed via #10577. #7754 closed as not planned because standalone semaphore operations remain explicitly unsafe. #7755 and #7756 are closed. #7718 remains open. On this base the task adapters reserve a six-field row before starting a worker, publish native state under the registry lock, take a kind-checked lease for waits, and begin close before draining leases and detaching. Raw adapters require the correct kind, ABI and live result owner. The 31 new rows cover the two task result types, eight layout globals, ten thread functions and eleven registry functions. They remain blocked pending allocation/start/publication/join/close failures, cross-thread transfer and cleanup, contention and generated-specialization evidence. |

The #7463 ledger prerequisite and #7069 surface authority remain open. No family meets its complete acceptance criteria. The changes exercise Linux execution and Windows cross-compilation. Native Windows execution, full tests and issue-specific before/after latency, instructions, allocations and peak-memory measurements remain outstanding. The proof producer's own memory and work receipts measure the audit, independently of those runtime benchmarks.

## Verification

The integration base is `54524124b2715f3ea88c98e5d2befc1497eee41a`, the local v2 replay on `6557f479d`. On this base, 520 added or changed owner contracts contain 16 submissions and 504 blocked contracts. The 1,456 changed owner/risk pairs resolve 107 distinct selectors. The complete join contains 4,387 owner/risk pairs, 481 distinct selectors and 351 reviewed generated identities.

- Built the current fixpoint and matching Linux sysroot with `scripts/ci-verify.sh --gates bootstrap-fixpoint`. Ran the six positive manifest cases at opt0 and opt2 through `scripts/verify-integration.sh --shard opt-levels` with the changed-file filter. Each returned 42. Direct builds also passed on default and forced-source routes at both levels for Linux execution and Windows PE generation. Thirteen compile-only controls matched their registered diagnostics on both targets.
- Ran `scripts/verify-stdlib-proof-ledger.sh --refresh-gaps`, `--regenerate` and `--verify` with the converged stage3 under the gate's 2,048 MiB limit. All 128 configurations passed, including strict verification and the drift controls. Each full production pass charged 89,533,407,656 allocated bytes. The entire sequence peaked at 1,126,989,824 bytes.
- Ran the archived verifier on each of the 32 individual representative graphs with applicable proposed rows and generated pins, then on their union. Repeated the row/identity join and evidence-selector checks separately for the 30 optional JSON vector owners. For the unmodified complete fixture, `compile --verify-ir` with explicit stdlib and compiler source roots failed with E0502 on Linux for both optimization levels. Forced source passed both levels.
- Regenerated the trusted-boundary report and ran its consistency and drift tests. The docs-site checker validated 30,531 local links and 4,971 search records, with a 2,143,784-byte index.

### Hashmap home-slot update on 51fef0b7f

The preceding counts and receipts describe the 6557f479d source snapshot. After #10626, the generated i64 hash-key returns the original key, and the new generated slot-index performs capacity-dependent mixing. At capacity eight the former collision witnesses 1, 9 and 17 now map to slots 5, 7 and 1. The updated case asserts the actual home slots before inserting. Keys 1, 34,359,738,369 and 68,719,476,737 all map to 5. The second key is placed at 6, remains discoverable after removing key 1, and inserting the replacement reuses slot 5 and reduces the tombstone count to zero. A separate assertion checks that key 9 maps to 7, so dropping the high-bit fold breaks the fixture. The updated scalar contracts cover the full signed key identity and the final mask bound. The combined replay retains four blocked place macro rows and their exact generated identities under #10494. The staged Linux failure leaves their resource-state witnesses empty. The other 26 optional JSON vector owners await review.

On source revision `51fef0b7f4a3a4a431bea6d92413dd1d3aebbc03`, the affected storage fixture returned 42 at opt0 and opt2 on default and forced-source Linux builds. Both routes also built Windows PE files. The current checked default Linux and Windows graphs both report the same generator, emitted item and specialization for slot-index. The full integration matrix must be regenerated on that source revision.

### Collection growth update on b45ecef11

#10631 routes ByteBuf and ByteBufBuilder reserve and growth, generated vector
growth, and hashmap capacity rounding and growth through
`checked_size.add`. Reserve's spare-capacity calculation assumes a valid live
prefix. Copy-vector push reaches checked growth at equality. Cleanup-vector
push checks capacity and length advancement on the growth branch. The
registered traps cover reserve overflow, the i64 hashmap round-up, and both
vector generator paths. The two vector traps use different element types
from the tracked i64 and LedgerToken owners. [Overflow cases](../../tests/safety/manifest.d/c147-collection-overflow.manifest)

The typed backing allocator still bounds the slot-byte product. Direct
growth and raw-copy entry points still need live-prefix, ownership and
range evidence, and hashmap rehashing still needs slot-state and counter
evidence. String concatenation still adds lengths and derives raw-copy
offsets without the shared size helpers. TextBuf still has unchecked
dense-store growth, chunk totals and render offsets. The remaining rows use
the open collection proof issue #7466. The three `checked_size` declarations
remain unreviewed and now have additional collection callers. [String](../../stdlib/string.tl) · [TextBuf family](../../stdlib/text_buf_family.tl) · [#7466](https://github.com/JoNil-Botta/typelisp/issues/7466)

The four ByteBuf and byte-slice view wrappers now call the checked byte-view
builtins, and four raw extern owners and their blocked evidence rows leave
the ledger. The remaining str-parts extern still serves `str-as-bytes`.
The view rows keep their lifetime, aliasing and initialized-extent
obligations. The submitted buffer length projections and hashmap scalar
helpers keep their existing contracts. [ByteBuf](../../stdlib/byte_buf.tl)

The original staged JSON fixture still reports E0502 on Linux at opt0 and
opt2 with a freshly built compiler and sysroot. With `--no-prebuilt-stdlib`,
both builds return 42. The default and forced-source Windows cross-builds
both produce PE executables at each optimization level. The four JSON vector
place macro rows were blocked under #10494 at that point.

#10494 has since closed: `97116bc23` pins
`tests/integration/c221_prebuilt_json_vector_push.tl` on the default and
staged prebuilt routes. That fixture checks only that a Json `push!` compiles
and that the length then reads 1. It gives no positive or adversarial witness
for any risk of these four owners, and no fixture exercises the Json or
JsonMember `set!`. The four rows remain blocked, now under #7466, with their
contracts and generated identities unchanged.
