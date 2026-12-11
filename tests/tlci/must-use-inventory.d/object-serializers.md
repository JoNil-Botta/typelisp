## Object, unwind and machine-check serializers (#7605)

Mark 21 declarations at `dc553b0d6b`. Each carries an `Err` from object
serialization, unwind-table encoding or decoding, instruction encoding checks,
final ELF symbol-table construction or Windows batch artifact selection, so a
discard could pass on an incomplete or invalid artifact. A serializer `Err`
stays fatal and is never read as permission to fall back to assembly. The
assembly serializer `ResultCompilerObjectAsm` and the COFF layout carrier
`ResultCompilerObjectCoffLayout` named in #7605 no longer exist.

`compiler-object-check-must-use-inventory!` in
[`src/compiler_object_must_use_tests.tl`](../../../src/compiler_object_must_use_tests.tl)
parses the eight modules below and holds the marked and excluded names. It
fails when a listed declaration loses or gains `(:must-use)`, when a listed
declaration disappears, and when a marked declaration or an enum with an `Err`
variant has no decision.

Direct consumers are the call sites, tests included, of the functions that
return each type, in declaration order.

| Module | Count | Declarations | Direct consumers | Rationale |
| --- | ---: | --- | --- | --- |
| `compiler_object_elf` | 2 | `ResultCompilerObjectElf`, `ResultElfSectionHeader` | 12, 1 | Preserve ELF serialization and section projection errors. |
| `compiler_object_coff` | 1 | `ResultCompilerObjectCoff` | 13 | Preserve COFF serialization errors. |
| `compiler_object_archive` | 3 | `ResultObject`, `ResultMember`, `ResultExport` | 10, 9, 5 | Preserve object assembly, archive member and export inventory limit errors. |
| `compiler_eh_frame` | 6 | `ResultCompilerEhFrame` `Image`, `Output`, `HeaderBytes`, `Header`, `Rows`, `CieParse` | 5, 15, 2, 5, 2, 1 | Preserve `.eh_frame` encoding, decoding and header errors. `NoHeader` is a handled outcome, not permission to discard. |
| `compiler_sframe_v3` | 6 | `ResultCompilerSframeV3` `Image`, `Plan`, `Bytes`, `Rule`, `RowIndex`, `RowPlan` | 15, 5, 13, 4, 3, 4 | Preserve SFrame encoding, decoding, planning and row lookup errors. |
| `compiler_machine_x64` | 1 | `MachineCheck` | 5 | Preserve an instruction encoding rejection. |
| `compiler_windows_coff_core` | 1 | `ResultCompilerWindowsBatchArtifact` | 4 | `CoffObject` and `Assembly` are selected artifacts; `Err` is fatal and keeps its diagnostic. Assembly is selected before serialization. `compiler-windows-batch-coff-artifact` maps a COFF serializer `Err` to a fatal object-assembly diagnostic, never to `Assembly`, and its inline test checks that. |
| `compiler_assemble_linux_x64` | 1 | `ResultTables` | 1 | Preserve symbol and string table construction errors; the tables feed ELF serialization, so a discard would serialize without them. |

Exclusions:

- `CompilerSframeV3Rule` is an unwind rule value; `Unavailable` is a rule,
  not a failure.
- `MachineWidth` and `MachineInstr` describe instructions. The
  `CompilerObjectSection*` and `CompilerObjectDataRecord` enums in
  `compiler_object_layout` describe sections and records.
- The `compiler_linux_asm_*` reader, layout, symbol and resolver carriers
  (`Status`, `ResultValue`, `ResultValues`, `ResultExpression`, `Number`,
  `Text`) are out of scope here; they belong to the assembler front end.
- The two Windows exclusions named in #7605,
  `CompilerWindowsCoffLinkability` and `CompilerWindowsBatchSideAssembly`, no
  longer exist.
