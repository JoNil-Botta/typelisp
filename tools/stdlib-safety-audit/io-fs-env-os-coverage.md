# File, filesystem and OS boundary coverage

At independent checkpoint `d3b16f720`, 547 of the 1,085 owners grouped under #7468 have a checked boundary path and perform work within the issue's subject. Among these, 543 are callable boundaries, comprising 211 public unsafe APIs and 332 ordinary functions or externs. Two macro bodies and two ordinary environment initializers also have checked paths. The additional shard brings coverage of these owners from 98 to **274 of 547**. Of the 273 still without a row, 89 are public unsafe declarations and 184 are ordinary. No new contract has a submitted disposition.

The issue text last updated on 2026-09-19 also calls for validating decisions made before or after a host operation. The register identifies 81 additional support owners, including open-mode selection, lexical path admission, clock conversions and error translation. Ten have a contract row. Across both sets the review now covers **284 of 628** owners, up from 101. The other 344 need individual review. These are counts of owner contracts. The complete risk set of each unreviewed owner still requires source review. [Issue #7468](https://github.com/JoNil-Botta/typelisp/issues/7468) · [Owner register](io-fs-env-os-scope.tsv) · [New contracts](rows.d/io-fs-env-os-coverage.tsv) · [New evidence](evidence.d/io-fs-env-os-coverage.tsv)

## Module reconciliation

“Path” counts owners with a boundary witness on at least one target. “Support” counts the additional contract decisions. Linux and Windows count checked declarations from either set on that target. The last two columns split all outstanding owner reviews. Each count deduplicates compiler-qualified owner keys.

| Module | Group | Path | Support | Linux | Windows | Original rows | New rows | Open path | Open support |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| io | 226 | 108 | 24 | 108 | 131 | 25 | 35 | 49 | 23 |
| io_core | 31 | 23 | 0 | 23 | 23 | 5 | 14 | 4 | 0 |
| fs | 242 | 139 | 17 | 109 | 147 | 14 | 38 | 90 | 14 |
| fs_rooted | 20 | 9 | 4 | 11 | 11 | 7 | 2 | 0 | 4 |
| fs_rooted_linux | 236 | 97 | 12 | 109 | 0 | 10 | 37 | 51 | 11 |
| fs_rooted_windows | 54 | 34 | 5 | 0 | 39 | 10 | 9 | 15 | 5 |
| env | 74 | 46 | 5 | 46 | 51 | 16 | 12 | 20 | 3 |
| time | 33 | 12 | 5 | 7 | 15 | 3 | 9 | 2 | 3 |
| random | 59 | 9 | 1 | 5 | 8 | 3 | 4 | 2 | 1 |
| crypto_random | 18 | 11 | 4 | 7 | 14 | 5 | 6 | 0 | 4 |
| msvc | 92 | 59 | 4 | 63 | 63 | 3 | 17 | 40 | 3 |
| **Union** | **1,085** | **547** | **81** | **488** | **502** | **101** | **183** | **273** | **71** |

Of the 922 grouped Linux owners, 488 are in the register. There are 229 rows and 259 outstanding, including 48 public unsafe declarations. Of the 822 grouped Windows owners, 502 are in the register. There are 224 rows and 278 outstanding, including 64 public unsafe declarations. The two outstanding inventories overlap on 193 owners. A target declaration can be a stub or a different implementation. For example, the Linux environment control initializers on Windows evaluate to zero. The graph supplies target-local witnesses for 426 Linux and 429 Windows owners.

### How to read the register

The input ledger has SHA-256 `117ef3000be5775940dd50f28b91e3702afca1edaf8afac54f73b653102fb0bb`. For each of its 32 representative graphs, merge the profile with its named shared section. Take boundary seeds from unsafe declaration effects, foreign bindings and direct operations whose exact surface ID has safety `unsafe` in the checked policy projection. Follow resolved calls backwards within that graph. Then take the target and module unions. This order keeps incompatible calls and target implementations apart across the 128 configurations.

Each register entry carries its checked effect and identifies the original row, the addendum row, or an unreviewed owner. Each target cell gives one shortest witness in one representative profile. A direct witness names the foreign symbol, declaration effect or surface ID. A transitive witness names the first resolved callee and the terminal declaration and seed. The ledger contains the complete call edges and direct and reachable operation IDs for that profile. A dash means the target has no declaration. `present` means a declaration exists without a path to one of these seeds on that target. The support column gives the independent reason to inspect a decision even without a witness. The last column identifies targets where unresolved calls block closure proofs. Such calls affect 120 of the 344 outstanding owners. [Checked graph](ledger.tsv) · [Operation authority](policy.snapshot.tsv)

The scope follows the operation or resource owned by the declaration. I/O includes the stream adapters, path transfers, allocation/slot registry and output-emitting macros. Filesystem includes native name and metadata representation, lexical path handling, enumeration, namespace operations and retained handles. Environment includes process-lifetime publication, native string conversion, lookup and environment path-list parsing. Clock and entropy scope includes native inputs, result conversion, retries and failure handling. MSVC includes the search, version, path and owned environment values needed to select and invoke a discovered tool. The register retains two environment value initializers with actual boundary paths. It also retains nine stream/pointer macros for the contract of the code they expand, in addition to the two macro owners with producer witnesses.

The remaining 457 grouped declarations break down as follows. There are 251 data declarations without a witnessed boundary, 49 test helpers, 76 owners of other APIs, 18 I/O result accessors or message helpers and 63 additional declarations with no witnessed path or independent boundary decision. The other APIs include standalone floating-point parsing and bignum arithmetic, argument/exit helpers, deterministic and weighted RNG operations, and generic string-vector/list adapters. The fs path-join folding macros compose strings. They do not themselves acquire directory authority. The scope is a source review decision over this graph. The producer documents partial expression coverage. A new target, root, source contract or resolved call can change these counts. Spawn, pipe management and wait belong to #7469. Raw runtime declarations are reviewed by their own qualified owner under #7464.

For example, the following query returns the 89 public unsafe owners still without a row, with the Linux and Windows witness or availability cells.

```sh
awk -F '\t' '$2 == "unsafe" && $3 == "unreviewed" {print $1, $4, $5}' tools/stdlib-safety-audit/io-fs-env-os-scope.tsv
```

## Evidence and open contracts

The 183 added rows cover 95 unsafe and 88 ordinary owners. They add 482 distinct owner/risk pairs to the original 321. Of the new pairs, 29 have both references, 72 have only a positive reference, one has only an adversarial reference and 380 have neither. The 54 distinct references comprise 46 individual fixture lines and eight named inline tests. Ninety-four new owners have no reference for any risk. Their rows record the reviewed interface, the implementation's behavior and the remaining obligation. A native success for a wrapper supplies evidence only for the path and risk that the case observes.

| Subsystem | New pairs | With both witnesses | Outstanding obligations exemplified by the review |
| --- | ---: | ---: | --- |
| io / io_core | 134 | 12 | Handle identity through slot reuse, concurrent publication, descriptor narrowing, partial writes and Win32 close status |
| fs | 96 | 6 | Path representation, metadata consistency across repeated probes, native enumeration bounds and directory type on existing-entry success |
| Rooted facade / Linux / Windows | 139 | 2 | Callback and handle lifetime, native structure layout, resolution under namespace changes, durability and separate close outcomes |
| env | 27 | 2 | Lifetime of interior pointers, immutable Linux tables and acquisition and release of the Windows snapshot |
| time / random / crypto_random | 46 | 4 | Host error and interruption paths, target clock ABI, bounded progress and release of the BCrypt module after the final call |
| msvc | 40 | 3 | Candidate replacement between probe and use, bounds on numeric version segments, environment lifetime and native configured discovery |

The Linux fixture reads five bytes with an eight-byte streaming request and checks the subsequent EOF independently. It acquires a rooted reader, renames the entry, confirms a matching length and a typed length mismatch, checks a short read leaves a guard byte intact, cancels a rewind and verifies the next successful rewind by reading again. It separately checks successful and missing-path status after rename and removal. The portable fixture checks every byte of an interior wipe and its adjacent guards, accepted and rejected environment fields, clock conversion and error sentinels, lexical path admission and MSVC target/version comparisons. Neither a lexical path check nor a metadata lookup establishes retained directory identity. [Retained reader fixture](../../tests/integration/fs_io_retained_reader.tl) · [Portable value fixture](../../tests/integration/os_boundary_values.tl)

Two remaining gaps concern the meaning of successful results. On an existing entry, `fs/try-mkdir-if-missing` accepts the already-exists status without a separate directory-kind check. For regular files, `fs/try-file-metadata` obtains kind, size status and size in separate probes. The rows retain both postcondition gaps. Windows read/write and close assertions in the earlier reader fixture describe a Windows execution that still needs a native receipt. The Linux tests of clock arithmetic and injected crypto errors exercise shared logic only. [Filesystem implementation](../../stdlib/fs.tl) · [Windows fixture](../../tests/integration/fs_rooted_windows_reader_prefix.tl)

## Producer coverage

The eleven grouped module names have zero generated declarations in their own namespaces. Each target has 102 generated collection/equality owners with expansion-site paths in these files. The qualified generator families own their pins. Every new row matched a source declaration with all three provenance fields equal to `-` in every observing profile. No new identity shard was required. The previously documented missing vector specialization with imported element `fs_rooted.File` belongs to the collection producer. It does not create an I/O owner. [Identity schema and root coverage](README.md)

One relevant standalone module is absent from both checkpoint graphs. A separate observer run with only `(import stdlib.io_caller_result)` and a trivial entry returned the same nine qualified declarations on Linux and Windows at mask zero. They comprise one struct, six production API functions and two test helpers. `read-file-or-result` and `read-file-or-result-string` each have an unsafe-declaration path. The borrowed and owned constructors determine which storage the result carries, and the two predicates inspect the discriminator. Thus a root extension has **two witnessed wrapper contracts plus two ownership constructors** to reconcile beyond the register. None of the nine has been inserted into the checkpoint ledger. The two native filesystem backends, by comparison, already have declarations on their respective targets. Named cleanup hooks can run at lexical cleanup without producing a separate qualified function row. [Caller-result module](../../stdlib/io_caller_result.tl) · [Checkpoint roots](roots.tl)

## Verification

The canonical stage3 Linux default shard ran the two new fixtures and `stdlib_io` with prebuilt stdlib enabled. The native archive resolver selected the matching stage3 libstdlib.a for both new assemblies. All three returned 42 and all 187 codegen expectations passed. Peak memory was 2,429,366,272 bytes under the 6 GiB cap. Eight named Linux inline cases passed across I/O handles, fs, env, time, random, the injected crypto driver, MSVC toolset lookup and SDK scan. The portable fixture and the original Windows reader fixture compiled and assembled to Windows x86-64 COFF. Both new fixtures passed stage3 formatting and Linux lint, the portable fixture passed Windows-target lint, and the integration manifest validated.

The checkpoint verifier accepted the new row/evidence projection on each of the 32 individual graphs and their union. An independent all-shard uniqueness check covered owners, owner/risk pairs and identity pins. Five isolated mutations failed as expected for duplicate owner, duplicate risk, wrong effect, missing owner and a source declaration acquiring unreviewed generator metadata. The executable evidence rules from `72246344d` accepted all 482 new pairs and rejected two different lines belonging to one assertion as opposing witnesses. The original 101-row integration unit and its outstanding evidence corrections are separate. [Original review](io-fs-env-os-review.md)

A fresh stage3 replay covered all 128 configurations under the 2 GiB ledger cap. The run saved the 64 completed Linux observations and their 16 representative graphs at the target boundary, then ran the 64 Windows configurations and the cross-target join. The verifier decoded every profile, compared the policy projection and passed its synthetic drift suite. An independent projection replaced only the 183 unreviewed coverage records with the new contracts and risks in sorted proof order. The regenerated ledger matched that projection byte for byte, SHA-256 `77bba5222911eb68cf2afe69dc2c48184e1189b6d193f805f6ef19cfb5059d1b`. Shared generated output was confined to the replay checkout so the shards can be applied independently.

To replay the fixture selection with the converged stage3 and its matching sysroot, run the following command from the repository root. Regenerate the shared ledger in a disposable copy when integrating these inputs.

```sh
export TYPELISP_BIN=/path/to/stage3
export TYPELISP_INTEGRATION_LOCAL_CHANGED_FILES='tests/integration/fs_io_retained_reader.tl tests/integration/os_boundary_values.tl tests/integration/stdlib_io.tl'
scripts/verify-integration.sh --shard default
```

The Windows random-provider source moved from `LoadLibraryA` to an absolute
UTF-16 System32 path passed to `LoadLibraryExW`. The loader row now covers
`windows-load-system-library`. That row and `windows-random-step` stay blocked
under #7468 pending evidence for the updated ABI and the path-verification and
release branches. The other new path-verification helpers remain unreviewed.
The existing evidence selectors are retained.

At registry revision `223609e05`, the register retires the free-slot search
and cursor release helpers and adds four unreviewed owners for slot
acquisition, state publication, table readiness and reading a claimed slot.
The counts above describe the earlier checkpoint. The retained-reader fixture
now reaches the locked read through the public API. The raw read wrappers
and occupancy predicates need their own runtime witnesses. Independent
clients exercise concurrent first opens, writes, reads, closes and missing
opens in `io_registry_parallel.tl`. Those observations leave original file
identity across slot reuse and cached-buffer lifetime open under #7468.

The [current replay review](io-os-contract-review.md) reconciles this
historical register against the current owner IDs and records the remaining
obligations by target.
