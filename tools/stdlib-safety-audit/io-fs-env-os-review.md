# I/O, filesystem, environment and OS utility review (#7468)

The [contract rows](rows.d/io-fs-env-os.tsv) cover 101 checked owners. All 101 are blocked on #7468. The [risk records](evidence.d/io-fs-env-os.tsv) identify the individual obligations and the tests that exercise them. The declaration effects account for 74 ordinary and 27 unsafe owners. In particular, an ordinary external declaration can still require a pointer-validity or host-lifetime proof.

## Declaration inventory

Counts use the exact qualified module in the owner field of each `decl` record. Each column deduplicates owner keys across all configurations of its target. The 128 configuration records map to 16 representative graphs per target. The union contains 659 owners shared by both targets, 263 Linux-only and 163 Windows-only. Of the reviewed owners, 64 are shared, 16 Linux-only and 21 Windows-only.

| Qualified stdlib module | Linux | Windows | Linux only | Windows only | Union | With row | Without row |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| io | 199 | 225 | 1 | 27 | 226 | 25 | 201 |
| io_core | 31 | 31 | 0 | 0 | 31 | 5 | 26 |
| fs | 192 | 223 | 19 | 50 | 242 | 14 | 228 |
| fs_rooted | 18 | 18 | 2 | 2 | 20 | 7 | 13 |
| fs_rooted_linux | 236 | 0 | 236 | 0 | 236 | 10 | 226 |
| fs_rooted_windows | 0 | 54 | 0 | 54 | 54 | 10 | 44 |
| env | 69 | 74 | 0 | 5 | 74 | 16 | 58 |
| time | 23 | 31 | 2 | 10 | 33 | 3 | 30 |
| random | 52 | 57 | 2 | 7 | 59 | 3 | 56 |
| crypto_random | 10 | 17 | 1 | 8 | 18 | 5 | 13 |
| msvc | 92 | 92 | 0 | 0 | 92 | 3 | 89 |
| **Total** | **922** | **822** | **263** | **163** | **1,085** | **101** | **984** |

80 reviewed owners occur on Linux and 85 on Windows. The 984 without rows include 718 functions or externs, 13 macros, 162 values, 46 structs and 45 enums. Target availability follows the graph even for names such as `env/linux-mutate!` whose intended runtime use is Linux. Standard environment dispatch on Windows uses the Windows mutation functions.

Grouping by source span would also include 102 generated collection/equality owners per target. Their qualified modules are the String and i64 vector and equality specializations. They are counted with their generating families. The separate `stdlib/io_caller_result.tl` fallback-borrow API has no declaration in these roots. It needs an additional root before its fallback lifetime can be audited here. Process spawning and capture belong to #7469.

## Evidence and outstanding obligations

The shard contains 321 owner/risk pairs. Of these, 63 have both references, 66 have only a positive reference, six have only an adversarial reference and 186 have neither. The 84 distinct references comprise 53 fixture lines, eight gate lines and 23 target-specific inline test IDs. Eight reviewed owners have no reference in any risk record. The graph reports a blocked call closure for 19 reviewed owners.

| Risk | Pairs | Both references | Neither reference |
| --- | ---: | ---: | ---: |
| ABI or callback | 50 | 0 | 47 |
| Aliasing | 9 | 0 | 9 |
| Data races and ordering | 26 | 10 | 15 |
| Lifetime and ownership | 60 | 4 | 50 |
| Memory validity | 51 | 10 | 28 |
| Resource state | 86 | 30 | 19 |
| Untrusted input | 39 | 9 | 18 |

- **File and stream I/O.** Binary round trips exercise initialized prefixes. The pipe test exercises a sequence of short reads. The Linux handle test exercises close and slot reuse. The Windows arm checks missing and unsupported results. Raw-call rejection fixtures establish compiler admission only. Original slot identity across reuse, concurrent table initialization, scratch-buffer lifetime, target count narrowing and partial or zero writes still need evidence. Windows descriptor close suppresses the native close result on this path.
- **Filesystem.** Metadata probes depend on target field layout and successful acquisition before decoding. Rooted operations depend on a trusted root prefix, retained parent identity, validated components, exclusive ownership, cancellation and separate operation/close outcomes. The Linux gate checks a retained directory across rename, exclusive creation, payload and mode. The Windows name tests cover UTF-16 counts and the NT status classifier. The new Windows integration case requests four bytes into an interior view, checks the two-byte short read and untouched guard bytes, then checks one close and a repeated close. Remaining work includes native Windows execution, target-specific resolution and cleanup paths, enumeration record bounds, cancellation callbacks, alias exclusion and host-error paths.
- **Environment.** The arena and thread fixtures observe retained Linux entries after temporary arenas end and observe a paused publication from another thread. Windows mutation uses terminated inputs copied by kernel32. Lookup separately acquires a host snapshot. Acquisition failure, matching release and the lifetime of a pointer into that snapshot remain open. The optional lookup performs separate presence and value reads, so a coherent single-snapshot result across concurrent changes needs its own review. The admission diagnostics for raw Linux helpers cover caller effects only.
- **OS utilities.** Clock layout, interruption and conversion require target-specific review. The system seed initializes a noncryptographic generator. Cryptographic fill has a separate whole-view completion and failure-wipe contract. The injected provider checks the driver’s progress, retries and wiping. Native loader failure, function-pointer ABI and the ordering of the last call and DLL release remain open. MSVC discovery tests use synthetic installations to exercise candidate selection. Tool identity, environment lifetime and selection in a native configured installation still need evidence.

## Verification and integration

The source baseline for the shard is `036492bc7`. The expanded roots worker’s saved `.graph` files supplied the owner keys and effects. The sorted full graph union used for verification had SHA-256 `07ca45568da596113a77e5c2e46c364a4c850b150a10f41e9a93b9343bed60ec`. To replay the producer join locally, set `SAVED` to the directory containing the producer’s `profiles/` and `verify` binary.

```sh
w=target/exp/c131-io
d=tools/stdlib-safety-audit
mkdir -p "$w"
LC_ALL=C sort -u "$SAVED"/profiles/*.graph > "$w/union"
tail -n +2 "$d/rows.d/io-fs-env-os.tsv" > "$w/rows"
tail -n +2 "$d/evidence.d/io-fs-env-os.tsv" > "$w/evidence"
echo 'JoNil-Botta/typelisp#7468' > "$w/gaps"
"$SAVED/verify" "$w/union" "$w/rows" "$w/evidence" "$w/gaps" > "$w/proofs"
```

All 84 references resolved with the producer’s exact-line or target-specific inline-list rules. Five integration fixtures returned 42 on native Linux and passed the Windows target check. The fixtures were `io_error_status`, `stdlib_io`, `env_arena_publication`, `env_thread_sync` and `stdlib_crypto_random`. The existing portable rooted fixture also returned 42 for its file scenario on Linux with the expected payload. The six passing Linux inline tests were `io-file-handle-api`, `cancelled-root-acquisition`, `fs-rooted-linux-component-validation`, `time-api`, `random-api` and `crypto-random-driver`.

The new Windows integration fixture passed formatting, Windows-target lint and Windows x86-64 compilation and COFF assembly. Native Windows results are pending. Its manifest fragment passed repository manifest validation. After combining the family shards and expanded generator, refresh the shared open-gap snapshot, regenerate the ledger and run the complete proof-ledger verifier.

The Windows fixture cross-check uses the same scratch directory.

```sh
c=target/stage0/typelisp
f=tests/integration/fs_rooted_windows_reader_prefix.tl
"$c" fmt --check "$f"
"$c" lint --check --target windows-x86_64 --stdlib-root stdlib "$f"
"$c" compile "$f" --target windows-x86_64 --stdlib-root stdlib -o "$w/reader.s"
"$c" assemble "$w/reader.s" -o "$w/reader.obj" --target windows-x86_64
scripts/verify-integration.sh --validate-manifest-only
```
