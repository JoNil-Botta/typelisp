# Compiler architecture

This is the current design entry point, open to evidence-backed improvement.
[README](../README.md) defines the native, self-hosted, dependency-free,
arena/ownership and SPMD direction; [SPEC](../SPEC.md) defines semantics.
Before changing compiler structure or a shared interface, read the affected
records below and the [testing contract](../src/TESTING.md).

## Pipeline and boundaries

The lexer/reader and parser produce `AstProgram`. The loader resolves source
identities and imports; macro expansion can produce more declarations and
imports. Typechecking supplies checked expression and ownership facts.
Source literal and runtime text-include admission share the checked stdlib
UTF-8 decoder; ordinary runtime byte strings keep their byte semantics.
Lowering produces typed three-address IR, optimization transforms that IR,
and the backend emits native code for the selected target. A local whose
address is taken is memory, not a value, so no pass may forward a fact through
a store or call that writes it; the `stage2-addr-taken-matrix` gate runs every
program of `tests/addr-taken-matrix/` at `--opt-level 0`, 1, 2 and s and fails
when the four exit codes disagree or differ from the program's declared exit
([#8190](https://github.com/JoNil-Botta/typelisp/issues/8190)).
CLI, package,
batch and LSP services orchestrate these stages.

Debug lowering keeps source bindings next to the IR in the lowering job. A
binding has a distinct ID, its source spelling, a node ID in the debug type
graph, a lexical scope ID, and a declaration location. The location includes
the source path ID and a parser span. Parameter and match declarations use
the function or arm body span when the AST has no separate binder span.
Parameters also record their source index. Scope rows identify functions,
lambdas, lets and catch-all match arms, and link each nested scope to its
parent. A sequential let introduces each name after its initializer, so a
shadowing name gets its own ID even when its spelling matches an outer name.

The debug sidecar records observations at lowered block and instruction
boundaries. It distinguishes a value from the address of its storage and
records a second observation when parameter lowering materializes an
incoming value in inline storage. Match aliases can name the same IR value.
A direct move-only let initializer can mark its source as moved. Scope exit
ends the lifetime of the names declared there. Consumers may show a binding
only where they can establish that the binding holds the reported value.
The observation itself supplies no proof across control-flow edges or
intervening writes.

The compiler carries the sidecar separately from executable instructions.
Its IDs, spellings and type references survive function scratch rewind and
IR replacement. `compile --debug --dump-ir --opt-level 0` prints observations
whose block and instruction boundary exist in the dumped function. Source
scopes and bindings survive even when lowering discards their blocks.
Optimized dumps retain source records and report locations as unknown, since
optimizer and register allocator coordinates have different meanings.
Ordinary compilation performs no binding census and allocates no binding
journal.

`compiler_backend` drives emission and imports the helpers below;
division planning comes through `compiler_backend_scalar`. The imports are
acyclic and rooted at it. `compiler_backend_state` holds shared state and
`compiler_backend_div_magic` plans constant division, without backend imports.
`compiler_backend_operands` builds on state, `compiler_backend_program_facts`
on operands, `compiler_backend_program_data` owns program literals,
globals and runtime plans. ELF, COFF and native TLCI image assembly share
[`mir-object-populate-reader!`](../src/compiler_x64_mir_object.tl).
It installs target debug records, parses any residual assembly, emits typed
functions, completes Windows CodeView records and then emits static data
directly. This order makes references from both code paths visible to literal
pruning. Generated TLCI entries are C exports and still require the residual
parser (`compiler_linux_asm_reader.parse-final!`) until the backend can emit
those entries and their ABI adapters directly (#7055, #11277).
The target assemblers share x86-64 instruction encoding,
section layout and symbol resolution, then serialize ELF or COFF. PIC and
native TLCI images consume the resolved section and relocation facts from
the same assembler. `compiler_backend_peephole` owns post-emission
passes, `compiler_outline_miner` the repeated-run miner its outliner uses,
`compiler_backend_simd` AVX2/AVX-512, `compiler_backend_scalar`
scalar, frame-slot and cast, and `compiler_backend_calls`
call and switch emission; all four use operands and program facts, scalar
adds division planning, calls adds peephole, SIMD and scalar.

The peephole producer feeds surviving instructions to
[`compiler_backend_frame`](../src/compiler_backend_frame.tl) after pair and
register forwarding. Only a label matching the next committed frame starts
collection. The batch owns candidate indices and read facts. Each function
boundary and the end of the batch finalize the live mask before RMW folding.
Only the metadata cursor crosses a batch rewind. IPRA still uses the function
boundaries and surviving records.

At `-O1`, executable emission with a MIR sink flushes outstanding fallback
functions and closure adapters through the record passes before appending
the final buffer directly. This includes debug and CRT builds. Shared objects,
runtime archive builds, users of the prebuilt runtime and assembly output
keep their existing passes. The shared C entry, trailers, copy thunks,
runtime and startup must have no stack-entry markers or decrements requiring
probe expansion. Keep variable-size frames on the function path. Win64 still
lowers unwind directives once on the same stream so the final ranges share
its unwind records and COMDAT associations.
The output arena owns the appended bytes before emission scratch is released.

The embedded TLCI catalog decodes only the prelude surface or requested
native macro images, sharing one immutable Huffman model. Multi-entry batches
retain the surface in the driver arena under the
[batch lifetime contract](compiler-invariants.md#architecture). Source admission,
per-pass native mappings and generation-checked handles remain independent.

Compilation deduplicates the import graph for one whole program per executable.
For Linux shared objects, program emission resolves reachable calls and function
references through the backend symbol index. A reference to the freestanding
`tl_thread_init` initializer is a compile error because the host owns the
thread pointer. Host-created threads can enter the shared object.
Package dependencies can be compiled into archives. Batch and LSP paths reuse
session state only within its owner and invalidation contracts.
Prebuilt `.tli` interfaces, their `.tlci` companion and the archive layout are
specified in [prebuilt module interfaces](../docs/prebuilt-module-interfaces.md).
File and package loads share module-identity validation and typed loader
diagnostics under the [loader contract](compiler-invariants.md#cli).
A load reports every independent failure in one pass: a malformed import is
re-parsed with the recovery parser (within the normal error budget) and kept as
incomplete, and an unresolved or missing import is diagnosed at its
`(import ...)` form and skipped. The load then fails with its last diagnostic
(a fatal error still wins and is appended last), and the session keeps all of
them, in traversal order and de-duplicated, for the consumer of that failure:
taking them with the returned diagnostic yields the list only when it ends with
that diagnostic, and always clears it. `check` reports the whole list; the
driver reports the earlier ones before the caller reports the returned one, so
nothing partial is lowered. A recovered program never enters the
parsed-program cache.
Standalone backend target source helpers use the same executable prelude loader and
retain declaration paths with their logical module column. Their borrowed
`CompilerLowerRequest` carries roots, cfg names, session and executable policy; the
[source-request contract](compiler-invariants.md#standalone-source-context)
defines reset and nested-job ownership.
Declaration-macro splice deduplication also includes the owning module;
its scope and regression witnesses are recorded in the
[detailed macro invariants](compiler-invariants.md#architecture).

Dependency prefix reuse authenticates each semantic declaration by its admitted
fragment or embedded stdlib source. The reused prefix ends before the first
entry-owned body or source expression still requiring macro expansion; that
declaration and everything after it take the ordinary walks. See the
[prefix admission invariant](compiler-invariants.md#architecture).

Generated macro commits refresh selected aliases through the existing
module/import event index and symbol map before the next expansion context is
published; see the [import invariants](compiler-invariants.md#architecture).

Fresh function-only splices may carry the expansion module's cached local
view across top-environment changes. The first carry owns the old overlay;
later carries add only the new top bindings and local rows. Its bindings and continued name map belong
to the persistent environment-store owner; scratch generations cannot own
either. The [macro invariants](compiler-invariants.md#architecture) define the
conservative rebuild boundary and pending-alias invalidation.

The parser preserves body-sequence list positions through macro expansion,
including a lone splice in a body stored as one AST expression. The
[body representation contract](compiler-invariants.md#architecture) records
the singleton `Begin` rule alongside the `While` body-list contract.

The pure [native-link v1 contract](native-link-v1.md) owns ordered native input
events, provenance and resolved profiles. Its admission, canonical codec and
closed capability rows govern the closed Linux executable route and provide
the built-in Windows providers to the PE resolver. #7421–#7424 and #7368
track broader producers and adapters. Operational bindings remain separate.

| Shared fact | Canonical implementation | Consumer obligation |
| --- | --- | --- |
| Syntax and pooled AST nodes | [parser](../src/compiler_parse_core.tl), [AST model](../src/compiler_ast_types.tl) | Reuse parsing and `ast-expr-child-ids`/`ast-expr-children`; carry the node's owner. |
| Source/import identity | [loader](../src/compiler_load.tl) | Reuse its resolver and parsed surface facts; a surface is not a complete expanded or checked program. |
| Checked expressions and ownership | [typechecker](../src/compiler_typecheck_core.tl), [public entry points](../src/compiler_typecheck_api.tl) | Use context-owned facts; invalidate them when their semantic inputs or owners change. |
| Lowering storage exposure | [lowering](../src/compiler_lower.tl) | Census the expanded function before emitting its body; seed the existing address map by lexical binding, including addresses later in source order. Each lambda owns its census. Reuse the required loop traversal for the exact quick summary, with the standalone fallback on incomplete analysis. Missing or invalidated facts remain conservative. |
| Tail-call argument storage | [lowering](../src/compiler_lower.tl) | Inspect effective arguments against formal types and prove storage survives frame release; preserve the [lowering invariants](compiler-invariants.md). |
| Native Git checkout collisions | [index](../src/git_checkout_collision_core.tl) and [fixture](../src/git_checkout_collision_tests.tl) | Pass admitted components with their portable key lengths and use the returned parent handles to descend. Freeze the builder after the complete walk succeeds. |
| Git checkout inventory v1 | [codec](../src/git_checkout_inventory_core.tl) and [shared goldens](../src/git_checkout_inventory_tests.tl) | Use the single Git-tree preorder encoding for both host Git and native checkout. Keep materialization authority and planner metadata in the native plan. |
| Shared IR and operands | [IR model](../src/compiler_ir_types.tl) | Extend `compiler-ir-instr-visit-uses`, `compiler-ir-instr-map` and related operand helpers instead of copying full-variant walkers. |
| SSA rename state | [optimizer](../src/compiler_optimize.tl) | Index block/phi lookup, restore per-variable definitions along the dominator path, and capture only requested predecessor-edge values under the [SSA contract](compiler-invariants.md#ssa-renaming). |
| Post-regalloc stack facts | [typed boundary](../src/compiler_stack_traffic.tl), [existing CFG](../src/compiler_liveness.tl) | #7236 supplies ownership and source regions; #7294 consumes ordered same-home write/read witnesses before the next header visit. SCC access counts are a separate inventory. Keep classification separate from warning policy under the [SPMD contract](compiler-invariants.md). |
| Target predicates | [target cfg builder](../src/compiler_target_cfg_core.tl) | Use the shared target presets and [target dispatch guard](../scripts/check-codegen-target-dispatch.sh). |
| Immutable literal storage | [backend literal records](../src/compiler_backend.tl) | Final assembly consumes the owned payload/label/header plan; preserve the [emission lifetime contract](compiler-invariants.md#architecture). |
| Calling conventions and C entries | [ABI facts](../src/compiler_abi.tl), [backend](../src/compiler_backend.tl) | Preserve the distinction between Internal bodies and Platform entries; both output routes share the lowered-signature forwarding plan and the [ABI invariants](compiler-invariants.md#architecture). |
| Relocatable object sections | [object image](../src/compiler_object.tl), [section layout](../src/compiler_object_layout.tl) | Symbols and relocations carry image-local IDs. Targets declare names, format attributes, alignment and storage. Builders order sections by order class and ID. Both targets declare empty base sections and Windows attaches optional metadata when it has payload. Serializers validate the declarations before assigning file indices. |
| ELF relocatable input syntax | [ELF reader](../src/linker_elf_object_reader.tl) | Preserve the input/content owner, physical IDs and borrowed spans under the [input contract](compiler-invariants.md#elf-relocatable-object-input); #7101 owns admission and linking policy. |
| ELF shared-object metadata | [DSO reader](../src/linker_elf_dso_reader.tl) | Translate dynamic addresses through unique file-backed load extents, preserve input ownership and version identities under the [DSO contract](compiler-invariants.md#elf-shared-object-metadata); #8293/#7101 own provider selection and resolution. |
| AMD64 short import syntax | [COFF import reader](../src/linker_coff_import_reader.tl) | Preserve physical archive member IDs, original spellings and literal IAT symbols under the [import contract](compiler-invariants.md#coff-short-import-input); #7102 owns selection and #7175 owns PE import layout. |
| Microsoft AMD64 libraries | [COFF library reader](../src/linker_coff_library_reader.tl) | Validate both `/` linker members and `//` longnames on the [archive core](../src/linker_archive_core.tl); keep physical member order and identity; classify each loaded member from its own bytes as an ordinary/bigobj object, short import, or exact long-format import descriptor, null descriptor or null thunk. The PE resolver loads members only on demand and refuses long-format import members because it builds import directories from short imports. |

Closed Win64 executables, debug or not, use `typelisp-static-pe-v1` on either host
through the ordinary build/run driver. The [PE linker's](../src/linker_pe_static.tl) process ABI uses the compiler's
`_tl_start` entry, console subsystem, 256 MiB stack reserve and fixed image base.
The driver selects a target linker for declared native controls.
A live external outside the built-in Win32 providers and supplied archives
also requires the host linker. Package freshness records that tool on fallback.

The [COFF adapter](../src/linker_pe_input.tl) translates physical symbol slots
and auxiliary section records into the shared static graph. Archive index
entries identify physical members. Live edges trigger extraction, COMDAT
associations retain the owner's metadata, and stable subsection order preserves
the compiler's table boundaries. The [COFF symbol policy](../src/linker_coff_resolve_core.tl)
makes the link-wide decisions lld-link makes: COMDAT winners for every
selection (NEWEST fails closed), weak-external and `/ALTERNATENAME` aliases,
`/INCLUDE` roots, `/FAILIFMISMATCH` pairs and `/DEFAULTLIB` suppression.
`scripts/verify-coff-resolution-policy.sh` compares both linkers case by case. Selected SDK short imports and the freestanding
provider list produce named or ordinal IAT slots. Direct calls use RIP-relative
thunks. The built-in providers are available without an SDK.

The [ELF linker](../src/linker_elf_static.tl) uses `typelisp-static-elf-v1`
for closed Linux executables, debug or not, on either host. It admits an object
and at most one indexed GNU archive. The driver admits a hydrated stdlib
archive on both hosts and one package graph archive when cross-building
from Windows. Declared native controls and other archive combinations use
the external linker route. Both static routes
assemble the target object in-process and publish through the normal build
artifact transaction.

For a freestanding Linux executable using the prebuilt stdlib, the default
runtime comes from `tl_runtime.o` in `libstdlib.a`. The sysroot builder runs
the executable peepholes once and gives each helper its own section for
linker garbage collection. The entry object keeps argc, argv, envp and the
program's local abort sites. It references the runtime's TLS and public
allocator symbols just like a library object. Source builds, Windows, CRT
and shared-object entries, and recipes with instrumentation or other
non-default features keep the runtime in the entry object.
Assembly link helpers recognize a reference to `tl_oom_abort` without a local
definition. Inline allocators reference this handler directly, including
those emitted by published seeds. A consumer of the runtime member declares
the same dependency with `.extern`, even when user code imports no modules.

The [sysroot resolver](../src/tli_cli_core.tl) resolves the requested target
before opening a TLI catalog. In automatic mode an absent foreign target
directory leaves the source loader active. A present target directory still
goes through bundle validation. Build workers receive the invocation's
sysroot options and compiler image path. Package runtime fingerprints record
whether hydration supplied prebuilt stdlib and include the selected TLI
digest when it did. The producer identity binds the embedded source in the
compiler, and source input records cover package build inputs.
See [cross-compilation commands](packages.md#cross-compilation).

The PE linker accepts section-number references to `.pdata` and rejects incoming
address and section-offset relocations because sorting can move their target row.
[Windows resources](../src/linker_pe_resources.tl) from compiled `.res` inputs
(recognized by their empty first header, as link.exe does) and from the
`.rsrc`/`.rsrc$01` trees of live objects, whose data entries relocate into
their payload sections, form one Type/Name/Language graph. A duplicate key
fails with every source; no input takes precedence. The merged tree replaces
the inputs as the image's only `.rsrc` contribution in lld-link's layout, with
zero timestamps and the inputs' code pages. The link's
[manifest request](../src/linker_pe_manifest.tl) adds one more input: no
manifest, the default (`asInvoker` and the UTF-8 code page), or supplied bytes
(at most 64 KiB of UTF-8 with no document type or entity declaration), as
RT_MANIFEST 1 for an executable or 2 for a DLL in language 1033. A same-key
input resource is a duplicate. Executables get the default, which the host
linker route receives as the same `.res` file. No resource compiler,
converter or manifest tool runs. After relocation the linker sorts runtime functions and re-reads the image's
headers, mapped extents, imports, unwind records, resource directory and static
TLS template, index and callbacks. The fixed-base profile sets NX compatibility
and strips base relocations. The driver writes the verified bytes into its
private staging path before atomic replacement. The
[PE linker gate](../scripts/verify-static-pe-link.sh) inspects published images
with LLVM and executes its fixtures on Windows.

The private PE oracle's `--codeview-lines OBJECT IMAGE [ARCHIVE ...]` mode
retains admitted objects and reports their
[C13 line records](../src/linker_pe_codeview.tl) as tab-separated file,
contribution and line records. String and checksum offsets
are local to each physical object or extracted archive member. The projection
uses the original code owner's selected section number and offset after layout.
Rows retain their recorded order and end at the next row or the contribution
end, so equal PCs can produce empty ranges.

The oracle's `--pdb OBJECT IMAGE PDB [ARCHIVE ...]` mode also writes a standalone
[line-level PDB](../src/linker_pe_pdb.tl). Compilands use selected physical object
identities and final section addresses. The PDB includes C13 lines and columns,
`/names`, empty TPI/IPI, and public indexes for prevailing, addressable PE symbols.
Its [MSF packer and read-back](../src/linker_pdb_msf.tl) apply the format's own
limits (4 GiB with 4 KiB blocks, u16 stream indices, one directory block map)
and validate the directory, block ownership, the active free map and stream
bytes. Admitted inputs bound memory.
The oracle writes the ordinary verified PE alongside the PDB.

A public `--debug` build for windows-x86_64 uses the same packer through
[`link-debug`](../src/linker_pe_static.tl). It reserves the CodeView debug
directory entry before layout, then binds the PDB's GUID and age 1 into an RSDS
record that names the PDB by its published basename. The driver writes the PDB
and then the image beside its staging path, and
[checks the read-back pair](../src/linker_pe_pair.tl). Publication replaces the
PDB before the image and restores the previous PDB if the image cannot follow.
Debug information alone never selects a host linker, unless the PDB passes a
format limit. A link that needs the host for native libraries, search
directories, raw arguments or such a PDB passes it `/DEBUG` and `/PDBALTPATH`.

Optimizer, backend, driver/CLI and LSP implementations consume shared IR; its
supporting import closure must not depend back on them. AST, intern/identity
and explicit standard-library support remain legitimate dependencies. The
[core IR dependency decision](../docs/compiler-core-ir-dependencies.md)
defines this first enforced boundary and its exact configuration scope.

### Native Git checkout collision index

Start an owned builder with `git-collision-new` and its limits.
`git-collision-root` and successful directory insertions issue opaque
`GitCollisionParent` handles for that builder. Callers can copy and store
them, and they stay valid as the builder's storage grows. A file insertion
returns the payload-free `FileAdded`.

The linked collision module reserves a distinct builder ID with atomic
compare-exchange, including when threads create builders concurrently.
The counter lives outside the builder arenas and never reuses IDs, so a
handle from a frozen builder or a rewound arena yields `InvalidParent` on
another builder even if the same slot is live there. Creation returns
`Overflow` if the counter is exhausted.

`git-collision-insert!` takes original component bytes and the explicit
length of the comparison key. The key can be empty or contain any byte. Two
per-directory compressed radix indexes check exact spelling and key
equality. The exact spelling takes precedence if the two checks find
different entries. Each lookup follows increasing distinguishing-bit
positions and stops at the query's terminator. This bounds lookup and
insertion work by the input component lengths, with amortized geometric
growth of the dense storage.

Conflicts return a class and the two original-component prefixes in
canonical order. Each prefix displays up to 16 bytes as ASCII `\xHH`
escapes and uses `...` to mark truncation. The planner supplies the portable
keys and uses the original spellings for materialization.

Node usage includes the root. Edge usage counts one edge per inserted
component. Original and key bytes have separate limits. Allocation usage
counts aligned array storage across all growth generations. Run insertions in
the builder's arena and keep the arena live through use of the frozen index.
Work charges a conservative bound for successful insertions,
including probes, splices, copying, and growth. A failed operation
preserves the indexes and counters. Tightening is atomic and cannot raise a
limit or lower it below current usage. `git-collision-freeze` consumes the
builder and returns an immutable index.

## Ownership and existing contracts

[Compiler state and facts](../docs/compiler-state-and-facts.md) records the
ownership, lifetime and invalidation rules for pooled nodes, intern identities
and reusable facts. Job-state isolation remains an ongoing migration in
[#5754](https://github.com/JoNil-Botta/typelisp/issues/5754) and
[#5756](https://github.com/JoNil-Botta/typelisp/issues/5756). Serial compatibility
adapters do not make an ambient owner safe for a value from another job.
Borrow-conflict read forms retain unchanged source IDs and build changed
payloads in that same owner, under the linked expression/fact contract.

Final macro detachment may retire source provenance before copying: it clears
source span slots for forwarding IDs, while the shared AST traversal rebuilds
destination provenance from wrapper rows. Other compactions preserve their
source; see the [AST ownership invariants](compiler-invariants.md#architecture).

Lifetime diagnostics and IR rendering share the validated syntax-name boundary
with explicit macro-spelling policy; see the [rendering invariants](compiler-invariants.md#architecture).

[Native TLCI source generation](../src/compiler_tlci_native_producer.tl) reads
captured nodes and names through `TlciNativeSourceContext`. Its source owners
remain live until canonical transformer text is captured; the
[package capture boundary](compiler-invariants.md#package-assembly-routing)
defines what may cross their retirement. The producer lowers that text in
the current session and passes the generated program's pools to the MIR
object emitter. The emission arena keeps the object live through image
assembly after the backend releases its private scratch tables.

The [detailed invariants](../docs/compiler-invariants.md) retain the stage-specific
contracts, canonical APIs and regression witnesses. The
[executable template registry](../docs/compiler-x64-executable-templates.md)
covers handwritten runtime and startup code; shared machine-program
work belongs to [#7055](https://github.com/JoNil-Botta/typelisp/issues/7055) and
[#7056](https://github.com/JoNil-Botta/typelisp/issues/7056).
The Windows startup and process boundary retain the shared
[argument transport contract](compiler-invariants.md#windows-argument-transport)
through final assembly and native linking.

The Windows rooted filesystem backend uses NtCreateFile for relative acquisition
and NtSetInformationFile with FileRenameInformationEx for rename alone. This
revises the single-ntdll-import design in [#7410](https://github.com/JoNil-Botta/typelisp/issues/7410).
The Win32 rename call rejected a validated component relative to a retained
destination directory. The native call consumes that same counted name and
directory handle and reports the collision directly. Disposition still uses
SetFileInformationByHandle on the owned handle. The Windows COFF batch gate
links direct objects and forced assembly for each fixture. The rooted create-only
fixture opens a directory, creates a child, writes its payload and closes it.
Its sole ntdll import is NtCreateFile. The rooted publication fixture also
imports NtSetInformationFile and exercises rename and cleanup. A separate
standalone NtCreateFile fixture checks its external ABI.

The target boundary guard from
[#5347](https://github.com/JoNil-Botta/typelisp/issues/5347) is implemented.
[IR observability checks](../scripts/verify-ir-observability.sh) protect existing
contracts; [#7274](https://github.com/JoNil-Botta/typelisp/issues/7274) tracks the
broader pass/analysis safety contracts. Shared checked tooling facts remain the
migration in [#7110](https://github.com/JoNil-Botta/typelisp/issues/7110).
Extend these authorities instead of introducing parallel registries.

Package readers and mutation clients share the edit guard in
[package_lock_core](../src/package_lock_core.tl). The journal publication
divides abandonable preparation from replayable intent. Recovery and
publication validate both destination identities under the guard. The loader
keeps admitted manifest bytes, and dependency workers receive the associated
optional lock snapshot before dispatch. See the [package reader and recovery
protocol](packages.md) for stage ownership, conflict handling and durability.

## Architectural anti-patterns

These are not added, extended or worked around; replacing one removes it.

- In-process text serialize/re-parse round-trips: assembly, DWARF, IPRA, SWB,
  ICF or static data passed as text between compiler stages.
- New mutated process globals in `src/compiler_*.tl`; state lives in an owned
  context passed by borrow.
- Un-gated whole-function IR verification or rollback clones in production
  `-O2`; verification belongs behind `--verify-ir`.
- Fat struct copies to make a borrow, or per-instruction by-value state
  threading.
- Cryptographic hashing or eager decompression of trusted compiler-embedded
  `.rodata` or sysroot blobs.

## Evolving the design

Any worker may improve the design with evidence in its claimed task. There is
no permanent architecture owner or separate design approval. Update the
canonical implementation, every affected consumer, the relevant decisions and
executable checks together. Remove superseded paths, or name their remaining
consumers and the necessary condition for retirement.

A consequential decision records the invariant, authority, lifetime/invalidation
contract, tradeoff, validation and conditions for revisiting it. Explicitly
supersede obsolete decisions and remove contradictory current guidance. SPEC
and executable evidence take precedence over historical prose. Do not change
a rule to conceal a violation, weaken coverage or waive an unexplained
regression; cosmetic refactors do not need new decision records.

Validate semantics and resource effects through [src/TESTING.md](../src/TESTING.md)
and [required CI](../scripts/ci-verify.sh). The [performance protocol](../perf/README.md)
uses compiler and generated-code measurements. Keep disposable evidence under
`target/exp/<name>/`; measure added guard cost against the full CI budget.

## CLI

See the [command-line reference](../docs/compiler-invariants.md#cli), or run
`typelisp <command> --help` for current options.
