# AMD64 import library oracle (#7127)

`llvm-dlltool.lib.in` is LLVM 23.1.5 `llvm-dlltool -m i386:x86-64 -d
example.def -l llvm-dlltool.lib` (`llvm-lib /machine:x64 /def:example.def`
writes the same bytes). `src/linker_coff_import_library_tests.tl` writes the
same export table with `linker_coff_import_library` and compares member
names, member payloads and the index symbol set with it. Named imports differ
only in the short member's hint: LLVM writes the DEF ordinal there; this
writer writes the export's position in the sorted name table. The
`stage2-coff-import-lib-oracle` gate (`scripts/verify-coff-import-lib.sh`) also
checks that `tools/coff-import-lib` rejects `example.def`'s `CONSTANT` with the
`.def` reader's diagnostic (#7223), and compares its output for the rest of the
file with the installed `llvm-dlltool` through `llvm-readobj`, `llvm-nm` and
`llvm-ar`.

| Artifact | SHA-256 |
| --- | --- |
| llvm-dlltool.lib.in | `8375af368b2aba3c71d612c8055849394ad235d8dd4065b6ef3e8b2d6b49271f` |
| example.def | `2024dc9db4b30c4fd3b449b569d3328082c16f91c27e14f4707c0eeb6e97f0c1` |
