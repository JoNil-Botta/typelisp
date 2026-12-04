# CTFE and TLCI must-use inventory

The semantic lint requires callers to consume a marked value or acknowledge it
with an underscore-prefixed binding. The decisions below cover handwritten
carriers in the owned CTFE and TLCI modules at `c0c01648b`.

## CTFE (#7591)

Mark 25 declarations in `src/compiler_ctfe.tl`.

| Role | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| Evaluation | 3 | `ResultCtfe`, `ResultCtfeUnit`, `ResultCtfeIfOperand` | Preserve diagnostics and carry forward the value, syntax pools or remaining fuel where applicable. |
| Quote and construction | 16 | `ResultCtfeQuoteExpr`, `ResultCtfeQuoteExprList`, `ResultCtfeQuoteType`, `ResultCtfeQuoteTypeList`, `ResultCtfeQuoteLifetimeList`, `ResultCtfeQuoteMaybeType`, `ResultCtfeQuotePattern`, `ResultCtfeQuotePatternList`, `ResultCtfeQuotePatternBuild`, `ResultCtfeQuoteParams`, `ResultCtfeQuoteParamsBuild`, `ResultCtfeQuoteLetBindings`, `ResultCtfeQuoteLetBindingsBuild`, `ResultCtfeQuoteResourceBindings`, `ResultCtfeQuoteResourceBindingsBuild`, `CtfeBuilt` | Preserve the first construction diagnostic and any syntax or fuel carried by success. `CtfeBuilt` carries authored errors across both the interpreted evaluator and native callbacks. |
| Reflection lookup | 3 | `ResultCtfeNameLookup`, `ResultCtfeTypeLookup`, `ResultCtfeTypeListLookup` | Preserve lookup failures, including invalid indices. |
| Argument validation | 3 | `ResultCtfeTypeArg`, `ResultCtfeStringArg`, `ResultCtfeNameArg` | Preserve validation diagnostics and carry forward remaining fuel. |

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
`CtfeReflectInfo`, `CtfeReflectCleanup` and `CtfeSyntaxLeaf` describe
metadata or syntax kinds. The `result_ctfe_i64_arg` family is generated.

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

## Scope and verification

Nine original #7460 declarations remain in other owners' files.

| Owner | Declarations |
| --- | --- |
| `compiler_surface_ast` | `ResultSurfaceAstHydration` |
| `compiler_surface_facts` | `ResultSurfaceTypecheckFacts`, `ResultSurfaceTypecheckFactsBuilder` |
| `compiler_surface_hydrate` | `ResultCompilerSurfaceKey`, `ResultCompilerSurfaceHydration` |
| `compiler_surface_identity` | `ResultSurfaceIdentityPayload`, `ResultSurfaceIdentityHydration` |
| `tools/embedded-stdlib-tlci/prelude_surface_producer.tl` | `ResultPreludeSurface`, `ResultPreludeSurfaceFacts` |

The replacement embedded codec has five live candidates outside this rollout:
`ResultCompilerEmbeddedStdlibTlciCodecModel`,
`ResultCompilerEmbeddedStdlibTlciFrames`,
`ResultCompilerEmbeddedStdlibTlciFramesImages`,
`ResultCompilerEmbeddedStdlibTlciFramesGroup` and
`ResultCompilerEmbeddedStdlibTlciFramesBuild`. The remaining #7460 work
includes those candidates, the nine declarations above and marker parity
for their generated and native paths. Generated Result declaration templates
belong to #7361. Wiring a CTFE inventory-drift gate also requires changes
outside these modules and their fixtures.

Run the dedicated lint transcript with
`TYPELISP_BIN=target/bootstrap-fixpoint/stage3 scripts/verify-codegen-cases.sh tests/tlci/must-use.cases`.
It exercises actual imported carriers, including a fallible optional lookup,
through source imports and hydrated interfaces. A second lint job verifies an
acknowledgement, a match and an excluded CTFE observation. The TLCI format
corpus separately verifies exact wire bytes and
diagnostics. The existing loader fault matrix covers first-error and
secondary-release handling and revocation of stale copied handles.
