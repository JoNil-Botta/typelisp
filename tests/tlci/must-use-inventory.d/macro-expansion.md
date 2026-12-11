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
[`src/compiler_typecheck_macro_must_use_tests.tl`](../../../src/compiler_typecheck_macro_must_use_tests.tl)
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
