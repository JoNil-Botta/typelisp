;# Explicit x86-64 Linux glibc/musl import request (#7510). Plain data only:
;# the caller names logical roots, selected files, ordered per-mode rows and
;# capability evidence. Nothing here is discovered, probed or executed.
(import native_link_manifest_types as n)
(import stdlib.clone)
(import stdlib.eq)

;: Version 2 adds per-mode evidence, default search roots and tool rows.
(define linux-import-schema-version : u32
  (cast 2 : u32))

(defenum LinuxRuntime
  (LinuxGlibc)
  (LinuxMusl))

(defenum LinuxRootRole
  (SysrootRoot)
  (CompilerRuntimeRoot)
  (ToolsRoot)
  ;; A default library search directory outside the other roots, bound
  ;; machine-locally to the directory itself; it holds no file rows.
  (LibrarySearchRoot))

(defstruct LinuxImportRoot
  (id String)
  (role LinuxRootRole))

(defenum LinuxFileRole
  (Crt1)
  (Scrt1)
  (Rcrt1)
  (Crti)
  (Crtn)
  (CrtBegin)
  (CrtBeginS)
  (CrtBeginT)
  (CrtEnd)
  (CrtEndS)
  (LibcArchive)
  (LibcShared)
  (LibcNonshared)
  (Libgcc)
  (LibgccEh)
  (LibgccShared)
  (Loader)
  ;; A runtime library the driver adds beyond the fixed schedule (GCC's
  ;; libatomic), admitted only from `driver-runtime-library-names`.
  (DriverRuntimeLibrary)
  (Assembler)
  (Archiver)
  (Linker)
  (Driver))

(defstruct LinuxImportFile
  (id String)
  (role LinuxFileRole)
  (root-id String)
  (relative String))

(defenum LinuxModeKind
  (ModeRelocatable)
  (ModeDynNonPie)
  (ModePie)
  (ModeStatic)
  (ModeStaticPie)
  (ModeDso))

;: `as-needed` carries the link plan's as-needed state for a shared object
;: row (`AS_NEEDED(...)`, `--as-needed`); it is never set on another kind.
(defstruct LinuxModeRow
  (position n.InputPosition)
  (file-id String)
  (as-needed bool))

;: `LoaderFile` names the selected loader file and the absolute runtime
;: spelling PT_INTERP records (the driver's `-dynamic-linker` operand, e.g.
;: `/lib64/ld-linux-x86-64.so.2`), which need not be the loader's resolved
;: path beneath its root.
(defenum LinuxInterpreter
  (NoLinuxInterpreter)
  (LoaderFile String String))

(defstruct LinuxModeSupport
  (rows (__tl_dyn-array LinuxModeRow))
  (interpreter LinuxInterpreter)
  (entry n.EntryPolicy)
  (hardening (__tl_dyn-array n.HardeningRow)))

(defenum LinuxModeContract
  (ModeSupported LinuxModeSupport)
  (ModeUnsupported n.CapabilityReason))

(defstruct LinuxImportMode
  (kind LinuxModeKind)
  (contract LinuxModeContract))

(defenum LinuxEvidenceKind
  (TlsEvidence)
  (IfuncEvidence)
  (ConstructorEvidence)
  (UnwindEvidence))

;; Supported rows cite the selected files that carry the evidence and name
;; the modes it holds for; it never extends to another mode.
(defstruct LinuxEvidenceRow
  (kind LinuxEvidenceKind)
  (support n.CapabilitySupport)
  (modes (__tl_dyn-array LinuxModeKind))
  (file-ids (__tl_dyn-array String)))

(defstruct LinuxImportRequest
  (schema-version u32)
  (profile-id String)
  (profile-version u32)
  (target n.NativeTarget)
  (target-triple String)
  (abi n.NativeAbi)
  (runtime LinuxRuntime)
  (runtime-floor n.RuntimeVersion)
  (roots (__tl_dyn-array LinuxImportRoot))
  (files (__tl_dyn-array LinuxImportFile))
  (modes (__tl_dyn-array LinuxImportMode))
  (evidence (__tl_dyn-array LinuxEvidenceRow))
  (search-roots (__tl_dyn-array n.ProfileSearchRoot))
  (debug n.DebugPolicy))

(defenum LinuxObservedKind
  (ObservedObject)
  (ObservedArchive)
  (ObservedSharedObject)
  (ObservedExecutable)
  (ObservedSymlink)
  (ObservedOther))

;; Secure production of observations (rooted, no-follow, full digest) is #7508.
(defstruct LinuxFileObservation
  (root-id String)
  (relative String)
  (kind LinuxObservedKind)
  (size u64)
  (content n.ContentIdentity))

(defstruct LinuxImportBinding
  (roots (__tl_dyn-array n.NativeRootBinding))
  (observations (__tl_dyn-array LinuxFileObservation)))

(defenum LinuxUnsupportedReason
  (DeclaredUnsupported n.CapabilityReason))

(defenum LinuxModeStatus
  (ModeProfile n.NativeToolchainProfile (__tl_dyn-array u8) n.ContentIdentity)
  (ModeNotSupported LinuxUnsupportedReason))

(defstruct LinuxModeOutcome
  (kind LinuxModeKind)
  (status LinuxModeStatus))

;: Every mode profile carries the tool rows.
(defstruct LinuxImportResult
  (modes (__tl_dyn-array LinuxModeOutcome)))

(defenum LinuxImportReason
  (UnknownSchemaVersion)
  (LimitExceeded)
  (InvalidTarget)
  (MixedRuntimeFamily)
  (InvalidRoot)
  (UnboundRoot)
  (InvalidFile)
  (PathTraversal)
  (MissingObservation)
  (DuplicateObservation)
  (ObservationMismatch)
  (ContentMutation)
  (InvalidTool)
  (InvalidMode)
  (UndeclaredRow)
  (MissingRow)
  (DuplicateRow)
  (SwappedRow)
  (EmptySupportedMode)
  (InvalidInterpreter)
  (InvalidEntry)
  (MissingEvidence)
  (InvalidEvidence)
  (ProfileInvalid))

(eq.gen LinuxImportReason)

(defstruct LinuxImportError
  (reason LinuxImportReason)
  (field String)
  (detail String))

(defenum LinuxImportOutcome
  (OkLinuxImport LinuxImportResult)
  (ErrLinuxImport LinuxImportError))

(clone.gen-clone LinuxImportRoot)

(clone.gen-clone LinuxImportFile)

(clone.gen-clone LinuxModeRow)

(clone.gen-clone LinuxInterpreter)

(clone.gen-clone LinuxModeSupport)

(clone.gen-clone LinuxModeContract)

(clone.gen-clone LinuxImportMode)

(clone.gen-clone LinuxEvidenceRow)

(clone.gen-clone LinuxImportRequest)

(clone.gen-clone LinuxFileObservation)