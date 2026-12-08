# AMD64 Microsoft library fixtures

Archives and assembly sources carry a `.in` suffix so the repository's
`*.lib` and `*.s` ignore rules do not shadow them; the commands below write
the unsuffixed names.

Libraries read by `linker_coff_library_reader` (#7244) and linked lazily by
`tests/integration/linker_pe/object_cases.tl`. Normal tests embed these bytes
and need no Microsoft or LLVM tool. Sources are in `src/` (`*.s.in` and
`kernel32.def`).

- `lazy.lib.in` (llvm-ar, LLVM 23.1.5, `--format=coff`): both `/` linker
  members, a `//` longnames member for `answer_provider_member.obj`, and two
  members both named `second.obj` with odd payload sizes (287 and 321 bytes).
  The first defines `lib_second`; the second defines `lib_second` and
  `lib_unused_odd` and is never demanded.

  ```text
  clang --target=x86_64-pc-windows-msvc -c answer.s -o answer_provider_member.obj
  clang --target=x86_64-pc-windows-msvc -c second-a.s -o a/second.obj
  clang --target=x86_64-pc-windows-msvc -c second-b.s -o b/second.obj
  cp answer_provider_member.obj a/
  (cd a && llvm-ar --format=coff qcD ../lazy.lib answer_provider_member.obj second.obj)
  (cd b && llvm-ar --format=coff qsD ../lazy.lib second.obj)
  ```

- `kernel32-imports.lib.in` (`llvm-dlltool -m i386:x86-64 -d kernel32.def -l
  kernel32-imports.lib`, LLVM 23.1.5): the import descriptor, null import
  descriptor and null thunk, then short imports for `ExitProcess` and
  `GetTickCount`.
- `lazy-start.bin`: `clang --target=x86_64-pc-windows-msvc -c start.s`; its
  entry calls `lib_answer` and `ExitProcess`.
- `descriptor-user.bin`: `clang --target=x86_64-pc-windows-msvc -c
  descriptor-user.s`; it demands `__NULL_IMPORT_DESCRIPTOR`, which only a
  long-format import member defines.
- `msvc-volatileaccessu.lib.in`: `c/um/x64/volatileaccessu.lib`, unchanged, from
  [Microsoft.Windows.SDK.CPP.x64 10.0.28000.2705](https://www.nuget.org/packages/Microsoft.Windows.SDK.CPP.x64/10.0.28000.2705)
  (`unzip -p <package> c/um/x64/volatileaccessu.lib`). It is Microsoft
  `lib.exe` output: both linker members, `//` longnames holding build paths,
  `-1` header dates, and an MSVC C member and a MASM member.

| Artifact | SHA-256 |
| --- | --- |
| lazy.lib.in | `9e1c06cc646147435651ab699ee938a70e7e0606384ac0ea52d1429cbe7bb9bc` |
| kernel32-imports.lib.in | `fb4e7e70fe5815e1eaa243b7725b5fae4ac1a34518f8a4c23c7e2c42d85e6d27` |
| lazy-start.bin | `6d11bc0c193b3d39ff248837808d1fb0b20682f9e54f75e66858c1c380c1daef` |
| descriptor-user.bin | `2089eae6be7ca802d095528f3bfd2a6b4154e7fdca527b6946d9cc941d669544` |
| msvc-volatileaccessu.lib.in | `dbc65d3519c5d4aabc122ae3d1f7f6a24331f63a243e77a38d3bb59326841954` |
