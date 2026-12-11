# CTFE and TLCI must-use inventory

The semantic lint requires callers to consume a marked value or acknowledge it
with an underscore-prefixed binding. The decisions below cover handwritten
carriers in the owned CTFE and TLCI modules at `c0c01648b`.

## CTFE (#7591)

Mark 25 declarations in `src/compiler_ctfe.tl`. The name inventory lives in
`compiler-ctfe-check-must-use-inventory!` in
[`src/compiler_ctfe_tests.tl`](../../src/compiler_ctfe_tests.tl). The CTFE
self-test parses the production source and requires an explicit mark or
exclude decision for every handwritten enum. It checks each decision and
rejects missing or duplicate declarations and unlisted marked structs.

| Role | Count | Rationale |
| --- | ---: | --- |
| Evaluation | 3 | Preserve diagnostics and carry forward the value, syntax pools or remaining fuel where applicable. |
| Quote and construction | 16 | Preserve the first construction diagnostic and any syntax or fuel carried by success. `CtfeBuilt` carries authored errors across both the interpreted evaluator and native callbacks. |
| Reflection lookup | 3 | Preserve lookup failures, including invalid indices. |
| Argument validation | 3 | Preserve validation diagnostics and carry forward remaining fuel. |

`ResultCtfeQuoteArms` and `ResultCtfeQuoteArmsBuild` were removed in
`09290b21f`. Pattern quotation adds three live carriers, and evaluation,
construction and argument validation add four more since the issue's
20-declaration census.

Exclude `CtfePatternMatch` because both outcomes describe a normal match
attempt. Exclude the observation enums `CtfeMaybeSyntaxPools`,
`CtfeMaybeLayoutInfo`, `CtfeMaybeFieldName`, `CtfeMaybeReflectInfo`,
`CtfeMaybeValue`, `CtfeMaybeModuleValueType`, `CtfeMaybeNamed`,
`CtfeMaybeNameId`, `CtfeMaybeLifetimeSyntaxName` and
`CtfeResolvedModuleValue` because they report presence or shape.
`CtfeLayoutField`, `CtfeLayoutInfo`, `CtfeReflectField`, `CtfeReflectVariant`,
`CtfeReflectInfo` and `CtfeReflectCleanup` describe layout or reflection
metadata. `CompilerCtfeValue` and `CtfeSyntaxLeaf` represent values and syntax
kinds. The `result_ctfe_i64_arg` family is generated.

## TLCI (#7460)

Mark 30 declarations across the five owned files.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `tlci_core` codecs and aux sections | 12 | `ResultTlciString`, `ResultTlciI64`, `ResultTlciSpmdSpecialization`, `ResultTlciSpmdCallable`, `ResultTlciSpmdCallables`, `ResultTlciMetadata`, `ResultTlciImage`, `ResultTlciBytes`, `ResultTlciAuxDirectory`, `ResultTlciAuxCheckedDirectory`, `ResultTlciAuxBytes`, `ResultTlciAuxLookup` | Preserve encoding and validation errors. The aux outcomes distinguish missing data from malformed data. |
| `tlci_core` admission and source binding | 5 | `ResultTlciHostAbi`, `TlciImageHostAdmission`, `TlciProducerIdentityAdmission`, `TlciPackageSourceBindingRead`, `TlciPackageSourceBindingAdmission` | Callers must distinguish rejection, mismatch and malformed data from supported legacy or accepted images. |
| `tlci_pages` | 2 | `ResultTlciPageRegion`, `ResultTlciPageUnit` | Preserve allocation, protection and release failures. |
| `tlci_loader` | 6 | `ResultTlciLoadedImage`, `ResultTlciLoaderUnit`, `ResultTlciLoaderI64`, `ResultTlciMacroEntry`, `TlciMacroEntryLookup`, `ResultTlciMacroDispatch` | Preserve loader and release failures, distinguish lookup errors from missing entries and report failed dispatch. |
| `compiler_tlci_native_image` | 4 | `ResultCompilerTlciNativeAssembly`, `ResultCompilerTlciNativeLayout`, `ResultCompilerTlciNativeBytes`, `ResultCompilerTlciNativeImports` | Preserve assembly, layout, serialization and import errors. |
| `compiler_tlci_native_producer` | 1 | `ResultProducerBytes` | Preserve native metadata emission errors. |

Exclude `TlciImageClassification`, a classification of validated image data.
Exclude `EmbeddedNativePayloadResult`, `EmbeddedNativeScrutineeProbe` and
`EmbeddedNativeLengthProbe`, which describe normal template eligibility and
select the existing fallback.

The owned declarations include 23 survivors from the original 40 and seven
additional live carriers. `ResultPackageSurfacePayloads` was removed in
`f7397adb2`. The two in-compiler prelude producer carriers were removed in
`334d8625f`. The five original embedded Huffman and encoder Result carriers
were retired with the codec changes starting at `a39db1f08`.

## Surface and embedded codec (#7460)

Mark 18 more declarations. This completes #7460: all 40 original
declarations are marked, removed, or replaced by a marked carrier.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `compiler_surface_ast` | 3 | `ResultSurfaceAstBytes`, `ResultSelectedSurfaceAstBytes`, `ResultSurfaceAstHydration` | Preserve encoding, limit and hydration errors. |
| `compiler_surface_facts` | 3 | `ResultSurfaceTypecheckFactBytes`, `ResultSurfaceTypecheckFacts`, `ResultSurfaceTypecheckFactsBuilder` | Preserve fact encoding, decoding and build errors. |
| `compiler_surface_hydrate` | 2 | `ResultCompilerSurfaceKey`, `ResultCompilerSurfaceHydration` | `Missing` and `KeyMismatch` are handled outcomes, not permission to discard the value. |
| `compiler_surface_identity` | 3 | `ResultSurfaceIdentityBytes`, `ResultSurfaceIdentityPayload`, `ResultSurfaceIdentityHydration` | Preserve identity encoding and mismatch errors. |
| `compiler_embedded_stdlib_tlci_codec` | 1 | `ResultCompilerEmbeddedStdlibTlciCodecModel` | Preserve malformed model errors. |
| `compiler_embedded_stdlib_tlci_frames` | 3 | `ResultCompilerEmbeddedStdlibTlciFrames`, `ResultCompilerEmbeddedStdlibTlciFramesImages`, `ResultCompilerEmbeddedStdlibTlciFramesGroup` | Preserve truncation and corruption errors. |
| `compiler_embedded_stdlib_tlci_frames_encoder` | 1 | `ResultCompilerEmbeddedStdlibTlciFramesBuild` | Preserve encoder errors. |
| `tools/embedded-stdlib-tlci/prelude_surface_producer.tl` | 2 | `ResultPreludeSurface`, `ResultPreludeSurfaceFacts` | Preserve producer errors. |

The four byte-codec carriers are handwritten declarations, so they are marked
here. Generated Result declaration templates belong to #7361.

Exclude `ResultCompilerSurfaceHydrateTestPayloads` in
`src/compiler_surface_tests.tl` because only tests use it.

## Frontend parser and symbols (#7363)

Mark 81 declarations. Each carries an `Err` string, a boxed diagnostic or a
recovered/fatal diagnostic list, so a discard loses a parse or symbol
construction failure. The reader and lexer carriers in `src/read.tl` and
`src/lex.tl` and `ResultCompilerTargetCfg` have their own sections below;
together they complete #7363.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `compiler_parse_core` | 77 | every handwritten `Result*` declaration | Preserve parse errors. The `*Build` unit carriers report list construction errors. `ResultAstMaybeDecl` and `ResultAstMaybeExpr` combine absence with an error. `ResultAstProgramRecovery` carries diagnostics that callers must inspect before treating `Parsed` as success. |
| `compiler_symbols` | 4 | `ResultCompilerSymbols`, `ResultCompilerSymbolsDiagnostic`, `ResultCompilerRegistries`, `ResultCompilerRegistriesDiagnostic` | Preserve symbol and registry construction failures and their source-facing diagnostics. |

Exclusions:

- `AstSpmdResultClass` is an SPMD ABI classification and
  `AstExprSpanOracleResult` an observational verifier classification.
- `AstExprNodePoolPushResult` and `AstTypeNodePoolPushResult` are
  single-variant destructuring wrappers with no failure.
- `ParseAstInvalidateMetadata` classifies metadata forms, `ParseModuleLists`
  is parser state and `ModuleDeclIndex` is an index value.
- The `AstMaybe*`, `CompilerParseMaybe*` and `compiler_symbols`
  `Compiler*Maybe*` lookup and state enums report presence.

## Object, unwind and machine-check serializers (#7605)

Mark 21 declarations at `dc553b0d6b`. Each carries an `Err` from object
serialization, unwind-table encoding or decoding, instruction encoding checks,
final ELF symbol-table construction or Windows batch artifact selection, so a
discard could pass on an incomplete or invalid artifact. A serializer `Err`
stays fatal and is never read as permission to fall back to assembly. The
assembly serializer `ResultCompilerObjectAsm` and the COFF layout carrier
`ResultCompilerObjectCoffLayout` named in #7605 no longer exist.

`compiler-object-check-must-use-inventory!` in
[`src/compiler_object_must_use_tests.tl`](../../src/compiler_object_must_use_tests.tl)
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

## Macro expansion, hygiene, splice and TLCI dispatch (#7590)

Mark 37 declarations in the macro sections of
`src/compiler_typecheck_core.tl` at `6c2048181a`. #7590 counted 33
error-bearing candidates. All of them still exist, and the re-audit adds three
carriers with an error outcome: `MacroDeclsSpliceAdmission`
(`SpliceAdmissionError`), `ResultMacroModuleEnvWithSeen` (`Err String`) and
`MacroTliFallbackBody`, whose `Unavailable` message becomes the transformer's
`Err` diagnostic. It also adds `CompilerCtfeSpliceExtensionResult` under the
required environment/state rule: its consumer rebuilds the CTFE environment on
`SemanticRejected` and `CacheUnavailable`, so a discarded result leaves a stale
environment. Every existing consumer already matches, binds, returns or
passes its value, so no call site changes: lint over the module and all 56
importers reports no must-use finding for the default build, for
`--cfg compile-profile`, and for the Windows target with `compile-profile`.

Route outcomes stay distinct from errors. In `ResultMacroCompatCall`, `No`
means the call is not a compat call and the ordinary expansion runs; `Err`
returns its diagnostic. In `MacroNativeStdlibTlciResult`, `No` (no catalog,
metadata only, missing or unavailable) and `Shell` select the source or
captured-environment fallback, `Value` is the native result and `Err` returns
the native diagnostic unchanged. In `MacroDirectStdlibTlciResult`, `No` and
`BoundFallback` select the source body, `PreparedEnv` carries the folded
operand environment for the source fallback, `Value` is the native result and
`Err` returns its diagnostic. The consumers match every variant, so an `Err`
can neither vanish nor be mistaken for a fallback, and the fallback counters
are recorded in the same arms as before.

`compiler-typecheck-macro-check-must-use-inventory!` in
[`src/compiler_typecheck_macro_must_use_tests.tl`](../../src/compiler_typecheck_macro_must_use_tests.tl)
parses `src/compiler_typecheck_core.tl` twice, with no cfg and with every cfg
that guards a top-level declaration there, so declarations inside `(cfg ...)`
forms are checked too. Every enum, and every marked struct, whose name contains
`Macro`, `Hygiene`, `Splice`, `Tlci` or `Materializ` needs a row. The name
selects the gate's scope only; each decision is explicit. The gate fails when a
listed declaration loses or gains `(:must-use)` or disappears, when an
in-scope declaration has no row, or when an in-scope `defenum` or `defstruct`
in the source text was hidden from both parses, for example by a new cfg name.

| Role | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| Expansion | 17 | `ResultMacroCallDecl`, `ResultMacroCallDeclModule`, `ResultMacroExpr`, `ResultMacroCompatCall`, `ResultMacroExprList`, `ResultMacroArms`, `ResultMacroLetBindings`, `ResultMacroLetBindingsBuild`, `ResultMacroResourceBindings`, `ResultMacroResourceBindingsBuild`, `ResultMacroCheck`, `ResultMacroModuleArg`, `ResultMacroClause`, `ResultMacroClauseList`, `ResultMacroBindingClause`, `ResultMacroBindingClauseList`, `ResultMacroTypeArg` | Preserve the primary macro diagnostic and call-site provenance; the rewritten expression, bindings or type environment is used only from `Ok`. |
| Generated declarations and modules | 7 | `ResultMacroDecl`, `ResultMacroDeclExpansion`, `ResultMacroDeclsWithPaths`, `ResultMacroExpand`, `ResultMacroSexpr`, `ResultMacroParsedDecls`, `ResultMacroModuleEnvWithSeen` | Preserve generated-output conversion, parse and module-scope errors and keep declaration/path alignment. |
| Transformer values and environments | 5 | `ResultMacroEnv`, `ResultMacroValue`, `ResultMacroCapturedValue`, `ResultMacroCapturedOperands`, `ResultMacroValueEnv` | Preserve transformer errors and carry the captured operands, CTFE environment and syntax pools forward. |
| Splice and materialized imports | 5 | `ResultMacroSpliceRebuild`, `MacroDeclsSpliceAdmission`, `ResultMacroSpliceApply`, `ResultMacroMaterializeImport`, `CompilerCtfeSpliceExtensionResult` | Preserve rebuild, memo-conflict and materialization errors; the rebuilt context, type environment and spliced declarations are published only from `Ok`. A rejected or uncached CTFE splice extension must trigger the environment rebuild. |
| TLCI dispatch | 3 | `MacroNativeStdlibTlciResult`, `MacroDirectStdlibTlciResult`, `MacroTliFallbackBody` | The outcome is the authoritative native or source route decision; dropping it loses a native diagnostic or the hydrated-body unavailability error. |

Exclusions:

- `MacroSurfaceCallDeclCacheLookup`, `MacroFlatImportTargetCacheLookup`,
  `MacroGeneratedTargetReplayScan` and `MacroGeneratedTargetReplay` are cache
  lookups and replay classifications.
- `MacroMaybeDecl`, `TcMaybeMacroCallHead`,
  `MacroMaybeGeneratedModuleExtension`, `MacroMaybeDeclList`,
  `MacroMaybeHygieneName`, `MacroMaybeAstDecl`, `MacroMaybeSpliceDecls` and
  `MacroMaybeGeneratedNormalImport` report absence.
- `TcHygieneGlobalName`, `MacroHygieneName` and `TcMacroAbstractGuard` are
  names and guard observations. `MacroHygieneCallee`, `MacroHygieneParams`,
  `MacroHygieneLetBindings`, `MacroHygieneResourceBindings`,
  `MacroHygienePattern` and `MacroHygienePatternList` thread the hygiene
  environment through one rewriter and have no error outcome.
- `MacroSpliceEnvPlan`, `MacroPendingOperands`,
  `MacroGeneratedCatalogClosure`, `MacroGeneratedModuleCatalogEntry`,
  `MacroAliasReplay`, `TcMacroLazyExpected` and `MacroSurfacePrefixPlan` are
  plans, state and catalog values.
- `MacroTlciResolvedCatalog` and `MacroTlciCatalogSelection` (both under
  `embedded-stdlib-tlci`) are catalog route selections with no error payload:
  `Shell`, `MetadataOnly`, `Missing` and `Unavailable` each select the bound
  source fallback and only update profile counters.

`tests/tlci/must-use.cases` discards a macro expansion, a compat call, a
splice rebuild, a materialized import, a CTFE splice extension and both TLCI
dispatch results through source imports and hydrated interfaces. It also
matches the compat `Ok`/`No`/`Err` outcomes, every native and direct TLCI
outcome and the extension outcomes that force a rebuild, and acknowledges a
splice application.

## Specialization and generated-program normalization (#7592)

Mark 15 declarations in `src/compiler_specialize.tl` at `5798129062`. Each
carries a boxed diagnostic `Err` from specialization, substitution or
generated-program normalization. Its `Ok` carries a rewritten program,
declaration list, path list, substitution, argument list or generation
registry, so a discard could pass on stale or partial program state. #7592
named 28 carriers; 13 of them no longer exist (`ResultSpecExpr`,
`ResultSpecExprList`, `ResultSpecExprListBuild`, `ResultSpecLetBindingList`,
`ResultSpecLetBindingListBuild`, `ResultSpecMatchArmList`,
`ResultSpecMatchArmListBuild`, `ResultSpecEnsure`, `ResultSpecSubExprList`,
`ResultSpecSubExprListBuild`, `ResultSpecSubLetBindingListBuild`,
`ResultSpecSubMatchArmListBuild` and `ResultGenDecls`), and no new carrier has
been added. Every existing consumer already matches, binds, returns or passes
its value, so no call site changes.

The pool adapters (`compiler-specialize-program-with-pools`,
`compiler-specialize-program-with-paths-and-pools`,
`gen-normalize-program-with-pools`) bind the result, restore the previous
ambient pool selection and reinstall the interner state on both `Ok` and
`Err`, then return the result. Owner and interner mutations stay published on
`Err`; only an `Ok` program, path list or registry becomes the next pipeline
artifact.

`compiler-specialize-check-must-use-inventory!` in
[`src/compiler_specialize_must_use_tests.tl`](../../src/compiler_specialize_must_use_tests.tl)
parses `src/compiler_specialize.tl` and requires a row for every enum and every
marked struct; it never infers a decision from a name prefix. It fails when a
listed declaration loses or gains `(:must-use)` or disappears.

| Role | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| Specialization | 7 | `ResultSpecProgram`, `ResultSpecProgramWithPaths`, `ResultSpecDecls`, `ResultSpecDeclsWithPaths`, `ResultSpecDecl`, `ResultSpecArgs`, `ResultSpecBuild` | Preserve the first diagnostic and keep declaration/path alignment; a rewritten program or instance is used only from `Ok`. |
| Substitution | 3 | `ResultSpecSubExpr`, `ResultSpecSubLetBindingList`, `ResultSpecSubMatchArmList` | Preserve value and type substitution failures, including `with-resource` rewrites. |
| Generation | 5 | `ResultGenKey`, `ResultGenDecl`, `ResultGenProgram`, `ResultGenDeclsWithPaths`, `ResultGenProgramWithPaths` | Preserve generated-key and normalization errors and the threaded `GenRegistry`. |

Exclusions:

- `SpecMaybeTemplate`, `SpecMaybeString`, `SpecMaybeId`, `SpecMaybeDecl`,
  `SpecMaybeSourceSpan` and `GenMaybeEntry` report absence and have no error
  outcome.
- `SpecTemplate`, `SpecCallTarget`, `SpecValueBinding`, `SpecTypeBinding` and
  `SpecBinderScope` are values and bindings.
- `SpecHeldFailure` is the `held` field of `SpecSubstWalk`, never a returned
  value; the walk turns a held diagnostic into its `Err` when it ends.

## Compiler driver and command frontends (#7457)

Mark 31 declarations in the driver, check, compile, clean, option, header,
package-fetch and test cores.
Each carries a driver diagnostic, a command configuration error or a test
outcome, so a discard would drop a diagnostic or run an incomplete command. Every existing consumer
already matches, binds, returns or passes its value, so no call site changes,
and error precedence, exit codes and advisory lists are unchanged.
`ResultCompilerDriverObject`, the mixed `Unavailable` carrier #7457 named, no
longer exists. The REPL core already marked its three carriers.

`compiler-driver-check-must-use-inventory!` in
[`src/compiler_object_must_use_tests.tl`](../../src/compiler_object_must_use_tests.tl)
holds these decisions and shares the object gate's checks.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `compiler_driver_core` | 7 | `ResultCompilerDriver`, `ResultCompilerDriverBuffer`, `ResultCompilerDriverPic`, `ResultCompilerDriverLowered`, `ResultCompilerDriverEmit`, `CompilerDriverEmitted`, `ResultCompilerDriverPackagePaths` | Preserve the driver diagnostic and the job's advisory list. `CompilerDriverEmitted` wraps an emit result with its advisories. |
| `compile_cli_core` | 6 | `ResultCompileCliBatchEntryList`, `ResultCompileCliWindowsBatchEntryList`, `ResultCompileCliWindowsBatchEntry`, `ResultCompileCliConfig`, `ResultCompileCliBatchConfig`, `CompileCliAction` | Preserve batch-plan decoding statuses and argument errors. `CompileCliAction` carries the parsed command or its `Error`. |
| `clean_cli_core` | 1 | `ResultCleanConfig` | Preserve argument errors. |
| `cli_option_core` | 1 | `ResultCliBackendMode` | Preserve an invalid `--backend` value. |
| `test_cli_core` | 9 | `ResultTestConfig`, `ResultTestBatchPaths`, `ResultTestSeed`, `ResultTestPackageTotals`, `ResultTestFileCheck`, `ResultTlTestPackageLinkInputs`, `ResultTlTestInlineCheck`, `TlTestChildOutcome`, `InlineCombinedLoad` | Preserve argument, `--batch` list and `--seed` errors, a failed link-input provider, inline typecheck diagnostics and the `--combined` load error, which is now reported before the single-file fallback. The mixed `ResultTestPackageTotals` and `ResultTestFileCheck` are marked: their `Failed`/`Err` states set the aggregate counts and the command exit status. `TlTestChildOutcome` is marked because its `InfrastructureFailed` carries the harness launch diagnostic. |
| `compiler_check_core` | 4 | `ResultCompilerCheck`, `ResultCompilerCheckWithPaths`, `ResultCompilerCheckOverlay`, `ResultCompilerCheckOverlayPackage` | Preserve the check diagnostics and advisory lists of single-file, path-carrying, overlay and package checks. |
| `check_cli_core` | 1 | `ResultSelfhostCheckConfig` | Preserve argument errors. |
| `header_cli_core` | 1 | `ResultHeaderConfig` | Preserve argument errors. |
| `package_fetch_cli_core` | 1 | `ResultFetchConfig` | Preserve argument errors. |
| `repl_cli_core` | 3 | `ReplLineResult`, `ResultReplString`, `ResultReplDeclList` | Marked earlier; listed so the gate covers the module. |

Exclusions:

- `CacheDirectory` in `cache_cli_core` reports what a cache probe observed;
  `Unavailable` is an observation, not a failure. The cache command has no
  recoverable Result carrier.
- `CliOptionMatch` reports whether an option was present.

## Compiler loader (#7457)

Mark all 30 `Result*` carriers in `src/compiler_load.tl`: module loading,
import and include resolution, verified embedded-stdlib parsing, package entry,
`.tli` hydration and dependency imports, the dependency catalog, surface
summaries, and package manifest, settings, target, link and dependency parsing.
Each carries a load diagnostic or a manifest error, so a discard would load an
incomplete program. Every consumer already matches, binds, returns or passes
its value, so no call site changes, and error precedence and exit codes are
unchanged.
`compiler-load-check-must-use-inventory!` in
[`src/compiler_object_must_use_tests.tl`](../../src/compiler_object_must_use_tests.tl)
holds these decisions.

Exclude `CompilerLoadSurfaceMacroResultKind`, which classifies a macro's
result shape.

Replacing a dependency-catalog mapping for a changed artifact releases the old
mapping first. A failed release is secondary cleanup and never replaces the
load's own diagnostic: the registry keeps the first such error and
`compiler-load-session-state-dependency-catalog-release!` reports it once,
ahead of any later release failure.

## Unowned CLI commands (#7457)

Mark 14 declarations in the run, expand, expand-query and `.tli` command
cores. Each carries an argument error, a catalog or interface diagnostic, or
a failed expansion query, so a discard would run a command on an incomplete
configuration or drop its diagnostics. Every consumer already matches, binds,
returns or passes its value, so no call site changes, and error precedence,
exit codes and output are unchanged. The inspect, explain, config, scaffold,
event, discovery and schema cores and `compiler_diagnostic` declare no
recoverable Result carrier.
`cli-command-check-must-use-inventory!` in
[`src/compiler_object_must_use_tests.tl`](../../src/compiler_object_must_use_tests.tl)
holds these decisions.
[`tests/cli/cli-command-must-use.cases`](../cli/cli-command-must-use.cases)
lints a discard of every marked type in `compiler_expand_query` and
`tli_cli_core` in the `stage2-must-use-metadata-and-abi-codegen` gate. The
run and expand command cores import the build and loader closure, which
would more than double that gate's peak memory, so only the inventory checks
their marks.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `run_cli_core` | 1 | `ResultRunCliConfig` | Preserve argument and package errors. |
| `expand_cli_core` | 1 | `ResultSelfhostExpandConfig` | Preserve argument errors. |
| `compiler_expand_query` | 2 | `CompilerExpandQueryResult`, `CompilerExpandReport` | Preserve the `Failed`/`QueryFailed` answer and the diagnostics every answer carries. |
| `tli_cli_core` | 10 | `TliSysrootOpenCatalog`, `TliOpenNonStdlibDir`, `ResultTliCatalogOpen`, `TliExtraCatalogOpen`, `ResultTliPackageCatalogOpen`, `ResultTliSpmdCallables`, `ResultTliPackageSourceDigest`, `TliInspectSysroot`, `TliInspectBytes`, `TliSysrootDirectory` | Preserve catalog open, integrity, companion and digest diagnostics. The mixed `Inactive` and `DifferentCfg` statuses are outcomes of the same open. |

Exclusions:

- `TliBatchCatalogOutcome` and `TliBatchExtraOutcome` are stored in batch
  cache entries to replay an earlier open; they are records, not results.
- `TliSysroot` reports which sysroot a lookup observed.
- `DiagnosticExplainLookup` reports whether a code has a detailed page.
- Discarded status calls in these files are best-effort cleanup on a path
  that already failed: `scaffold-close` of a rejected Windows directory handle
  and `write-guarded` of the event-stream failure notice, whose command
  already exits 1.

## Verification

The `compiler-ctfe-must-use-lint` inline test checks a discarded result, an
explicit acknowledgement and the excluded pattern observation through the
typed lint collector.

The `stage2-must-use-metadata-and-abi-codegen` CI gate runs the dedicated lint
transcript. To run it directly, use
`TYPELISP_BIN=target/bootstrap-fixpoint/stage3 scripts/verify-codegen-cases.sh tests/tlci/must-use.cases`.
It exercises actual imported carriers, including a fallible optional lookup,
through source imports and hydrated interfaces. A second lint job verifies an
acknowledgement, a match and an excluded CTFE observation. The TLCI format
corpus separately verifies exact wire bytes and
diagnostics. The existing loader fault matrix covers first-error and
secondary-release handling and revocation of stale copied handles.

## SSH, local IPC and Git (#8197, non-crypto)

Mark 99 declarations at `a223162ed`. Each is returned by an operation, and
dropping it loses a failure, a progress count, a fail-closed classification or
an owned handle. The `stdlib/crypto_*` declarations of #8197 stay with their
own rollout.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `stdlib/ssh_known_hosts_parse` | 4 | `KnownHostsScanResult`, `KnownHostsIdentityResult`, `KnownHostsLookupResult`, `KnownHostsPreflightResult` | Preserve policy-wide parse, identity and lookup errors. |
| `src/git_object_core` | 8 | `ResultGitObjectId`, `ResultGitAdvertisedRef`, `ResultGitObjectHeaders`, `ResultGitCommit`, `ResultGitTree`, `ResultGitTag`, `ResultGitCommitId`, `ResultGitVerifiedCommit` | Preserve object decoding and verification errors. |
| `stdlib/local_ipc` | 6 | `LocalIpcIoResult`, `LocalIpcStatus`, `LocalIpcConnectStep`, `LocalIpcPeerStep`, `LocalIpcIoStep`, `LocalIpcWaitStep` | Preserve close, connect, peer, data and wait failures and progress counts. `Connected` carries a native handle. |
| `stdlib/local_ipc_linux` | 2 | `LinuxIoOutcome`, `LinuxWaitOutcome` (structs) | Carry the step and the slot poison decision. |
| `stdlib/ssh_wire_core` | 7 | `SshWireCheck`, `SshIdentParse`, `SshIdentStep`, `SshFramePlanResult`, `SshFrameResult`, `SshBodyResult`, `SshPacketStep` | Preserve wire errors and consumed counts. |
| `src/git_protocol_core` | 15 | `ResultGitAdvertisement`, `ResultGitCapability`, `ResultGitFormat`, `ResultGitRef`, `ResultGitProtocolId`, `ResultGitUnit`, `ResultGitCapabilityList`, `ResultGitString`, `ResultGitLsRefsPlan`, `ResultGitLsRefs`, `ResultGitLsRef`, `ResultGitFetchPlan`, `ResultGitIds`, `GitFetchEvent`, `GitSessionEvent` | Preserve protocol errors. The two events carry pack bytes, bytes to send, remote failures and protocol errors. |
| `src/git_pkt_line_core` | 4 | `GitPktNext`, `ResultGitPktUnit`, `ResultGitPktBytes`, `ResultGitSideband` | Preserve framing errors and the next packet. |
| `src/git_acquire_core` | 5 | `ResultSelection`, `ResultVerified`, `Status`, `ResultNegotiated`, `ResultCheckout` | Preserve acquisition errors. |
| `src/git_checkout_collision_core` | 3 | `GitCollisionStart`, `GitCollisionInsert`, `GitCollisionTighten` | Preserve collision and budget errors. |
| `src/git_checkout_inventory_core` | 2 | `ResultGitCheckoutInventory`, `ResultGitInventoryBytes` | Preserve inventory errors. |
| `src/git_checkout_plan_core` | 1 | `CheckedObject` | Preserve object verification failures. |
| `src/git_delta_core` | 5 | `ResultGitDeltaVarint`, `ResultGitDeltaOfsBase`, `ResultGitDeltaBytes`, `ResultGitDeltaResolvedSet`, `ResultGitDeltaDependency` | Preserve delta decoding errors. |
| `src/git_http_transport_core` | 2 | `ResultGitHttpEndpoint`, `GitHttpVerdict` | Preserve endpoint and response rejection. |
| `src/git_pack_core` | 7 | `GitPackNew`, `GitPackProgress`, `GitPackResult`, `IdentityResult`, `ResolveResult`, `ResolveStatus`, `IndexResult` | Preserve pack errors and input progress. |
| `src/git_ssh_remote_core` | 6 | `ResultGitSshEndpoint`, `ResultGitSshPath`, `ResultGitSshPort`, `ResultGitSshRemote`, `ResultGitSshCommand`, `ResultGitSshUploadPackRequest` | Preserve remote syntax errors. |
| `stdlib/ssh_agent` | 2 | `EndpointResult`, `KeyCheck` | Preserve endpoint and key rejection. |
| `stdlib/ssh_auth_policy` | 1 | `ConfigResult` | Preserve configuration errors. |
| `stdlib/ssh_codec` | 2 | `Step`, `Encoded` | Preserve framing errors, consumed counts and encode errors. |
| `stdlib/ssh_credentials` | 5 | `Status`, `AlgorithmResult`, `SignResult`, `StateResult`, `Selection` | Preserve provider and sink failures. |
| `stdlib/ssh_exec` | 1 | `Decoded` | Preserve rejection of unmapped messages. |
| `stdlib/ssh_extensions` | 1 | `Read` | Preserve invalid extension data. |
| `stdlib/ssh_kex_exchange` | 1 | `Check` | Preserve key exchange check failures. |
| `stdlib/ssh_kex` | 1 | `ExtensionStep` | Preserve the cursor step and field errors. |
| `stdlib/ssh_key_blob` | 3 | `KeyResult`, `SignatureResult`, `EncodedBlob` | Preserve blob decoding and encoding errors. |
| `stdlib/ssh_known_hosts_hash` | 1 | `DecodedField` | Preserve invalid fields; `Field` owns a secret. |
| `stdlib/ssh_private_key_format` | 1 | `ArmorResult` | Preserve armor errors. |
| `stdlib/ssh_session` | 1 | `Setup` | Preserve configuration errors. |
| `stdlib/ssh_transport_policy` | 1 | `Start` | Preserve start errors. |
| `stdlib/ssh_transport` | 1 | `Io` | Preserve adapter failures and progress counts. |

Exclusions:

- `KnownHostsMarkerStatus`, `KnownHostsSelectorStatus` and
  `KnownHostsKeyStatus` are per-record data stored in `KnownHostsRecord`;
  indeterminate records stay visible through the record.
- `ResultGitObjectRecord` (`Ok` or `Missing`) reports presence.
- `LocalIpcConnectReply` and `LocalIpcIoReply` are adapter return records whose
  marked step field carries the decision; `local_ipc` consumes them.
- Error payloads and kinds (`LocalIpcErrorKind`, `KnownHostsErrorKind`,
  `GitProtocolError`, `GitPackError`, `GitSshRemoteError` and the other
  `*Error`, `Failure`, `Reason`, `Cause` and `Refusal` enums) are data.
- Inputs fed to a state machine (`ProviderOutcome`, `PeerEvent`, `Command`,
  `ChannelEvent`, `MockReply`, `Message`, `Input`) and states or phases
  (`PackPhase`) are not operation results.
- `ssh_known_hosts_hash/Status` is a per-record hash fact, and
  `GitCollisionCheck` classifies a budget comparison.
- Driver step, event and action enums outside the #8197 inventory
  (`GitHttpStep`, `GitSshStep`, `GitSshEnd`, `ssh_transport/Event`,
  `ssh_userauth_client/Event`, and the `Action` enums of `ssh_auth_policy`,
  `ssh_session` and `ssh_transport_policy`) need their own returning-API audit.
- `stdlib/base64.tl`, also in the #8197 inventory, is outside this rollout.

`tests/cli/ssh-ipc-git-must-use.cases` checks a discarded and a handled result
from `ssh_known_hosts_parse`, `local_ipc`, `ssh_wire_core`, `git_object_core`,
`git_pkt_line_core` and `git_protocol_core` through source imports, the
`local_ipc` results through the embedded stdlib (the SSH modules are not
embedded), and a discarded and a handled `LinuxIoOutcome` for the Linux target.

## Lexer and reader (#7363)

Mark 8 declarations. Each carries an `Err` string or a `token.SourceError`,
so a discard loses a lex or read failure.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `lex` | 6 | `ResultTokens`, `ResultSpannedTokens`, `ResultLexIntoSpanned`, `ResultLexChar`, `ResultMaybeLexCharLiteral`, `ResultStringLiteral` | Preserve lex errors. `ResultMaybeLexCharLiteral` combines absence (`No`) with an error. |
| `read` | 2 | `ResultSexpr`, `ResultSpannedSexpr` | Preserve read errors. |

Exclusions:

- `LexerInternOwner` is an intern capability and `LexPosition` a cursor.
- `SexprView`, `SpannedSexpr` and `SpannedSexprView` are syntax values.

`tests/tlci/lex-read-must-use.cases` checks discarded and handled lexer and
reader results through source imports.

## Frontend target config (#7363)

Mark 1 declaration. It carries an `Err` string, so a discard loses an
invalid target string report.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `compiler_target_cfg_core` | 1 | `ResultCompilerTargetCfg` | Preserve invalid `--target` errors. |

Exclusions:

- `CompilerTargetCfg` is a target value and `CompilerTargetCfgConflict`
  classifies alias conflicts, with `None` as an ordinary outcome.

`tests/tlci/target-cfg-must-use.cases` checks a discarded and a handled
target-config result through source imports.

## Build and package (#7458, #7459)

Mark 85 declarations: every `Result*` enum in the build, source-tool and
package lock, source, cache and dependency modules, plus the domain-named
outcomes that carry a failure or a fail-closed decision. The Git codec half of
#7459 is in the SSH, local IPC and Git section above.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `src/build_cli_core` | 33 | `ResultBuildConfig`, `ResultBuildCliConfig`, `ResultBuildPackageString`, `ResultBuildPackageLockEntry`, `ResultBuildManifest`, `BuildPackageRollbackDisposition`, `ResultBuildPackageCommit`, `ResultBuildPackageStagePaths`, `ResultBuildPackageFileDigest`, `ResultBuildPackageGraph`, `ResultBuildPackageGraphState`, `ResultBuildPackageGraphNode`, `ResultBuildGitDependency`, `ResultBuildResolvedGitDependency`, `ResultBuildString`, `ResultBuildPackageLockState`, `ResultBuildResolvedPkgDep`, `ResultBuildResolvedPkgDeps`, `ResultBuildPackageWorkerConfig`, `ResultBuildPackageGraphWorker`, `ResultBuildPackageSchedulePass`, `ResultBuildPackageWait`, `ResultBuildPackageCheckoutProof`, `ResultBuildPackageCheckpoint`, `ResultBuildCachedGitCheckout`, `ResultBuildPackageLinkInputs`, `ResultBuildPackageTlciText`, `ResultBuildPackageTlciExports`, `ResultBuildPackageLibFingerprint`, `ResultBuildPackageLibraryPlan`, `ResultBuildPackageLibraryPublication`, `ResultBuildPackageGraphGuard`, `ResultBuildPackageGraphLocks` | Preserve option, manifest, graph, dependency, stage, digest, worker, schedule, wait, checkout, TLCI, library publication and graph lock failures. `BuildPackageRollbackDisposition` carries retained `.previous` backups and secondary rollback errors. |
| `src/build_run_core` | 13 | `SourceToolCommandStatus`, `ResultSourceToolCommand`, `ResultSourceToolString`, `ResultSourceToolTarget`, `ResultSourceToolBackendMode`, `ResultSourceToolLinkInputs`, `ResultSourceToolArchiveMembers`, `SourceToolRunOutcome`, `ResultSourceToolBindings`, `ResultSourceToolWorkerCommand`, `ResultSourceToolWorkerPayload`, `ResultSourceToolDependencyWorker`, `SourceToolCancellableOutcome` | Preserve command construction, target, backend, link input, archive, binding and dependency worker failures. `SourceToolCommandStatus` and `SourceToolRunOutcome` report command, link and spawn failures. `SourceToolCancellableOutcome` carries a cancellable tool's process result or its interruption. |
| `src/package_cache_core` | 8 | `ResultPackageCacheRemoteSpec`, `ResultPackageCacheKey`, `PackageCacheEntryState`, `ResultPackageCachePinKind`, `ResultPackageCacheProof`, `ResultPackageCacheProofRead`, `ResultPackageVerifiedInventory`, `PackageCacheMetadataState` | Preserve remote spec, cache key, pin, proof and inventory errors. `PackageCacheEntryState` and `PackageCacheMetadataState` carry the partial or corrupt classification that forces a refetch. |
| `src/package_cache_inventory` | 3 | `BlobVerification`, `ResultPackageInventoryWalk`, `ResultPackageInventoryEntry` | Preserve walk and entry errors. `BlobVerification` is the content check; dropping it admits unverified bytes. |
| `src/package_cache_prune` | 3 | `ResultRecord`, `Outcome`, `ResultRecordReport` | Preserve record errors and per-entry prune failures. |
| `src/package_cache_transaction` | 4 | `ResultStage`, `Admission`, `ResultPublication`, `PublishAttempt` | Preserve stage and publication errors. `Admission` and `PublishAttempt` carry the verification and publication decisions. |
| `src/package_dep_core` | 3 | `ResultPackageDepActivation`, `ResultPackageDepContext`, `ResultPackageDepSource` | Preserve dependency activation, context and source errors. |
| `src/package_lock_core` | 10 | `ResultPackageLockString`, `ResultPackageLockPinKind`, `ResultPackageLockPin`, `ResultPackageLockEntry`, `ResultPackageLockEntryList`, `ResultPackageLockFile`, `ResultPackageLockSnapshot`, `ResultPackageLockCommit`, `ResultPackageEditSnapshot`, `ResultPackageEditGuard` | Preserve lock parse, validation, snapshot, commit, edit snapshot and edit guard failures. |
| `src/package_profile_core` | 1 | `ResultPackageProfile` | Preserve profile parse errors. |
| `src/package_source_core` | 7 | `ResultPackageSourceSet`, `ResultPackageSourceSetDiagnostic`, `ResultPackageSourceList`, `ResultPackageSourceConfinedPath`, `ResultPackageSourceDigest`, `ResultPackageSourceDigestDiagnostic`, `PackageSourceBindingVerification` | Preserve source enumeration, confinement and digest errors. `PackageSourceBindingVerification` rejects a stale, unreadable or malformed TLCI source binding. |

Exclusions:

- Lookups and observations: `PackageLockMaybeEntry` (absence),
  `BuildMaybeLockEntry`, `BuildPackageArtifactState`,
  `BuildPackageArchiveFreshness` (a `Stale` state is not a failure),
  `PackageSourceMembership` and `package_cache_prune/Presence` (its one caller
  matches `Unknown`).
- Success payloads inside a marked result: `PackageLockCommitOutcome`,
  `package_cache_transaction/Publication`, `BuildPackageTlciEmitted`, and
  `BuildPackageBackupRollback` inside `BuildPackageRollbackDisposition`.
- Inputs, policies and classifications: `BuildConfig`, `BuildCliConfig`,
  `PackagePolicy`, `BuildPackageSourceProvenance`,
  `BuildPackageValidation`, `SourceToolRole`, `SourceToolProgram`,
  `SourceToolLinkDestination`, `SourceToolCancel`, `PackageCachePinKind`,
  `CompletionWrite`, `PackageSourceConfinedPathKind`, `PackageEditLockValidator`,
  `PackageDepContext`, `PackageDepTargets`, `PackageDepSource`,
  `PackageProfile`, and the fault and state selectors
  `package_cache_prune/Step`, `package_cache_prune/Operation`,
  `package_cache_transaction/Checkpoint` and `StageState`.
- Error payloads: `BuildPackageFailure`, `SourceToolDependencyWorkerFailure`,
  `PackageSourceFailure` and `PackageSourceDigestFailure`.
- Owned containers with cleanup: `BuildPackageGraphWorkerList` and
  `BuildPackageGraphLocks`.

The marks exposed four discards, all in `package-lock-stage-write-opened`:
stage removal after a failed stage write, flush or close. They now go through
`package-lock-stage-failed`, which attempts the removal and keeps the stage
error (first error wins; a failed removal leaves only an unreferenced stage
file). Every other consumer already matched, propagated or bound its value.
The repository lint gate checks that no unused value remains.

`tests/cli/build-package-must-use.cases` (gate `stage2-build-package-must-use`)
checks that a discarded `ResultBuildPackageCommit`, `SourceToolCommandStatus`,
`ResultPackageLockFile` and `ResultPackageCacheKey` is flagged, that underscore
bindings and a match are accepted, and that discarding the excluded
`PackageLockMaybeEntry`, `BuildPackageArtifactState` and prune `Presence` is not.
`package-lock-stage-failure-keeps-first-error` in
`src/tests/package_lock_smoke.tl` checks that `package-lock-stage-failed`
removes a removable stage and that, when the removal fails too, the stage
write error is returned.

Existing failure coverage for the cleanup and worker paths:

| Path | Test |
| --- | --- |
| Rollback removal failure | `src/build_cli_core_tests.tl`: `build-package-commit-rollback-recovery` (`build-package-rollback-remove-failure-test-ok?`) |
| Rollback restore failure, retained `.previous` | `build-package-commit-rollback-recovery` (`build-package-rollback-partial-restore-test-ok?`) |
| Complete rollback and stage cleanup after it | `build-package-commit-rollback-recovery` (`build-package-rollback-complete-test-ok?`), `build-package-debug-pair-rollback` |
| Interrupted archive commit, commit preflight | `build-package-commit-rollback-recovery` |
| Backup cleanup after a successful commit (success only) | `build-package-commit-rollback-recovery` (`build-package-commit-success-cleanup-test-ok?`) |
| Worker start failure drains started children (#7585) | `build-package-worker-start-error-drains-started-child` |
| Lock stage and replace faults | `src/tests/package_lock_smoke.tl`: `package-lock-atomic-transaction`; `tests/cli/selfhost-build-run.cases`: `package-graph-github-lock-fault-before-stage`, `-during-stage`, `-before-replace` |
| Source-tool temp removal failure, after success and after a failure | `src/build_run_core_tests.tl`: `source-tool-temp-cleanup-keeps-first-error` |

`source-tool-clean-temp` attempts every removal (assembly, object, PDB,
binary, directory) and returns the first failure as `SourceToolCommandStatus`.
`source-tool-temp-cleanup-status` reports it and fails a command that
succeeded; a command that failed keeps its status. Callers whose primary
failure is already known bind the cleanup result to `_cleanup`.

Gaps: no test injects a failed backup removal after a successful commit or a
failed worker wait.

## HTTP, TLS and URL (#7625, partial)

Mark 129 declarations in `stdlib/net/http*.tl`, `stdlib/net/tls*.tl` and
`stdlib/net/url.tl`. Each is returned by an operation or an I/O callback, and
dropping it loses a parse, validation, construction or transport failure, the
only successor parser or body state, a consumed or produced byte count, or an
owned handle. The twelve carriers the HTTPS client marked (`HttpClientNew`,
`HttpClientRequestResult`, `HttpClientRead`, `HttpClientResult`,
`HttpTlsProfileResult`, `tls_client/Start`, `Installed`, `Application`,
`TlsConfigResult`, `TlsConnect`, `TlsIo`, `TlsClose`) keep their marks. The IP,
socket, TCP, UDP and DNS modules stay with their own rollout.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `http_types` | 3 | `HttpFieldLineResult`, `HttpFieldLinePartsResult`, `HttpTypedFieldResult` | Preserve offset-bearing field errors. |
| `http_head_codec` | 16 | `HttpRequestSerializeResult`, `HttpLengthResult`, `HttpStatusLineResult`, `HttpContentLengthResult`, `HttpTransferEncodingResult`, `HttpConnectionFieldResult`, `HttpResponseFieldResult`, `HttpResponsePlanResult`, `HttpTrailerNamesResult`, `HttpResponseFeedResult`, `HttpResponseFinishResult`, `HttpResponseParserNewResult`, `HttpParserLineResult`, `HttpRequestValidationResult`, `HttpRequestHeaderFactsResult`, `HttpPreparedRequestResult` | Preserve head errors, checked lengths, the successor framing state and the parser's consumed count. |
| `http_trailer_policy` | 4 | `HttpTrailerPolicyNewResult`, `HttpTrailerPolicyAddResult`, `HttpTrailerValidationResult`, `HttpTrailerFieldDispositionResult` | Preserve policy and multiplicity errors. |
| `http_trailer` | 5 | `HttpResponseTrailerParserNewResult`, `HttpResponseTrailerFeedResult`, `HttpResponseTrailerFinishResult`, `HttpResponseTrailerFieldsResult`, `HttpResponseTrailerLineResult` | Preserve the successor parser, consumed count, owned fields and errors. |
| `http_body_decode` | 5 | `HttpBodyDecoderNewResult`, `HttpBodyStep`, `HttpBodyFinishResult`, `HttpBodyCompletionResult`, `HttpBodyFramingByteResult` | Preserve decoder errors and progress. `HttpBodyCompletionUnavailable` returns the decoder. |
| `http_body_encode` | 4 | `HttpRequestBodyNewResult`, `HttpRequestBodyStep`, `HttpRequestBodyProgressResult`, `HttpRequestBodyTerminalSizeResult` | Preserve encoder errors and frames. |
| `http_body_source` | 9 | `HttpBodyClose`, `HttpBodyProducerFill`, `HttpBodyProducerFinish`, `HttpBodySourceNew`, `HttpBodyFill`, `HttpBodyFinish`, `HttpBodyPreparedFinish`, `HttpBodyFactoryNew`, `HttpBodyFactoryStep` | Preserve close and producer failures, produced counts and owned sources and factories. |
| `http_exchange` | 10 | `HttpExchangeIo`, `HttpExchangeIdleProbe`, `HttpExchangeStart`, `HttpExchangeHeadStep`, `HttpExchangeBodyStep`, `HttpExchangeSourceStart`, `HttpExchangeSourceStep`, `HttpExchangeDecoderResult`, `HttpExchangePreparation`, `HttpExchangeStageResult` | Preserve transport progress counts, exchange failures and the owned exchange. |
| `http_collect` | 2 | `HttpCollectLimitResult`, `HttpCollectStep` | Preserve limit and collection failures. |
| `http_connector` | 4 | `HttpConnectResult`, `OriginPlanResult`, `SecurityCheck`, `SecureResult` | Preserve connect, plan and TLS rejection and the owned stream. |
| `http_pool` | 12 | `HttpPoolNewResult`, `HttpPoolCheckoutResult`, `HttpPoolBodyRead`, `HttpPoolCollectResult`, `HttpPoolRequestResult`, `HttpPoolSourceResult`, `HttpPoolFactoryResult`, `HttpPoolAuthResult`, `DriveHeadOutcome`, `DriveSourceOutcome`, `RequestStart`, `AuthSend` | Preserve pool failures, the anchored deadline and the leased connection, response, source, factory or returned auth body. |
| `http_client` | 1 | `SendOutcome` | Preserve the send failure and the body owner. |
| `http_redirect` | 3 | `HttpRedirectRequestResult`, `HttpRedirectResult`, `HttpRedirectRebuild` | Preserve the redirect decision and rejections. |
| `http_redirect_chain` | 4 | `ChainStep`, `ChainGate`, `ChainFactoryClose`, `InitialBodyAction` | Preserve chain failures, the factory close status and the body rejection. |
| `http_auth` | 3 | `HttpAuthParseResult`, `AuthStep`, `AuthValueResult` | Preserve challenge parse errors. |
| `http_auth_wire` | 9 | `CredentialCheck`, `ApprovedResult`, `FrameResult`, `OpenResult`, `PublicStart`, `Round`, `FrameSent`, `SourceStart`, `SourceRound` | Preserve credential, framing and round failures and owned material, including the returned frame sink. |
| `http_origin_auth` | 4 | `ProviderResult`, `AuthResult`, `SessionResult`, `AuthDecision` | Preserve provider failures, supplied credentials and the retry decision. |
| `tls_wire` | 19 | `TlsWireCheck`, `TlsRecordHeaderResult`, `TlsRecordStep`, `TlsInnerPlaintextResult`, `TlsHandshakeNext`, `TlsExtensionsResult`, `TlsCodeResult`, `TlsCodesResult`, `TlsBytesResult`, `TlsBytesListResult`, `TlsKeySharesResult`, `TlsKeyShareResult`, `TlsClientHelloResult`, `TlsServerHelloResult`, `TlsCertificateRequestResult`, `TlsCertificateResult`, `TlsCertificateVerifyResult`, `TlsNewSessionTicketResult`, `TlsAlertResult` | Preserve wire errors and record and handshake progress. |
| `tls_transcript` | 4 | `TlsTranscriptNewResult`, `TlsTranscriptStatus`, `TlsTranscriptDigestResult`, `TlsTranscriptHashResult` | Preserve transcript errors. |
| `tls_client_hello` | 1 | `ServerChoice` | Preserve the negotiation error and the retry decision. |
| `tls_client_verify` | 1 | `Verification` | Preserve the certificate rejection. |
| `tls_stream` | 1 | `Session` | Preserve the session start failure. |
| `url` | 5 | `UriReferenceResult`, `HttpUrlResult`, `UrlTextResult`, `UrlAuthorityResult`, `UrlPortResult` | Preserve URL parse errors. |

Exclusions:

- Error payloads and kinds (`*Error`, `*ErrorKind`, `*Failure`,
  `HttpExchangeRejection`, `AuthFailure`, `HttpRedirectNonFollow`,
  `TlsTranscriptError`, `Rejection`) are data.
- Plans, framing, intents, modes and policies: `HttpRequestBodyPlan`,
  `HttpResponseBodyPlan`, `HttpWireFraming`, `HttpRequestBodyIntent`,
  `HttpBodyFraming`, `HttpBodyCapability`, `HttpConnectCapability`,
  `HttpChunkedAuthorization`, `HttpResponseRequestMethod`, `HttpTlsMode`,
  `HttpTlsTrust`, `HttpTransportPolicy`, `HttpOverallDeadline`, the
  `HttpRedirect*Mode` and disclosure enums, `SecurityPlan`,
  `ValidationTime`, `UrlHost`, `UrlPart`, `HttpScheme` and other plain values.
- States, phases and stored reports: the body decoder, encoder, source and
  exchange phases and states, `HttpResponseTrailerParserState`, the transcript
  lifecycle, retry and boundary enums, the `tls_client` phase, end and slot
  enums, `tls_stream` `Health` and `Pump`, `PoolSlot`, `HttpTlsSessionConfig`,
  `RetrySlot`, `ChainSourceReport`, `AttemptHistory` and `ChainHead`.
- Inputs: `HttpExchangeControl`, `HttpExchangeInterest`,
  `HttpExchangeUploadInput`, `HttpExchangeDriveInput`, `ChainBodyInput`,
  `ChainUploadInput`, `HttpClientBody`, `HttpBodyScriptStep`, the auth
  write sinks `AuthWriter`, `FrameSink`, `IdleSink`, `UploadSink` and
  `HttpSecretSink`, `PoolAuthBody`, `HttpClientAuth`, `AuthHeld` and
  `tls_client/TransportStatus`.
- Observations and classifications: `tls_client/Event` (`poll` observes a
  borrowed client), `HttpBodyRemaining`, `HttpRedirectFilter`,
  `HttpBodyTerminalSignal`, `HttpBodyDisposition`, `HttpBodyCompletionKind`,
  the transport retry-safety, disposition and phase enums, and
  `HttpExchangeDisposition`, the success payload of a completed body.

The marks exposed six discards, all body owner closes. `http_client` binds
`_closed` where a terminal failure or a rejected request already outranks the
close status, and where the final response is returned (the client has no slot
for a close status). `tests/integration/http_pool.tl` now requires a clean
factory close on success and binds it before a panic. Every other consumer
already matched, propagated or bound its value. The marked files also drop 15
redundant reborrows.

## Crypto and remaining SSH results (#8197, crypto)

Mark 36 declarations at `d173ffac1`. Each is returned by an operation, and
dropping it loses a failure, a verification verdict or a progress decision.
Marker eligibility follows the returning API, not the spelling `Result`.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `stdlib/crypto_sha256` | 4 | `Sha256LengthResult`, `Sha256UpdateResult`, `Sha256FinalizeResult`, `Sha256FinalizeIntoResult` | Preserve length, update and finalize errors; a failed update leaves the state unchanged. |
| `stdlib/crypto_sha512` | 4 | `Sha512LengthResult`, `Sha512UpdateResult`, `Sha512FinalizeResult`, `Sha512FinalizeIntoResult` | As SHA-256. |
| `stdlib/crypto_sha1_git` | 4 | `GitSha1LengthResult`, `GitSha1UpdateResult`, `GitSha1FinalizeResult`, `GitSha1FinalizeIntoResult` | As SHA-256. |
| `stdlib/crypto_rsa_core` | 3 | `ResultRsaPublicKey`, `ResultRsaPublicBytes`, `RsaPublicKeyInputValidation` | Preserve key parsing, exponentiation and input validation errors. `RsaPublicKeyInputValidation` is the result of the allocation-free input check. |
| `stdlib/crypto_rsa_verify` | 2 | `RsaVerifyResult`, `RsaMgf1Result` | Preserve the verdict and hash or core failures. |
| `stdlib/crypto_p256` | 3 | `ResultP256Field`, `ResultP256Scalar`, `ResultP256PublicPoint` | Preserve parsing, inversion and point validation errors. |
| `stdlib/crypto_p256_ecdsa` | 2 | `P256EcdsaVerifyResult`, `EcdsaDerIntegerResult` | Preserve the verdict and DER rejection. |
| `stdlib/crypto_p256_ecdh` | 1 | `CandidateResult` | Preserve the owned candidate and draw failures. |
| `stdlib/crypto_ed25519` | 4 | `Ed25519KeyResult`, `Ed25519VerifyResult`, `Ed25519SignResult`, `PointResult` | Preserve key rejection, the verdict, signing errors and fixed-base failures. |
| `stdlib/crypto_operation_poll` | 1 | `Status` | `Stop` is a required cancellation or deadline decision. |
| `stdlib/ssh_codec` | 1 | `Result` | Preserve malformed payloads and disconnect or unknown-number outcomes. |
| `stdlib/ssh_kex_exchange` | 1 | `Admission` | Preserve host-key reply rejection. |
| `stdlib/ssh_proposal` | 1 | `Selection` | `NoMatch` is a negotiation failure. |
| `stdlib/ssh_transport` | 2 | `Send`, `SessionString` | Preserve refusal and backpressure; both `SessionString` variants own the caller's buffer. |
| `stdlib/ssh_userauth_client` | 1 | `Signing` | Preserve the unreadable session owner. |
| `stdlib/ssh_credentials` | 2 | `EnumerationStart`, `SigningStart` | Preserve the skip or abort preflight failure. |

The lint found two discards, both of the 32-byte `R` and key prefix updates in
`crypto_ed25519/verify`. They now propagate to `Ed25519HashFailure` like the
signer's chained updates; a 64-byte prefix cannot exceed the SHA-512 length
limit, so no output changes.

Exclusions:

- Error payloads and kinds (`Sha256Error`, `Sha512Error`, `GitSha1Error`,
  `RsaCoreErrorKind`, `P256ErrorKind`, `Ed25519Rejection`, `StopReason` and the
  other `*Error` enums) are data.
- `LimbWidth`, `SecretSize`, `RsaSignAlgorithm` and the `crypto_operation_poll`
  `Poll` input are data or inputs. `HkdfSha256Block` is cleanup-owned state.
- `ssh_aes128_gcm/SshStatus` is per-direction accounting stored in
  `SshUsage`; the marked seal and open results carry it.
- `ssh_transport/Received` (`Packet` or `Empty`) reports presence, and
  `ssh_userauth_client/Converted` classifies a provider identity format.
- `ssh_known_hosts/Decision` is policy data inside the known_hosts report.
- Driver steps and transitions (`ssh_session/Step` and `Decision`,
  `ssh_transport/Outcome`, `ssh_userauth_client/Reply` and
  `ssh_client_transport/Step`) stay with the driver step audit above.

`tests/cli/crypto-must-use.cases` checks a discarded, a handled and an
acknowledged result from each SHA, RSA, ECDSA and Ed25519 verifier and the
poll status, unmarked error and data controls, and the `ssh_transport` and
`ssh_proposal` carriers, through source imports.
