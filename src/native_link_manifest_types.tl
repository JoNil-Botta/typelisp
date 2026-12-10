;# Native-link v1 semantic records, consumed next by #7421/#7368 and the
;# object/link pipeline. Operational paths and tool locations belong to
;# Invocation only; a profile names its tools by logical root and digest.
;# Adding a field or variant changes the wire schema and requires a version
;# decision, golden update, validation and a named consumer.
(import stdlib.clone)

;: Version 2 adds tool rows, default search roots and the non-PIE dynamic
;: executable output.
(define profile-schema-version : u32
  (cast 2 : u32))

(defenum NativeTarget
  (LinuxX86_64)
  (WindowsX86_64))

(defenum NativeAbi
  (SysVAMD64)
  (WindowsAMD64))

(defenum NativeOutputKind
  (Relocatable)
  (FreestandingStaticExecutable)
  (StaticExecutable)
  (StaticPieExecutable)
  (PieExecutable)
  (DynamicExecutable)
  (StaticArchive)
  (ElfSharedObject)
  (PeDll)
  (MicrosoftImportLibrary))

(defenum NativeFileKind
  (ObjectFile)
  (StaticArchiveFile)
  (SharedObjectFile)
  (ImportLibraryFile)
  (LinkerScriptFile)
  (DefinitionFile)
  (VersionMapFile)
  (ResourceFile)
  (DebugFile)
  (PackageManifestFile)
  (RuntimeFile))

(defstruct ContentIdentity
  (algorithm-version u32)
  (sha256 (Array u8 32)))

(defenum ExpectedContent
  (UnspecifiedContent)
  (ExactContent ContentIdentity))

(defstruct NativePathRef
  (root-id String)
  (relative String)
  (kind NativeFileKind)
  (content ExpectedContent))

(defstruct LogicalRoot
  (id String)
  (identity ExpectedContent))

(defstruct ProfileIdentity
  (id String)
  (version u32)
  (content ContentIdentity))

(defstruct SourceSpan
  (start u64)
  (length u64))

(defenum NativeLinkProvenance
  (CommandLineOrigin u64)
  (SourceOrigin String String SourceSpan)
  (PackageOrigin NativePathRef String String u64)
  (DependencyOrigin String String NativePathRef String u64)
  (ArtifactOrigin String String u64)
  (ObjectDirectiveOrigin NativePathRef u64)
  (ProfileRowOrigin String String u64)
  (CompilerRuntimeOrigin String u64))

(defenum InputPosition
  (StartupInput)
  (EndInput)
  (DefaultInput)
  (RuntimeInput))

(defenum LibraryPreference
  (PreferStatic)
  (PreferDynamic))

(defenum RetentionKind
  (RetainSymbol)
  (RetainSection))

(defenum DefaultLibraryAction
  (InsertDefaultLibrary)
  (SuppressDefaultLibrary)
  (SuppressAllDefaultLibraries))

(defstruct NativeSectionAttributes
  (read bool)
  (write bool)
  (execute bool)
  (shared bool)
  (discardable bool))

(defenum NativeDirective
  (IncludeDirective String)
  (AliasDirective String String)
  (AlternateNameDirective String String)
  (MergeSectionDirective String String)
  (SectionAttributesDirective String NativeSectionAttributes))

(defenum ExportVisibility
  (ExportDefault)
  (ExportHidden)
  (ExportProtected))

(defstruct NativeExport
  (name String)
  (alias String)
  (ordinal u32)
  (data bool)
  (visibility ExportVisibility))

(defstruct ExternalCompatibilityArg
  (argv-element String))

(defenum EntryPolicy
  (NoEntry)
  (CompilerEntry String)
  (RuntimeEntry String)
  (NamedEntry String))

(defenum StartupPolicy
  (NoStartup)
  (CompilerStartup String)
  (ProfileStartup)
  (CrtStartup String))

(defenum UnresolvedPolicy
  (RejectUnresolved)
  (AllowSharedUnresolved)
  (AllowAllUnresolved))

(defenum SectionGcPolicy
  (KeepAllSections)
  (CollectUnusedSections))

(defenum ExportPolicy
  (ExplicitExports)
  (ExportAllGlobals)
  (ExportDynamicGlobals))

(defenum InterpreterPolicy
  (NoInterpreter)
  (ProfileInterpreter)
  (ExplicitInterpreter NativePathRef))

(defenum WindowsSubsystem
  (NoWindowsSubsystem)
  (ConsoleSubsystem)
  (GuiSubsystem)
  (NativeSubsystem))

(defstruct WindowsImagePolicy
  (subsystem WindowsSubsystem)
  (image-base u64)
  (section-alignment u64)
  (file-alignment u64)
  (stack-reserve u64)
  (stack-commit u64)
  (heap-reserve u64)
  (heap-commit u64))

(defenum DebugForm
  (NoDebug)
  (DwarfDebug)
  (CodeViewDebug))

(defenum BuildIdPolicy
  (NoBuildId)
  (ContentBuildId)
  (ExplicitBuildId String))

(defenum PdbPolicy
  (NoPdb)
  (LogicalPdb NativePathRef))

(defstruct DebugPolicy
  (form DebugForm)
  (build-id BuildIdPolicy)
  (pdb PdbPolicy)
  (deterministic bool))

(defenum HardeningFeature
  (PositionIndependent)
  (AddressRandomization)
  (NoExecute)
  (NonExecutableStack)
  (Relro)
  (ControlFlowGuard)
  (Cet)
  (EhContinuation)
  (StackProtector))

(defenum HardeningRequirement
  (Required)
  (Off)
  (Forbidden))

;: The contract a Linux profile names to require ELF linker hardening rows
;: it attests: `Relro` (`-z relro`) and `NonExecutableStack`
;: (`-z noexecstack`).
(define elf-hardening-contract : String
  "typelisp.elf-linker-hardening.v1")

;: The contract a Linux profile names to require full RELRO: a `Relro` row
;: with immediate binding (`-z relro -z now`).
(define elf-full-relro-contract : String
  "typelisp.elf-linker-full-relro.v1")

(defstruct HardeningRow
  (feature HardeningFeature)
  (requirement HardeningRequirement)
  (schema-id String)
  (helper-id String))

(defenum NativeControl
  (EntryControl EntryPolicy)
  (StartupControl StartupPolicy)
  (UnresolvedControl UnresolvedPolicy)
  (SectionGcControl SectionGcPolicy)
  (ExportsControl ExportPolicy)
  (SonameControl String)
  (InterpreterControl InterpreterPolicy)
  (RpathControl NativePathRef)
  (RunpathControl NativePathRef)
  (WindowsImageControl WindowsImagePolicy)
  (DebugControl DebugPolicy)
  (HardeningControl HardeningRow))

(defenum NativeEventPayload
  (FileInput NativePathRef)
  (LibraryLookup String)
  (SearchRoot String)
  (BeginGroup u64)
  (EndGroup u64)
  (BeginWholeArchive u64)
  (EndWholeArchive u64)
  (BeginPreference u64 LibraryPreference)
  (EndPreference u64)
  (ForcedUndefined String)
  (RetainedRoot RetentionKind String)
  (DefaultLibrary DefaultLibraryAction String)
  ;; The bool is the input's as-needed state (`ProfileInput.as-needed`).
  (ProfileFileInput InputPosition NativePathRef bool)
  (RuntimeRoot String)
  (Directive NativeDirective)
  (Export NativeExport)
  (DefinitionInput NativePathRef)
  (VersionMapInput NativePathRef)
  (ResourceInput NativePathRef)
  (SystemImportRequest SystemImport)
  (ExternalArgument ExternalCompatibilityArg)
  (Control NativeControl))

(defstruct NativeLinkEvent
  (ordinal u64)
  (id String)
  (provenance NativeLinkProvenance)
  (payload NativeEventPayload))

(defenum ReproducibilityPolicy
  (HermeticInputs)
  (ExplicitExternalCompatibility))

(defstruct NativeLinkManifest
  (schema-version u32)
  (extension-version u32)
  (target NativeTarget)
  (target-triple String)
  (abi NativeAbi)
  (output NativeOutputKind)
  (artifact-id String)
  (profile ProfileIdentity)
  (reproducibility ReproducibilityPolicy)
  (roots (__tl_dyn-array LogicalRoot))
  (events (__tl_dyn-array NativeLinkEvent)))

(defenum RuntimeFamily
  (CompilerFreestanding)
  (GlibcRuntime)
  (MuslRuntime)
  (MsvcRuntime)
  (UcrtRuntime))

(defstruct RuntimeVersion
  (major u32)
  (minor u32)
  (patch u32))

(defenum CapabilityKind
  (ObjectInputs)
  (ArchiveInputs)
  (SharedInputs)
  (ImportLibraryInputs)
  (LibrarySearch)
  (Groups)
  (WholeArchive)
  (StaticDynamicPreference)
  (DefaultLibraries)
  (Directives)
  (Exports)
  (DefinitionFiles)
  (VersionMaps)
  (Resources)
  (Tls)
  (Ifunc)
  (Constructors)
  (Unwind)
  (Dwarf)
  (CodeView)
  (Relocations)
  (DelayLoad)
  (ExternalArguments)
  (RuntimeHelpers)
  (SystemImports)
  (OutputRelocatable)
  (OutputFreestandingStatic)
  (OutputStatic)
  (OutputStaticPie)
  (OutputPie)
  (OutputDynamic)
  (OutputArchive)
  (OutputElfDso)
  (OutputPeDll)
  (OutputImportLibrary))

(defenum CapabilityReason
  (Implemented)
  (CompilerFreestandingOnly)
  (TargetMismatch)
  (RequiresSealedRuntime)
  (RequiresTargetConsumer)
  (NotImplemented)
  (ExternalAdapterOnly)
  (UnsupportedHardening))

(defenum CapabilitySupport
  (Supported CapabilityReason)
  (Unsupported CapabilityReason))

(defstruct CapabilityRow
  (kind CapabilityKind)
  (support CapabilitySupport)
  (schema-id String)
  (helper-id String))

(defstruct ProfileFile
  (id String)
  (path NativePathRef))

;: `as-needed` marks a shared object that records DT_NEEDED only when it
;: resolves a reference (GNU ld/lld `--as-needed`); never set on another kind.
(defstruct ProfileInput
  (position InputPosition)
  (file-id String)
  (as-needed bool)
  (provenance NativeLinkProvenance))

(defstruct SystemImport
  (symbol String)
  (dll String))

(defenum ProfileToolRole
  (AssemblerRole)
  (ArchiverRole)
  (LinkerRole)
  (DriverRole))

;: A tool the profile was imported with: the real file beneath a logical root
;: (never a symlink), its exact size and SHA-256.
(defstruct ProfileTool
  (id String)
  (role ProfileToolRole)
  (root-id String)
  (relative String)
  (size u64)
  (content ContentIdentity))

;: A default library search directory beneath a logical root, in search
;: order; an empty `relative` names the root itself.
(defstruct ProfileSearchRoot
  (root-id String)
  (relative String))

(defstruct NativeToolchainProfile
  (schema-version u32)
  (extension-version u32)
  (id String)
  (version u32)
  (target NativeTarget)
  (target-triple String)
  (abi NativeAbi)
  (runtime RuntimeFamily)
  (runtime-floor RuntimeVersion)
  (outputs (__tl_dyn-array NativeOutputKind))
  (roots (__tl_dyn-array LogicalRoot))
  (files (__tl_dyn-array ProfileFile))
  (inputs (__tl_dyn-array ProfileInput))
  (tools (__tl_dyn-array ProfileTool))
  (search-roots (__tl_dyn-array ProfileSearchRoot))
  (runtime-identities (__tl_dyn-array String))
  (entry EntryPolicy)
  (startup StartupPolicy)
  (windows WindowsImagePolicy)
  (interpreter InterpreterPolicy)
  (imports (__tl_dyn-array SystemImport))
  (debug DebugPolicy)
  (capabilities (__tl_dyn-array CapabilityRow))
  (hardening (__tl_dyn-array HardeningRow)))

(defstruct NativeLinkSemanticInput
  (manifest NativeLinkManifest)
  (profile NativeToolchainProfile))

(clone.gen-clone NativePathRef)

(clone.gen-clone LogicalRoot)

(clone.gen-clone ProfileIdentity)

(clone.gen-clone NativeLinkProvenance)

(clone.gen-clone NativeDirective)

(clone.gen-clone NativeExport)

(clone.gen-clone ExternalCompatibilityArg)

(clone.gen-clone EntryPolicy)

(clone.gen-clone StartupPolicy)

(clone.gen-clone InterpreterPolicy)

(clone.gen-clone BuildIdPolicy)

(clone.gen-clone PdbPolicy)

(clone.gen-clone DebugPolicy)

(clone.gen-clone HardeningRow)

(clone.gen-clone NativeControl)

(clone.gen-clone SystemImport)

(clone.gen-clone NativeEventPayload)

(clone.gen-clone NativeLinkEvent)

(clone.gen-clone NativeLinkManifest)

(clone.gen-clone CapabilityRow)

(clone.gen-clone ProfileFile)

(clone.gen-clone ProfileInput)

(clone.gen-clone ProfileTool)

(clone.gen-clone ProfileSearchRoot)

(clone.gen-clone NativeToolchainProfile)

(clone.gen-clone NativeLinkSemanticInput)

(defstruct NativeRootBinding
  (root-id String)
  (host-path String))

(defstruct NativeLinkInvocation
  (roots (__tl_dyn-array NativeRootBinding))
  (output-host-path String)
  (tool-host-path String)
  (worker-count u32))

(defstruct PresentationOptions
  (show-content-identities bool))