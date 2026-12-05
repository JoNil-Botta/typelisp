# Runtime proof replay for #7464

On replay base `cc31aa017`, 66 of 172 source owners have submitted contracts, up from seven. The other 106 have explicit blockers. The four source modules, runtime emitters, lowerer and public surface policy match main at `ff93cefcd`. The counters below cover the union of both x86-64 targets and 64 configurations per target. Generated snapshots belong to the combined replay.

| Source module | Owners | Submitted before → after | Blocked before → after |
|---|---:|---:|---:|
| Runtime, including harness output | 105 | 1 → 44 | 104 → 61 |
| FFI | 22 | 3 → 5 | 19 → 17 |
| Profile | 29 | 3 → 17 | 26 → 12 |
| Core macros | 16 | 0 → 0 | 16 → 16 |
| **Total** | **172** | **7 → 66** | **165 → 106** |

The 125 ordinary owners have 35 submitted and 90 blocked rows. The 47 unsafe public APIs have 31 submitted and 16 blocked rows. Every checked source declaration in the four modules has a row. The strict check joins those declarations to the proof union and fails if a module or row disappears. All source owners remain externally reachable, including externs, test helpers and mutable globals. Compiler-owned link identities and primitive admission come from the production policy join. For example, the source extern `alloc-live-hook` is ordinary, its linked `tl_profile_alloc_live` is a runtime symbol, and the public operation `atomic-load` requires unsafe admission. Classification of a link identity supplies neither source visibility nor a complete backend proof. [Production policy](../public-language-surface/policy.tsv) · [SPEC, raw pointers and unsafe access](../../SPEC.md#74-raw-pointers-and-unsafe-memory-access)

| Risk | Owner/risk pairs | Submitted before → after | Blocked now |
|---|---:|---:|---:|
| ABI and callbacks | 82 | 0 → 28 | 54 |
| Aliasing | 21 | 3 → 10 | 11 |
| Data races and ordering | 61 | 3 → 35 | 26 |
| Lifetime and ownership | 70 | 3 → 33 | 37 |
| Memory validity | 94 | 4 → 38 | 56 |
| Resource state | 95 | 3 → 26 | 69 |
| Untrusted input | 20 | 0 → 4 | 16 |

Of the 443 owner/risk pairs, 239 now have both evidence selectors, up from 37. A blocked row can have two successful witnesses and still lack a complete implementation or availability argument.

## Runtime memory and atomics

The ten pointer atomics operate on one initialized, naturally aligned cell of the named width. The caller retains the owner through the last joined worker, excludes concurrent plain or mixed-width accesses, and supplies write access for a store or read-modify-write. The x86-64 leaves use an aligned load, memory exchange for store, locked add, locked exchange-add or locked compare-exchange. The target ABI changes argument registers. CAS returns the observed previous value on either outcome. The joined fixture uses two participants on each width, checks all 512 increments, failed and successful CAS, and both neighboring cells. The existing raw fixture distinguishes fetch and final values. Effect-rejection cases in the safety corpus cover calls and taking a raw atomic as a plain callable. The memory-order claim rests on the selected instructions and the specified sequentially consistent interface. [Runtime declarations](../../stdlib/runtime.tl) · [Backend call emission](../../src/compiler_backend_calls.tl) · [Both ABI body oracles](../../src/compiler_backend_tests.tl) · [Joined cells](../../tests/integration/runtime_atomic_joined_cells.tl)

`mem-fill8` checks the signed slot count before issuing its qword stores. `mem-copy-fwd` checks the signed byte count and preserves forward propagation when destination overlaps above source. Their callers supply representable complete extents and exclude conflicting access. The Windows leaves preserve the nonvolatile index registers they use. For `array-zero`, a large request requires fresh backing from the current allocation, and reused or atomic backing takes the explicit fill path. The direct fixture observes 65 bytes before and after rewind, a one-byte interior clear, zero count and guard bytes. The two cfg-selected copy symbols receive a live disjoint destination in the common test. The substring and two- through five-part concatenation contracts permit overlapping inputs. Nonnegative input lengths, all partial sums and pointer offsets must be representable. Each helper allocates its destination before copying and packs that address and byte length into the result. Updating the source after the call leaves every returned result intact. The result still belongs to the active arena. Decimal conversion keeps its magnitude nonpositive, including at the i64 minimum, and writes at most 19 digits and one sign. [Raw copy slots](../../tests/integration/runtime_raw_copy_slots.tl) · [Owned results](../../tests/integration/runtime_owned_copy_results.tl) · [String packing](../../src/compiler_lower.tl) · [Common zero/fill body](../../src/compiler_backend_runtime_common.tl) · [Linux copy](../../src/compiler_backend_runtime_linux.tl) · [Windows copy](../../src/compiler_backend_runtime_windows.tl)

## Platform entry and process state

The arena getter samples the calling thread's current slot. The setter maps zero to the null-arena sentinel and follows the handle's installed forwarding word when present. The caller must use an issued live handle and keep its selected target live. Two participants install different live atomic arenas, allocate, restore their previous contexts and observe the values before destroying the owners after join. The pointer-to-word fixture checks a one-byte displacement and the null representation. The integer conversion provides no authority to call an address or extend its lifetime. [TLS jobs](../../tests/integration/runtime_arena_tls_jobs.tl) · [Arena leaf bodies](../../src/compiler_backend_runtime_common.tl) · [Pointer conversion](../../tests/integration/ffi_copy_boundaries.tl)

On Linux, debug entry installs stack bounds in TLS and clears the outer frame link. The getter leaves return the current frame register or the two TLS words in the integer return register. The debug fixture observes a complete frame interval and alignment on the main and worker stacks, separate installed low bounds, a nonempty entry argument vector with null terminator, and a process environment vector. It never follows a saved frame link. The compiler-generated image owns the frame and string sections until unload. A linked row and synthetic eight-word rows exercise half-open lookup, valid section-end empty ranges, a length exceeding the section, the runtime path suffix, and an initialized descriptor's word offsets. A NUL-terminated environment entry test distinguishes case-sensitive and folded lookup, including an empty matched value. [Linux entry](../../src/compiler_backend_program_data.tl) · [Debug table and stack checks](../../tests/integration/runtime_frame_table_contract.tl)

The harness fixture attaches a live seven-byte array with six bytes of advertised capacity. The coordinator and a joined worker append complete three-byte lines in either order. One more diagnostic sets overflow and leaves the prefix length and guard byte intact. A marked case increments the count once, the next case clears the marker, and reattachment starts fresh counters. The lock protects writes. Unlocked observers and plain suite/case fields require a coordinator that waits for writers. Direct assignments to the public mapping fields do not establish the attachment invariant. [Output jobs](../../tests/integration/runtime_suite_output_jobs.tl) · [Output contracts](rows.d/runtime-test-output.tsv)

## Marshalling and profiling

The FFI fixture checks the tagged result and NUL-before-capacity precedence, the entire unchanged destination on rejection, one source evaluation per successful or short call, the exact terminator and a trailing guard. The two raw prefix routines copy from a scoped source with an interior NUL and leave their caller-owned destination readable after source reclamation. No source and writable destination overlap is needed. A separate Linux test passes a live arena-owned C string to the kernel to open and close `/dev/null`, writes zero and two bytes to stdout, and observes a real partial transfer and EAGAIN from a full nonblocking pipe. The Windows path has a synchronous output buffer, checks standard-handle mapping and samples frequency into a live aligned local. It has cross-build coverage. [Marshalling boundaries](../../tests/integration/ffi_copy_boundaries.tl) · [Platform I/O](../../tests/integration/runtime_platform_io_contract.tl) · [FFI declarations](../../stdlib/ffi.tl)

The three zero-argument counter leaves return one process word. The reset leaf copies live to peak without changing total or live. The submitted accounting contracts require serialized accounting, resets and observation from initialization with representable nonnegative counters. Unsynchronized multi-writer snapshots do not satisfy these preconditions. With compile profiling enabled, start takes a baseline, note preserves the greatest nonnegative delta across resets, finish returns that delta and disables the interval, and current returns an absolute high-water value. Two consecutive jobs use 4,096 and 16 elements. Both restore live bytes and charge total. The smaller second job verifies that start clears the earlier high-water value. The ordinary build retains the raw counter semantics and emits no compile-wide accumulator symbols. A separate allocation check changes one returned array and inspects the other, including zero-initialized storage. [Two-job accounting](../../tests/integration/profile_accounting_jobs.tl) · [Profile state transitions](../../stdlib/profile.tl) · [Runtime accounting](../../src/compiler_backend_runtime_common.tl)

## Macro evidence

`observe INPUT TARGET --expanded-body [CFG...]` records ordered expansion enters/leaves and the checked operations and calls inside them, restricted to declarations from INPUT. Each enter retains the consumer, nesting depth, compiler-reported origin, macro identity and checked inner span when available. An unnamed frame marks a substituted operand. Inner spans can point into template text. The strict test compares the ordered stream on both targets and mutates a local template to convert a null pointer to an ABI word. It checks the new unsafe operation and resolved call inside that template frame. The fixture invokes all 16 core macros. Eleven have named frames. The four field bridges and box projection deliberately return transparent AST from `macro-expand-call`, which removes their named frame. [Observer](observe.tl) · [Ordered trace](fixtures/core-expansions.tsv) · [Trace fixture](fixtures/core-expansions.tl) · [Compiler expansion handling](../../src/compiler_typecheck_core.tl)

A frame records syntax the transformer emitted. It cannot identify the CTFE helper or native-template body operation selected while producing that syntax. The separate study at `68b28f600` identifies 67 such sites under 19 owners. Their existing unresolved records are preserved. Closing those sites requires the selected operation or declaration, interpreted or native route, call-head span and expansion binding context, including generator/item/specialization and a body-site link for fused native operations. Dormant branches require independent coverage. The existing prelude mutation gate separately shows execution of the production `and`, `or`, `cond` and `for` bodies. [Mutation gate](../../scripts/verify-prelude-mutation.sh)

## Unfinished acceptance criteria

**42 owners have a checked call-closure blocker.** The 12 FFI marshalling and sizing owners traverse the unresolved length selection. For safe sizing and allocation, proving a representable `len + 1` for every admitted view or enforcing it remains necessary. In runtime, four owners call the ambiguous `string-length` directly: `abort-write`, `backtrace-c-string-eq?`, `panic-abort-at` and `runtime-test-write-output!`. Another 25 inherit it through abort output, backtrace and suite reporting, including the debug abort exports and the null-callable abort entry. The core `for` owner has nine unresolved call heads. The exact owner names and configuration-specific paths are available by joining `blocked-call-closure` records to the four source modules. Positive checks, callable-effect enforcement and a policy spelling do not choose a dispatch implementation. [FFI rows](rows.d/c131-ffi.tsv) · [Runtime rows](rows.d/c131-runtime.tsv) · [Core rows](rows.d/core-macros.tsv)

**64 additional owners remain blocked** for the following reasons.

| Owners | Count | Missing fact |
|---|---:|---|
| Other core macros | 15 | Five transparent bridges lack per-site template identity. The ten remaining named templates have observed expansions but incomplete route, branch and operand attribution. |
| FFI assertion helpers and failure leaf | 5 | The normal Linux cases pin mismatched tag/count/byte failures to the diagnostic and exit 135. Full trap behavior includes the implicit backend abort route and optional backtrace on both targets. |
| Profile clock functions and Windows counter/frequency externs | 10 | Linux uses two initialized i64 timespec words in call-local storage. The success timing bracket is checked. Failure return and i64 conversion bounds remain open. The ordinary Windows externs accept raw writable outputs. Native QPC/QPF result/failure and multiplication-before-division bounds remain open. The fixed Linux frequency leaf is submitted. |
| Profile assertion and failure helpers | 2 | Their ordinary diagnostic/exit is covered. The same implicit trap and native-target obligations remain. |
| Raw allocator and atomic-arena creation | 2 | Fast/slow selection, allocation-size arithmetic, OS reserve/commit failure and the issued owner's full lifecycle still need a general proof. |
| Frame-map/string-section begin/end (four), Win32 capture/exit/environment/standard handle/write externs (five), standard-fd mapper, environment search, OS write and OS exit | 13 | Native Windows image section and OS evidence remains outstanding. The environment search borrows an interior pointer from an OS-owned block whose release protocol must be accounted for. The Windows write caller must use the correct count width, synchronous mode and handle lifetime. Native unwind buffer extents, exit status, partial and failing returns remain open. |
| Diagnostic address, decimal, hex, negative-decimal, signed-decimal, site and word writers | 7 | Prove complete target-specific write/trap semantics and the four-word site's embedded path extent. The ordinary public word writer passes its caller-supplied length for an eight-byte local. Its documented length precondition does not establish a bound for all safe calls. |
| String view, view-arena getter and backing global | 3 | First publication is process-wide. The allocation arena for the descriptor cannot extend the lifetime of the borrowed text. First-use synchronization, restoration on failure and invalidation remain open. |
| Harness output lock/unlock and the five mutable mapping/lock words | 7 | The joined fixture covers the cooperative writer protocol. Public direct state access and release are not constrained by lock ownership or mapped extents. A general race and storage-validity argument is still missing. |

The #7273 callable-effect boundary and repairs #7647–#7651 are closed. #7069 and #7463 remain open. No new runtime repair was made. This family delta leaves all unsupported contracts attached to #7464.

## Historical runtime and FFI cost

The opt2 Linux workload performs 200,000 successful `cstr("runtime-ffi")` calls and 200,000 four-byte substrings. The checksum is 23,600,000. The C copy rounds to 16 charged bytes and the substring to eight. Counted operations are payload allocations, including the inlined substring bump. Seven timed samples measure the work interval in monotonic nanoseconds. Cachegrind measures whole-process instructions. Peak live bytes come from the allocator and the process-tree peak is the median of five dedicated cgroup runs. [Workload](fixtures/runtime-ffi-cost.tl)

| Metric | Replay before | Family delta |
|---|---:|---:|
| Median elapsed, 200,000 pairs | 3,296,302 ns | 3,182,410 ns |
| Instructions | 64,801,773 | 64,801,773 |
| Payload allocations | 400,000 | 400,000 |
| Bytes charged / peak live increase | 4,800,000 / 4,800,000 | 4,800,000 / 4,800,000 |
| Process-tree memory peak | 9,961,472 B | 9,751,757 B |

Both builds used the replay stage3, source stdlib, and identical benchmark input. Both binaries have SHA-256 `db2fd16b4bbd6411d97718597a87439be2b2b2b707d5a762a3866ef5191bea67`. The timing and cgroup differences are run variation.

## Standalone verification receipts

Strict verification passed all 128 configurations in each checkout. The LF run peaked at 1,117,286,400 bytes and the CRLF run at 1,205,850,112 bytes, each under a two-GiB cap. The standalone replay used CRLF for its source comparison. Bootstrap fixpoint, target codegen parity (50 files at three optimization levels), the prelude mutation guard and shared-view ratchet passed. On Linux, 2,686 inline tests, 3,738 safety cases, 801 default integration cases and 2,484 optimization-specific cases passed. Formatting covered 6,949 current-syntax files and lint reported zero findings in 3,163 files.

On native Windows at `826efe3bf`, CI passed the existing raw pointer atomic, fill, forward copy, ordinary nested profile reset and both fatal backtrace fixtures. The relevant fixture and production source files match the replay. This provides native evidence for those cases. The new Windows I/O, TLS, frame, atomic, copy and accounting fixtures have Linux-hosted Windows cross-build evidence at opt0 and opt2, with compile profiling enabled and disabled. The platform I/O PE imports the expected kernel32 entry points. The backtrace-enabled variant emitted assembly with frame-section references. Linking that variant locally requires Windows SDK import libraries (`kernel32.lib` and `ntdll.lib`). Native Windows execution of the new fixtures remains outstanding. [Native Windows CI job](https://github.com/JoNil-Botta/typelisp/actions/runs/47279049422/job/144926843995)

## Replay procedure

Build the audit tools against the replay's stage3 and production stdlib. To compare current main, build the same observer and graph tool against main's compiler sources, run the replay roots under each of the 128 flag sets in the ledger index, then project records whose owner is in one of the four modules. At `ff93cefcd`, every projected declaration, call, link, operation, SCC, transitive reach and unresolved closure matched the replay. All configurations that map to one representative on the replay produced identical event sets within their main group too. This comparison uses the compiler's checked inputs and includes inactive/active cfg differences.

After integrating these family shards, regenerate the combined index and verify it against the rest of the combined tree. The standalone commit carries the source, risk evidence and correctness fixtures. The per-target graph shards and policy commitments remain byte-identical on the replay.

```sh
export TYPELISP_BIN="$PWD/target/bootstrap-fixpoint/stage3"
scripts/verify-stdlib-proof-ledger.sh --regenerate
scripts/verify-stdlib-proof-ledger.sh --verify
```

For the benchmark, build the same workload on both sides with the same compiler, run it seven times, then run each executable under Cachegrind. The four output columns are checksum, elapsed native ticks, charged bytes and peak-live increase. On Linux the clock reports nanoseconds. Both issue-specific benchmarks and strict verification ran under memory-bounded cgroups.

```sh
mkdir -p target/exp/runtime-proof-cost
"$TYPELISP_BIN" build tools/stdlib-safety-audit/fixtures/runtime-ffi-cost.tl \
    --no-prebuilt-stdlib --stdlib-root stdlib --opt-level 2 \
    -o target/exp/runtime-proof-cost/work
for run in 1 2 3 4 5 6 7; do target/exp/runtime-proof-cost/work; done
valgrind --tool=cachegrind --cachegrind-out-file=target/exp/runtime-proof-cost/cache \
    target/exp/runtime-proof-cost/work
```
