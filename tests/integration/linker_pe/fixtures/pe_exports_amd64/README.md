# AMD64 DLL export fixtures

Inputs and the oracle view for `tests/integration/linker_pe/export_cases.tl`
(#7125, #7126). The test needs no LLVM tool: it compares the export directory
it reads back in process with the checked-in `llvm-readobj` view.

- `exports.bin`: `src/exports.s.in` assembled by clang 23.1.5.

  ```text
  cp src/exports.s.in exports.s
  clang --target=x86_64-pc-windows-msvc -c exports.s -o exports.bin
  ```

- `exports.def`: the bounded `.def` source of the fixture DLL.

- `llvm-readobj-coff-exports.txt`: `llvm-readobj --coff-exports` (LLVM
  23.1.5) of the `sample.dll` the test links (it writes the image to its
  scratch directory before checking it), without the `File:` line.

  ```text
  llvm-readobj --coff-exports sample.dll | grep -v '^File: ' | sed '1{/^$/d}'
  ```

  Regenerate it only when the fixture inputs or the export directory layout
  change, and check that `llvm-objdump -p` agrees.
