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
| `compiler_windows_coff_core` | 1 | `ResultCompilerWindowsBatchArtifact` | 6 | `CoffObject` and `Assembly` are selected artifacts; `Err` is fatal and keeps its diagnostic. Assembly is selected before serialization. `compiler-windows-batch-coff-artifact` maps a COFF serializer `Err` to a fatal object-assembly diagnostic, never to `Assembly`, and its inline test checks that. |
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
