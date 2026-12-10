;# Explicit x86-64 Windows MSVC/UCRT import request (#7512). Plain data only:
;# the caller names the VC toolset and Windows SDK library roots, the selected
;# files, the exact toolset/SDK/UCRT versions and which CRT modes it supports.
;# Nothing here is discovered, probed or executed; #7513 discovery and the
;# `typelisp toolchain import-windows` command both lower into this request.
(import native_link_manifest_types as n)
(import stdlib.clone)
(import stdlib.eq)

(define windows-import-schema-version : u32
  (cast 1 : u32))

;: One compiler/linker family; the two are never mixed in one import.
(defenum WindowsToolFamily
  (FamilyMsvc)
  (FamilyLlvm))

;: The four documented CRT modes: `/MD`, `/MDd`, `/MT`, `/MTd`.
(defenum WindowsCrtMode
  (CrtMd)
  (CrtMdd)
  (CrtMt)
  (CrtMtd))

;: VC toolset `lib/x64`, SDK `ucrt/x64`, SDK `um/x64`, or a tool directory.
(defenum WindowsRootRole
  (VcLibRoot)
  (UcrtLibRoot)
  (UmLibRoot)
  (ToolRoot))

(defstruct WindowsImportRoot
  (id String)
  (role WindowsRootRole))

;: The three separately typed CRT library roles of each mode, the SDK system
;: import library, and the four tool identities.
(defenum WindowsFileRole
  (CrtStartupLib WindowsCrtMode)
  (VcruntimeLib WindowsCrtMode)
  (UcrtLib WindowsCrtMode)
  (Kernel32Lib)
  (CompilerTool)
  (LinkerTool)
  (ArchiverTool)
  (AssemblerTool))

(defstruct WindowsImportFile
  (id String)
  (role WindowsFileRole)
  (root-id String)
  (relative String))

(defenum WindowsModeContract
  (CrtSupported)
  (CrtUnsupported n.CapabilityReason))

(defstruct WindowsImportMode
  (mode WindowsCrtMode)
  (contract WindowsModeContract))

;: Typed `.drectve` rows read from one compile-only probe object of `mode`:
;: `/DEFAULTLIB` payloads and `key=value` `/FAILIFMISMATCH` payloads.
(defstruct WindowsDirectiveEvidence
  (mode WindowsCrtMode)
  (default-libs (__tl_dyn-array String))
  (mismatches (__tl_dyn-array String)))

(defstruct WindowsImportRequest
  (schema-version u32)
  (profile-id String)
  (profile-version u32)
  (family WindowsToolFamily)
  (toolset-version String)
  (sdk-version String)
  (ucrt-version String)
  (roots (__tl_dyn-array WindowsImportRoot))
  (files (__tl_dyn-array WindowsImportFile))
  (modes (__tl_dyn-array WindowsImportMode))
  (evidence (__tl_dyn-array WindowsDirectiveEvidence))
  (debug n.DebugPolicy)
  (hardening (__tl_dyn-array n.HardeningRow)))

;; Secure production of observations (rooted, full digest) is #7508.
(defstruct WindowsFileObservation
  (root-id String)
  (relative String)
  (regular bool)
  (size u64)
  (content n.ContentIdentity))

(defstruct WindowsImportBinding
  (roots (__tl_dyn-array n.NativeRootBinding))
  (observations (__tl_dyn-array WindowsFileObservation)))

;: Console and Windows-subsystem executables with narrow or wide entry, and
;: a DLL. A standalone import library is not a CRT output.
(defenum WindowsOutput
  (ConsoleExe)
  (ConsoleWideExe)
  (GuiExe)
  (GuiWideExe)
  (DllOutput))

(defenum WindowsProfileStatus
  (WindowsProfile
    n.NativeToolchainProfile
    (__tl_dyn-array u8)
    n.ContentIdentity)
  (WindowsNotSupported n.CapabilityReason))

(defstruct WindowsProfileOutcome
  (mode WindowsCrtMode)
  (output WindowsOutput)
  (status WindowsProfileStatus))

(defstruct WindowsToolIdentity
  (id String)
  (role WindowsFileRole)
  (root-id String)
  (relative String)
  (size u64)
  (content n.ContentIdentity))

(defstruct WindowsImportResult
  (profiles (__tl_dyn-array WindowsProfileOutcome))
  (tools (__tl_dyn-array WindowsToolIdentity)))

(defenum WindowsImportReason
  (UnknownSchemaVersion)
  (LimitExceeded)
  (InvalidVersion)
  (VersionConflict)
  (InvalidRoot)
  (UnboundRoot)
  (InvalidFile)
  (PathTraversal)
  (MissingObservation)
  (DuplicateObservation)
  (ObservationMismatch)
  (ContentMutation)
  (DuplicateRole)
  (SwappedLibrary)
  (MissingLibrary)
  (MissingTool)
  (MixedToolFamily)
  (InvalidMode)
  (MixedCrtDirective)
  (MissingDefaultLib)
  (InvalidEvidence)
  (ProfileInvalid))

(eq.gen WindowsImportReason)

(defstruct WindowsImportError
  (reason WindowsImportReason)
  (field String)
  (detail String))

(defenum WindowsImportOutcome
  (OkWindowsImport WindowsImportResult)
  (ErrWindowsImport WindowsImportError))

(clone.gen-clone WindowsCrtMode)

(clone.gen-clone WindowsFileRole)

(clone.gen-clone WindowsImportRoot)

(clone.gen-clone WindowsImportFile)