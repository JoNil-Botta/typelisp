# Win64 PE image with imports and base relocations

Data fixtures for `src/linker_pe_image_tests.tl`. The test links the inputs
in memory with TypeLisp's PE linker and a dynamic base (`reloc.Dynamic`),
then compares the image with `dynamic.exe.in` byte for byte, so it needs no
LLVM tool. Files carry a `.in` suffix so the repository's `*.obj`, `*.lib`,
`*.exe` and `*.s` ignore rules do not shadow them.

Inputs (LLVM 23.1.5):

- `start.obj.in`: `clang --target=x86_64-pc-windows-msvc -c start.s`
  (`src/start.s.in`). The entry calls a code import through its thunk and
  reads data, const, ordinal and literal `__imp_` imports. `.data` holds
  ADDR64 sites at page offsets 0x000, 0x008 (to itself), 0x010 (an import
  slot), 0xff8 and, on the next page, 0x000; `.rdata` holds one more.
- `example.lib.in`: `llvm-dlltool -m i386:x86-64 -d example.def -l
  example.lib` (`src/example.def`): a named code import, an ordinal-only
  (`@7 NONAME`), a `DATA` and a `CONSTANT` import from `example.dll`.
- `kernel32-upper.lib.in`: the same tool over `src/kernel32-upper.def`.
  It names `KERNEL32.DLL`; its `GetTickCount` and the built-in
  `ExitProcess` share one ASCII-folded `kernel32.dll` descriptor.

Golden output:

- `dynamic.exe.in`: the linked image.
- `dynamic.exe.readobj`: reference only, never read by a test:
  `llvm-readobj --file-headers --coff-imports --coff-basereloc dynamic.exe`
  (LLVM 23.1.5, `File:` line shortened).

To regenerate the golden after an intended layout change, run this program
from the repository root with `typelisp run regen.tl --stdlib-root stdlib
--stdlib-root src`, then refresh the reference dump:

```lisp
(import linker_pe_image_tests as t)
(import linker_pe_base_reloc as reloc)
(import stdlib.io)
(import stdlib.byte_buf as buf)

(define (main) : i64
  (match (t.link (reloc.Dynamic))
    [(Ok l)
      (io.write-file
        "tests/fixtures/pe-image/dynamic.exe.in"
        (buf.as-bytes (& l.image.bytes)))
      0]
    [(Err why) (io.println "{}" why) 1]))
```
