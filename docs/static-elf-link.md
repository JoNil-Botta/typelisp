# Freestanding Linux x86-64 linking

On a Linux host, closed Linux x86-64 source and package executables use
the TypeLisp static linker for both ordinary builds and `--debug` or `-g`.
The input is the compiler's assembled ELF64 object, optionally followed by
the single stdlib archive selected by interface hydration. Native libraries,
search directories, raw linker arguments, other archive lists and cross-host
builds use their existing tool bindings.

A closed debug link requires a compiler-produced DWARF compilation unit
in the primary object. Its manifest records `DwarfDebug` and binds the
`typelisp-freestanding-linux-x86_64-dwarf-v1` profile. A closed package
also records the internal linker and debug profile in its freshness transcript.
Explicit links select the same profile when a selected object contributes a CU.
Stripped links and links without a CU use the release profile.
Invalid inputs, unresolved symbols, relocation errors and publication failures
end the build. Debug links report reader and layout capacity failures directly.
Ordinary builds retain their configured external linker fallback on capacity.

The entry is the global definition of `_tl_start`. The compiler's entry and
syscall runtime keep ownership of argv, TLS setup and exit. The output is a
little-endian x86-64 `ET_EXEC` based at 0x400000. It maps the ELF headers,
a GNU build-ID note and constant data read-only, code read/execute, and
initialized and zero-filled data read/write on distinct 4 KiB pages. The
stack is non-executable. A zero-initialized local-exec template uses
`PT_TLS` and `R_X86_64_TPOFF32`. The rounded template must fit in the 4080
bytes preceding the runtime thread pointer, with at most 16-byte alignment.

Normally the loads are R, RX, RW. If writable storage is nonempty and all
its bytes are known zero, the linker can place RW between R and RX and emit
`.data` as `SHT_NOBITS`. Constructor arrays, relocations in writable data
and any nonzero initializer keep the ordinary layout. Each writable
contribution must also be a multiple of the TLS alignment. This keeps the
zero-length TLS file template adjacent to RW even when GNU strip ends the
load at the last non-TLS byte.

In this order RW has zero file size. Its page-aligned file offset is also
the start of the RX payload, so the two loads share no file-backed page.
Section placement, symbol values and PC-relative relocation sites keep their
virtual coordinates. Only text moves in the file, with debug and symbol
tables following its last byte. Both layouts use the same bounds, validation
and build-ID policy.

## Input contract

* The ELF object reader validates the section, symbol, relocation and group
  records. The GNU/System V archive reader validates the runtime archive and
  its index. Undefined strong symbols request indexed members. Tentative symbols
  request strong object or untyped definitions in a section or at an absolute
  address. The linker checks each candidate member’s symbols once for tentative
  requests and caches the result for its indexed names. A worklist visits
  requested hints in index order, deferring earlier hints to the next pass.
  A selected member must define the indexed name. Weak undefined references do not request a member.
* Section and symbol indices are rebased per object. Named global definitions
  outrank tentative definitions, which outrank weak definitions. Tentative
  definitions combine maximum size and alignment. The first weak definition
  and first COMDAT signature prevail. Duplicate strong definitions fail.
  A reachable undefined strong symbol fails even when the reference lies in a
  selected archive member. Unresolved weak references have value zero.
* Section selection starts at the entry and follows relocation targets and
  associated `SHF_LINK_ORDER` abort rows and allocated peers of winning
  COMDAT groups. Local symbols keep their input identity. The output groups live `tl_abort_sites` rows and resolves their
  start/stop references only when a contribution survives. Included byte-aligned mergeable strings keep their
  original bytes and offsets.
* The linker preserves one compiler-produced DWARF32 compilation unit
  in non-allocated file sections. Opt0 uses DWARF5 range and location lists.
  Optimized units use DWARF4 range pairs. The linker checks physical RELA
  targets and rewrites line sequences, CU ranges, subprograms and parameter
  locations against the selected code layout. Dead and losing COMDAT owners
  contribute no rows or DIEs. The semantic build ID covers the final debug bytes.
* The explicit linker with `-S` strips non-allocated DWARF. It decodes
  allocated x86-64 `.eh_frame` records in the shared bounded CFI codec's
  DWARF32 v1 `zR` profile. Each FDE needs a PC32 RELA to a defined code
  range in its own object. After code GC it encodes the surviving FDEs,
  merges equivalent CIEs and relocates initial PCs into the final text.
  The output frame section has eight-byte alignment in the read-only load.
* Accepted loadable data is executable or read-only `PROGBITS`, writable
  `PROGBITS`, writable `NOBITS`, and zero-initialized TLS. Section alignment
  is a power of two through 4096. The image limit is 256 MiB and the object and
  archive input limits are 512 MiB each. Fixed-width RELA fields support absolute 64-bit, unsigned and signed 32-bit,
  PC32, PLT32 and local-exec TPOFF32. A relocation must fit both the input
  field and the mathematical result width. Overlapping fields and absolute
  input symbol values above INT64_MAX are rejected. No dynamic loader is involved.
* Allocated sections with other semantics, executable stack requests,
  initialized TLS, IFUNC, GOT/dynamic relocations and relocations into NOBITS
  are outside the row. This is a compiler link path, with no general-purpose
  mixed-object CLI, archive creation, static libc, PIE, or linker scripts.

The linker checks serialized header, segment, section and table bounds before
opening the private output exclusively with executable creation permissions
subject to the process umask. The build driver atomically replaces the
destination after a successful write and close. The writer reserves the
complete GNU note during layout, then patches its 32-byte descriptor after
the image is serialized and structurally checked. Before publication the
verifier locates the note from the ELF tables and independently recomputes the
digest from the immutable image with the descriptor zeroed in the hash stream.

The v1 semantic build-ID transcript uses unsigned 64-bit little-endian lengths.
Feed SHA-256 the length 21, the ASCII bytes `typelisp-elf-build-id`, and the
schema number 1. Next come the canonical manifest document, the canonical
resolved-profile document, and the complete ELF image with its 32-byte GNU
build-ID descriptor treated as zeros. Prefix each of those three byte
sequences with its length. The linker encodes the two documents from the
admitted [native-link request](native-link-v1.md) using the v1 record codec.
Output and staging paths remain invocation data.

The typed output policy requires a content build ID for Linux x86-64 final
partial links (`ET_REL`), static executables (`ET_EXEC`), and static PIE,
PIE and shared objects (`ET_DYN`). The 48-byte allocated
`.note.gnu.build-id` section holds the sole note. `ET_EXEC` and `ET_DYN`
also have a read-only `PT_NOTE` over the same file range, and final
`ET_REL` has no program headers. Alignment is four bytes and the record
uses no internal padding. Compiler input objects and archive containers
and members use the off policy. Unsupported targets, unclassified outputs,
and incompatible build-ID policies fail closed.

Verification accepts frozen memory and a replayable sequential reader over
one immutable acquisition. Sequential consumers import
`linker_elf_static_build_id_replay`, which instantiates the same note decoder
as the frozen writer. Verification bounds the image at 256 MiB, each semantic
frame at 32 MiB, and the section and program header counts at 4096 and 256.
Section-name lookups read at most 19 bytes per referenced name. The reader
uses a 64 KiB reusable buffer and at most five sequential passes. The
freestanding static executable writer
uses the frozen adapter. Partial-link and `ET_DYN` coverage uses synthetic
images. Staged-file publication integration belongs to #7642.

Run `scripts/ci-verify.sh --gates stage2-static-elf-link` for public build/run
coverage, GNU execution parity, TLS, abort diagnostics, determinism, build-ID
verification and failure-before-publication checks.
