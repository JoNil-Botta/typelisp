# Freestanding Linux x86-64 linking

On a Linux host, a non-debug Linux x86-64 executable build with no native
libraries, library search directories or linker arguments uses the TypeLisp
static linker. The input is the compiler's assembled ELF64 object, optionally
followed by the single stdlib archive recorded by stdlib interface hydration.
Source `build`, `run` and callers of the same build driver use this route.
Debug/backtrace builds, other archive lists, native link declarations and
cross-host builds use their existing tool bindings. A closed package records
the internal linker identity in its freshness transcript. If a reader or
layout capacity is exceeded, the driver invokes the configured external
linker and records that tool for package freshness. Invalid ELF, unresolved
symbols, relocation errors and publication failures end the build.

The entry is the global definition of `_tl_start`. The compiler's entry and
syscall runtime keep ownership of argv, TLS setup and exit. The output is a
little-endian x86-64 `ET_EXEC` based at 0x400000. It maps the ELF headers,
a GNU build-ID note and constant data read-only, code read/execute, and
initialized and zero-filled data read/write on distinct 4 KiB pages. The
stack is non-executable. A zero-initialized local-exec template uses
`PT_TLS` and `R_X86_64_TPOFF32`. The rounded template must fit in the 4080
bytes preceding the runtime thread pointer, with at most 16-byte alignment.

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
destination after a successful write and close. The GNU note contains the
content ID introduced in #10221, SHA-256 of the complete file with its
32-byte descriptor zeroed. The writer patches only the descriptor in the
serialized image. Before publication the build-ID verifier locates the note
through the section-name table and the matching read-only `PT_NOTE`, then
recomputes the digest from immutable bytes using a constant-size zero buffer.

The #7446 v1 transcript codec accepts caller-supplied canonical manifest and
resolved-profile bytes. In order it hashes the length-framed ASCII domain
`typelisp-elf-build-id`, the schema integer 1, the length-framed manifest and
profile, and the length-framed image with its descriptor zeroed. All lengths
and the schema number use unsigned 64-bit little-endian encoding. The static
route uses the content ID until #7037 supplies authoritative semantic bytes.
The codec and verifier currently support the owned static `ET_EXEC` row over
an in-memory image. Replayable-source validation and the other final output
kinds remain open.

Run `scripts/ci-verify.sh --gates stage2-static-elf-link` for public build/run
coverage, GNU execution parity, TLS, abort diagnostics, determinism, build-ID
verification and failure-before-publication checks.
