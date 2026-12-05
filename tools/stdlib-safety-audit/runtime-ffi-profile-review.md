# Runtime, FFI and profiling contracts (#7464)

The [standalone runtime proof replay](runtime-proof-replay.md) gives the current dispositions, witnesses and remaining blockers.

The initial expanded check covered 160 distinct owners across the four modules in #7464. That pass added 144 owners and submitted `function:stdlib.runtime/string-length`. Its fixture checks byte length for nonempty and empty borrowed text. The follow-up on `3507800c3` submits three allocation-counter readers. Including the output-state shard, four of 172 owners are submitted and 168 are blocked.

## Historical checked declarations

Each target column counts distinct owners across 64 configurations that resolve to 16 profiles. Parentheses give distinct owner/risk pairs. The union counts shared owners once. The existing core macro records come from `9c825708b`.

| Source | Linux x86-64 | Windows x86-64 | Union | Declared unsafe in union |
| --- | ---: | ---: | ---: | ---: |
| runtime.tl | 86 (249) | 90 (258) | 93 (267) | 39 |
| ffi.tl | 22 (57) | 22 (57) | 22 (57) | 7 |
| profile.tl | 24 (59) | 26 (70) | 29 (79) | 0 |
| New rows | 132 (365) | 138 (385) | 144 (403) | 46 |
| core_macros.tl, existing | 16 (17) | 16 (17) | 16 (17) | 0 |
| **Grouped scope** | **148 (382)** | **154 (402)** | **160 (420)** | **46** |

The three new shards cover 110 functions, 26 externs, seven values and the FFI copy-result enum. All have source owners. For each profile, select the `decl` records with these exact source paths, then join the owner field to the shard. The profile's resolved calls, operations, extern links and reachability records supply the implementation selected for that configuration. An ordinary declaration maps to the producer's `safe-wrapper` class even when it takes a raw pointer or holds mutable process state. Its disposition and caller obligations record the separate safety assessment.

- Linux contributes six exclusive owners. The three runtime externs return the frame pointer and stack bounds. The three profile functions implement Linux clocks and tick frequency.
- Windows contributes twelve exclusive owners. Runtime has five Win32 externs, the fd-to-handle mapping and the allocation-failure reporter. Profile has three Windows clock functions and two performance-counter externs.
- On both targets, `compiler-backtrace` admits the backtrace helpers, `compiler-arena-debug` admits the debug abort exports, and `compile-profile` admits three accumulator globals and four functions. The runtime copy owner joins to `tl_memcpy_fresh` when both `compiler-build-identity` and `embedded-stdlib-tlci` are set, and to `tl_memcpy` otherwise. The existing macro rows still need expansion attribution.

## Evidence and open obligations

On main at `6a8d81428`, the assertion-failure hook forwards suite diagnostics
to the generated harness's bounded buffer when attached. The output shard
records the attach, append, locking, detach and observation contracts as
blocked under #7464. The harness must retain the writable mapping through
detachment and synchronize suite transitions and observation with writers.
The assertion-failure hook sets the case-failure flag before taking the
output lock. Concurrent assertions and case-state access need a separate
synchronization argument.
Overflow, exact-fit output, mapping lifetime and cross-thread coordination
still need independent witnesses. [Output contracts](rows.d/runtime-test-output.tsv) · [Evidence gaps](evidence.d/runtime-test-output.tsv)

On `ca67d1355`, the `for` macro rejects duplicate names in one invocation.
The registered fixtures exercise duplicate-name rejection and distinct
names with shadowing in a separate nested invocation. The macro stays
blocked pending complete scope and expansion attribution evidence.

**Runtime memory and strings.** The new fixture uses live static text for a direct substring and the two- through five-input raw concatenations. The source ranges overlap each other and the result is fresh. It also checks decimal formatting of zero and the minimum i64. Existing fixtures exercise forward-copy overlap, exact fill and nonpositive counts, and zero initialization after arena reuse. The raw pointer contracts still depend on representable byte extents, valid initialized storage and the specified lifetime. Large array zeroing requires fresh allocator storage. A borrowed view's descriptor has a different lifetime from its backing text. Initialization of the process-wide descriptor arena, context restoration, allocation failure and both runtime copy symbol implementations need further evidence.

**Runtime ABI and process state.** The raw i32 and i64 atomic fixture observes values in live aligned owner-backed cells. Its single-threaded results leave concurrent ordering and owner coordination open. Unsafe-admission fixtures in the adversarial column check declaration effects. They do not execute the raw accesses. Positive backtrace and harness references identify specific expected output or call shapes. Further obligations include the OS write count and partial/error returns, frame and section provenance, abort-site descriptor and path extents, environment-block ownership, and process-local suite transitions. Runtime functions named for arenas or atomics belong here by their exact module owner. The public Arena, atomic, thread, synchronization and I/O shards have their own owners.

**FFI marshalling.** The inline test checks lengths including the terminator, exact-fit copies, empty input, NUL rejection and short capacity with a sentinel byte preserved. It also reads successful arena-owned copies while live. The copy-result enum records the three alternatives. Four pointer-copy APIs and three test pointer accessors have an unsafe declaration effect in the checked graphs. The new fixture calls both prefix-copy helpers directly with short source prefixes and live, disjoint destination ranges. It checks the resulting bytes and the trailing sentinel. The subsequent closure of #7647 confirms the callable-effect repair. Extent arithmetic, exclusive writable capacity, compatible source/destination borrowing, lifetime across a foreign call, and arena invalidation remain open under #7464. Evidence for C byte layout covers the representation observed by the tests. Foreign code consumption still needs its own witness.

**Profile.** Linux uses a call-local timespec. Windows uses call-local i64 output cells, with ordinary extern declarations that still require correctly aligned writable pointers. The profile inline test exercises successful clock queries and allocation-counter reads. The concurrent clock fixture samples from two workers and the caller. The nested reset fixture observes a transient allocation above the baseline even after the arena restores live bytes. These observations leave clock failure handling, conversion bounds, native Windows calls, coordinated resets and concurrent attribution open. The compile-wide peak delta returned by finish differs from the absolute high-water value returned by current.

### Allocation-counter reads on the v2 base

`profile.alloc-total`, `profile.alloc-live` and `profile.alloc-peak` are ordinary functions in every checked Linux and Windows x86-64 configuration. Each calls its corresponding no-argument extern, whose exact link symbol is `tl_profile_alloc_total`, `tl_profile_alloc_live` or `tl_profile_alloc_peak`. The checked closure resolves all three calls and extern links. The authority classifies the link symbols as compiler-private runtime symbols and the source functions remain externally reachable. [Declarations](../../stdlib/profile.tl) · [Surface authority](../public-language-surface/policy.tsv)

Each runtime leaf returns one RIP-relative 64-bit load from its own 8-byte-aligned, zero-initialized process counter in the integer return register. Both target renderers use the same common implementation. On either target the runtime plan selects the profiling exports for calls to these hooks, including ordinary builds with `compile-profile` absent. That flag adds compile-wide accumulation around resets. The readers take no pointer arguments and return a scalar without allocating, retaining storage or changing ownership or counter state. [Runtime selection](../../src/compiler_backend_program_data.tl) · [Common counter storage, updates and leaves](../../src/compiler_backend_runtime_common.tl) · [Linux renderer](../../src/compiler_backend_runtime_linux.tl) · [Windows renderer](../../src/compiler_backend_runtime_windows.tl)

The submitted contracts require process-wide serialization of accounting updates, resets and observations from initialization, with the counters in nonnegative i64 range. Ordinary allocation charges the accounted size to total and live. Explicit alignment can charge extra padding to live while total tracks the rounded payload. Arena reclamation subtracts the released live usage. Peak preserves a high-water mark until reset. The counters measure runtime accounting; reserved and committed mapping capacity are outside that accounting. The common writers use plain read/modify/write instructions, so an aligned reader alone supplies no ordering for concurrent writers or coherent snapshots of several counters.

The fixture samples stable values before any measured allocation, allocates a live 4,096-element i64 array in a scoped arena, then samples again after the scope is destroyed. Total rises by at least the 32,768-byte payload and still includes it after reclamation. Live rises by at least the payload and returns to baseline. Peak reaches live during the scope and remains above live afterwards. Separate repeated reads before and after the serialized transition check stable observations. All sampled data is copied out as scalars. [Focused fixture](../../tests/integration/profile_alloc_counter_reads.tl)

The three submitted owners retain the same six risk rows and supply a distinct pair of assertion sites for each `resource-state` and `data-race-ordering` row. Ordering evidence covers the serialized interval. The raw extern owner rows, reset and compile-wide accumulator stay blocked. Direct ABI evidence for the extern contracts and coordinated writes, resets and job attribution need separate proofs. The timestamp rows still need the native Windows and conversion/failure evidence above. [Owner rows](rows.d/c131-profile.tsv) · [Risk rows](evidence.d/c131-profile.tsv) · [Per-job metrics prerequisite](https://github.com/JoNil-Botta/typelisp/issues/4959)

The four typed FFI sizing and NUL-scan helpers stay blocked. Both targets record an unresolved `function:stdlib.string/string-length` call through `byte_buf.bytes-length`. The text wrappers also traverse `byte_buf.str-as-bytes`. The source exposes the length operation, but the incomplete checked closure blocks submission under #7463. The base has unsafe declaration effects on the raw copy and pointer-access helpers. The historical repair #7647 has since closed. The callable-effect repair alone does not discharge the marshalling contracts. [Ledger mechanics](https://github.com/JoNil-Botta/typelisp/issues/7463) · [FFI repair](https://github.com/JoNil-Botta/typelisp/issues/7647)

## Verification and integration

The v2 follow-up uses the C131 post-P0 stage3. The focused fixture ran on Linux at opt0 and opt2 with default cfg, `compile-profile` alone and all six production flags. Windows x86-64 type checks and assembly emission passed for those configurations. The Windows assembly contains the resolved calls and matching load/return leaves. Native Windows execution remains outstanding.

Regeneration and strict verification, including the mutation suite, passed all 128 configurations and 32 profiles on a disposable v2 tree under the 2 GiB process-tree cap. Its graph and all policy shards match `3507800c3` byte-for-byte. The rejoined proof section changes exactly three dispositions from blocked to submitted and completes six existing risk rows. The unresolved length edge blocks the typed FFI closures in every profile.

The initial verifier built from `a60c95e15` accepted the row and risk sets against the saved graph union and each of the 32 individual profiles with the available owners selected. Each profile's four-module owner set matched exactly after adding the existing core macro rows. A combined union join also passed with the Arena/core, collection, thread/sync and I/O shards at `9c825708b`, `c97f10207`, `a4f0addbe` and `32edbb103`. The producer rejected duplicate owners, duplicate risk pairs, stale proof and evidence owners, an unknown risk and a stale fixture anchor.

The initial producer resolved 52 distinct references in the three original shards. Of the 403 risk rows, 95 carried a positive reference and 22 carried an adversarial reference. The initial Linux run covered the runtime/FFI observer, the FFI and profile inline tests, raw atomics, concurrent clocks and nested peak reset. The runtime/FFI observer also cross-built as a Windows x86-64 executable.
