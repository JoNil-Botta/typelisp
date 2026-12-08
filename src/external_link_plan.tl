;# GNU/Linux external tool plans (#7422). A plan is rendered only from an
;# admitted manifest and profile, explicit root and tool bindings, exact
;# environment rows and a caller-private output path. This module is pure: it
;# never reads files, the environment, PATH or the working directory, and it
;# never spawns. `external_link_plan_exec` checks identities and runs a plan;
;# `external_link_plan_c` adds the glibc/musl C-runtime modes (#7548).
;#
;# Each manifest event renders at its own position. Scopes keep their manifest
;# order and are never rebuilt by sorting. A field the selected tool cannot
;# preserve is a typed rejection before anything runs.
(import native_link_manifest_types as n)
(import native_link_manifest_core as core)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.vector)
(import (vector.vector String) as svec)

(defenum ExternalToolRole
  (AssemblerTool)
  (ArchiverTool)
  (LinkerTool))

;: GCC and Clang drivers are admitted only by C-runtime profiles.
(defenum ExternalToolFlavor
  (GnuAs)
  (LlvmMc)
  (GnuAr)
  (LlvmAr)
  (GnuLd)
  (LldElf)
  (GccDriver)
  (ClangDriver))

;: `host-path` is absolute; it is never looked up on PATH. `content` must be an
;: exact identity: an unsealed tool is rejected.
(defstruct ExternalToolBinding
  (flavor ExternalToolFlavor)
  (host-path String)
  (content n.ExpectedContent))

(defstruct ExternalEnvRow
  (name String)
  (value String))

;: `helpers` binds the linker a driver flavor runs; direct tools take none.
(defstruct ExternalLinkRequest
  (input n.NativeLinkSemanticInput)
  (roots (__tl_dyn-array n.NativeRootBinding))
  (tool ExternalToolBinding)
  (helpers (__tl_dyn-array ExternalToolBinding))
  (env (__tl_dyn-array ExternalEnvRow))
  (output String))

(defenum ExternalFileShape
  (ElfFile)
  (ArchiveFile)
  (AnyFile))

;: One file the exec layer resolves beneath `root-host` before spawning.
(defstruct ExternalFileCheck
  (root-host String)
  (relative String)
  (shape ExternalFileShape)
  (content n.ExpectedContent))

(defstruct ExternalStep
  (role ExternalToolRole)
  (tool ExternalToolBinding)
  (helpers (__tl_dyn-array ExternalToolBinding))
  (argv svec.Vec)
  (env (__tl_dyn-array ExternalEnvRow))
  (inputs (__tl_dyn-array ExternalFileCheck))
  (input-count i64)
  (output String))

(defenum ExternalRejectReason
  (InvalidManifest)
  (UnsupportedProfile)
  (UnsupportedOutput)
  (UnsupportedEvent)
  (UnsupportedScope)
  (UnsealedTool)
  (ToolMismatch)
  (AmbientEnvironment)
  (MissingRootBinding)
  (UnsafeArgument)
  (InvalidOutputPath))

;: `ordinal` is the manifest event ordinal, or -1 for request fields.
(defstruct ExternalRejection
  (reason ExternalRejectReason)
  (ordinal i64)
  (detail String))

(clone.gen-clone ExternalRejection)

(defenum ExternalPlanResult
  (ExternalPlanned ExternalStep)
  (ExternalRejected ExternalRejection))

(defenum ExternalCheck
  (ExternalFine)
  (ExternalReject ExternalRejection))

;: Which manifest events a link mode admits. The C module selects `CRuntime`.
(defenum ExternalLinkMode
  (FreestandingLink)
  (CRuntimeLink))

(define (reason-name [reason : (& reason ExternalRejectReason)]) : String
  (match reason
    [(InvalidManifest) "invalid-manifest"]
    [(UnsupportedProfile) "unsupported-profile"]
    [(UnsupportedOutput) "unsupported-output"]
    [(UnsupportedEvent) "unsupported-event"]
    [(UnsupportedScope) "unsupported-scope"]
    [(UnsealedTool) "unsealed-tool"]
    [(ToolMismatch) "tool-mismatch"]
    [(AmbientEnvironment) "ambient-environment"]
    [(MissingRootBinding) "missing-root-binding"]
    [(UnsafeArgument) "unsafe-argument"]
    [(InvalidOutputPath) "invalid-output-path"]))

(define (flavor-name [flavor : (& flavor ExternalToolFlavor)]) : String
  (match flavor
    [(GnuAs) "gnu-as"]
    [(LlvmMc) "llvm-mc"]
    [(GnuAr) "gnu-ar"]
    [(LlvmAr) "llvm-ar"]
    [(GnuLd) "gnu-ld"]
    [(LldElf) "lld"]
    [(GccDriver) "gcc"]
    [(ClangDriver) "clang"]))

(define (reject
  [reason : ExternalRejectReason]
  [ordinal : i64]
  [detail : String]) : ExternalCheck
  (ExternalReject (ExternalRejection reason ordinal detail)))

(define (driver? [flavor : (& flavor ExternalToolFlavor)]) : bool
  (match flavor
    [(or (GccDriver) (ClangDriver)) true]
    [_ false]))

(define (flavor-role?
  [flavor : (& flavor ExternalToolFlavor)]
  [role : (& role ExternalToolRole)]) : bool
  (match role
    [(AssemblerTool)
      (match flavor
        [(or (GnuAs) (LlvmMc)) true]
        [_ false])]
    [(ArchiverTool)
      (match flavor
        [(or (GnuAr) (LlvmAr)) true]
        [_ false])]
    [(LinkerTool)
      (match flavor
        [(or (GnuLd) (LldElf) (GccDriver) (ClangDriver)) true]
        [_ false])]))

(define (has-byte? [text : (& text str)] [byte : char]) : bool
  (>= (string.index-of-byte text 0 (cast byte : u8)) 0))

(define (starts-with? [text : (& text str)] [prefix : (& prefix str)]) : bool
  (string.is-string-prefix-at text prefix 0))

;: A rendered path must not read as an option or response file.
(define (safe-path? [path : (& path str)]) : bool
  (and
    (> (string.string-length path) 0)
    (not (starts-with? path "-"))
    (not (starts-with? path "@"))
    (not (has-byte? path (cast 0 : char)))
    (not (has-byte? path '\n'))))

(define (check-tool
  [tool : (& tool ExternalToolBinding)]
  [role : ExternalToolRole]) : ExternalCheck
  (cond
    [(not (flavor-role? (& tool.flavor) (& role)))
      (reject
        (ToolMismatch)
        -1
        (str_cat.str-cat
          (flavor-name (& tool.flavor))
          " cannot serve this tool role"))]
    [(or
        (not (starts-with? (& tool.host-path) "/"))
        (not (safe-path? (& tool.host-path))))
      (reject
        (UnsealedTool)
        -1
        "tool binding must be an absolute host path; PATH is never searched")]
    [else
      (match (& tool.content)
        [(n.ExactContent _) (ExternalFine)]
        [(n.UnspecifiedContent)
          (reject
            (UnsealedTool)
            -1
            (str_cat.str-cat
              "tool "
              (string.copy (& tool.host-path))
              " has no sealed content identity"))])]))

;; Variables that let the parent environment steer tool or loader lookup,
;; locale or compiler driver behaviour.
(define (ambient-name? [name : (& name str)]) : bool
  (or
    (string.eq name "PATH")
    (string.eq name "LIBRARY_PATH")
    (string.eq name "COMPILER_PATH")
    (string.eq name "CPATH")
    (string.eq name "LANG")
    (string.eq name "LANGUAGE")
    (string.eq name "TMPDIR")
    (string.eq name "SOURCE_DATE_EPOCH")
    (starts-with? name "LD_")
    (starts-with? name "LC_")
    (starts-with? name "GCC_")
    (starts-with? name "CCC_")
    (starts-with? name "CLANG_")
    (starts-with? name "TYPELISP_")))

(define (check-env [rows : (& r (__tl_dyn-array ExternalEnvRow))]) : ExternalCheck
  (for [i (iterator.range 0 (array-length rows))]
    (let
      [name : (& r str) (& (array-ref (deref rows) i).name)]
      (cond
        [(or
            (= (string.string-length name) 0)
            (has-byte? name '=')
            (has-byte? name (cast 0 : char))
            (has-byte? (& (array-ref rows i).value) (cast 0 : char)))
          (return (reject (AmbientEnvironment) -1 "malformed environment row"))]
        [(ambient-name? name)
          (return
            (reject
              (AmbientEnvironment)
              -1
              (str_cat.str-cat
                "environment row "
                (string.copy name)
                " is ambient tool state")))]
        [else
          (for [j (iterator.range 0 i)]
            (when
              (string.eq name (& (array-ref rows j).name))
              (return
                (reject (AmbientEnvironment) -1 "duplicate environment row"))))])))
  (ExternalFine))

(define (check-roots [roots : (& r (__tl_dyn-array n.NativeRootBinding))]) : ExternalCheck
  (for [i (iterator.range 0 (array-length roots))]
    (let
      [root : (& r n.NativeRootBinding) (& (array-ref (deref roots) i))]
      (when
        (not (safe-path? (& root.host-path)))
        (return
          (reject (MissingRootBinding) -1 "root binding host path is unsafe")))
      (for [j (iterator.range 0 i)]
        (when
          (string.eq (& root.root-id) (& (array-ref roots j).root-id))
          (return (reject (MissingRootBinding) -1 "duplicate root binding"))))))
  (ExternalFine))

(define (copy-tool [tool : (& tool ExternalToolBinding)]) : ExternalToolBinding
  (ExternalToolBinding
    (clone.deep tool.flavor)
    (string.copy (& tool.host-path))
    (clone.deep tool.content)))

(define (copy-tools [tools : (& tools (__tl_dyn-array ExternalToolBinding))]) : (__tl_dyn-array
    ExternalToolBinding)
  (let
    [out : (__tl_dyn-array ExternalToolBinding)
      (__tl_make-array ExternalToolBinding (array-length tools))]
    (for [i (iterator.range 0 (array-length tools))]
      (set! (array-ref out i) (copy-tool (& (array-ref (deref tools) i)))))
    out))

(define (copy-env [rows : (& rows (__tl_dyn-array ExternalEnvRow))]) : (__tl_dyn-array
    ExternalEnvRow)
  (let
    [out : (__tl_dyn-array ExternalEnvRow)
      (__tl_make-array ExternalEnvRow (array-length rows))]
    (for [i (iterator.range 0 (array-length rows))]
      (set!
        (array-ref out i)
        (ExternalEnvRow
          (string.copy (& (array-ref (deref rows) i).name))
          (string.copy (& (array-ref (deref rows) i).value)))))
    out))

(define (new-step
  [role : ExternalToolRole]
  [tool : (& tool ExternalToolBinding)]
  [helpers : (& helpers (__tl_dyn-array ExternalToolBinding))]
  [env : (& env (__tl_dyn-array ExternalEnvRow))]
  [capacity : i64]
  [output : (& output str)]) : ExternalStep
  (ExternalStep
    role
    (copy-tool tool)
    (copy-tools helpers)
    (svec.new)
    (copy-env env)
    (__tl_make-array ExternalFileCheck capacity)
    0
    (string.copy output)))

(define (arg! [step : (&mut step ExternalStep)] [text : (& text str)]) : unit
  (svec.push-ref! (&mut step.argv) (string.copy text)))

;: A linker option; a driver receives it through one `-Wl,` element.
(define (option! [step : (&mut step ExternalStep)] [text : (& text str)]) : unit
  (if (driver? (& step.tool.flavor))
    (svec.push-ref! (&mut step.argv) (str_cat.str-cat "-Wl," text))
    (arg! step text)))

;: An option with a separate value. Commas would split a `-Wl,` element.
(define (option-value!
  [step : (&mut step ExternalStep)]
  [flag : (& flag str)]
  [value : (& value str)]
  [ordinal : i64]) : ExternalCheck
  (when
    (or
      (not (safe-path? value))
      (and (driver? (& step.tool.flavor)) (has-byte? value ',')))
    (return
      (reject
        (UnsafeArgument)
        ordinal
        (str_cat.str-cat "unsafe value for " flag))))
  (if (driver? (& step.tool.flavor))
    (svec.push-ref! (&mut step.argv) (str_cat.str-cat "-Wl," flag "," value))
    (begin
      (arg! step flag)
      (arg! step value)))
  (ExternalFine))

(define (root-host
  [roots : (& roots (__tl_dyn-array n.NativeRootBinding))]
  [id : (& id str)]) : (Tuple bool String)
  (for [i (iterator.range 0 (array-length roots))]
    (when
      (string.eq id (& (array-ref roots i).root-id))
      (return (tuple true (string.copy (& (array-ref roots i).host-path))))))
  (tuple false ""))

(define (join-host [root : (& root str)] [relative : (& relative str)]) : String
  (if (string.is-string-prefix-at root "/" (- (string.string-length root) 1))
    (str_cat.str-cat root relative)
    (str_cat.str-cat root "/" relative)))

(define (shape-of [kind : (& kind n.NativeFileKind)]) : ExternalFileShape
  (match kind
    [(or (n.ObjectFile) (n.SharedObjectFile)) (ElfFile)]
    [(n.StaticArchiveFile) (ArchiveFile)]
    [_ (AnyFile)]))

;: Resolve `path` through its root binding, record the pre-spawn check and
;: append the host path as one argv element.
(define (file!
  [step : (&mut step ExternalStep)]
  [roots : (& roots (__tl_dyn-array n.NativeRootBinding))]
  [path : (& path n.NativePathRef)]
  [ordinal : i64]) : ExternalCheck
  (let
    [bound : (Tuple bool String) (root-host roots (& path.root-id))]
    (when
      (not (tuple-ref bound 0))
      (return
        (reject
          (MissingRootBinding)
          ordinal
          (str_cat.str-cat
            "root "
            (string.copy (& path.root-id))
            " has no binding"))))
    (let
      [host : String (join-host (& (tuple-ref bound 1)) (& path.relative))]
      (when
        (not (safe-path? (& host)))
        (return (reject (UnsafeArgument) ordinal "unsafe input path")))
      (when
        (>= step.input-count (array-length step.inputs))
        (return
          (reject (UnsupportedEvent) ordinal "input check capacity exceeded")))
      (set!
        (array-ref step.inputs step.input-count)
        (ExternalFileCheck
          (tuple-ref bound 1)
          (string.copy (& path.relative))
          (shape-of (& path.kind))
          (clone.deep path.content)))
      (set! step.input-count (+ step.input-count 1))
      (arg! step (& host))
      (ExternalFine))))

(define (hex-digit? [c : i64]) : bool
  (or (and (>= c 48) (<= c 57)) (and (>= c 97) (<= c 102))))

(define (debug!
  [step : (&mut step ExternalStep)]
  [debug : (& debug n.DebugPolicy)]
  [ordinal : i64]) : ExternalCheck
  ;; ld keeps the debug sections its inputs carry and adds none, which is
  ;; what both NoDebug and DwarfDebug ask of an ELF link.
  (match (& debug.form)
    [(n.CodeViewDebug)
      (return (reject (UnsupportedEvent) ordinal "CodeView debug on ELF"))]
    [_ unit])
  (match (& debug.pdb)
    [(n.NoPdb) unit]
    [_ (return (reject (UnsupportedEvent) ordinal "PDB output on ELF"))])
  (match (& debug.build-id)
    [(n.NoBuildId) (option! step "--build-id=none")]
    [(n.ContentBuildId) (option! step "--build-id=sha1")]
    [(n.ExplicitBuildId hex)
      (when
        (or
          (= (string.string-length (& hex)) 0)
          (> (string.string-length (& hex)) 64))
        (return (reject (UnsupportedEvent) ordinal "explicit build ID length")))
      (for [i (iterator.range 0 (string.string-length (& hex)))]
        (when
          (not (hex-digit? (cast (string.string-ref (& hex) i) : i64)))
          (return
            (reject
              (UnsupportedEvent)
              ordinal
              "explicit build ID must be lowercase hex"))))
      (option! step (& (str_cat.str-cat "--build-id=0x" hex)))])
  (ExternalFine))

(define (pie-output? [output : (& output n.NativeOutputKind)]) : bool
  (match output
    [(or (n.StaticPieExecutable) (n.PieExecutable) (n.ElfSharedObject)) true]
    [_ false]))

(define (hardening!
  [step : (&mut step ExternalStep)]
  [row : (& row n.HardeningRow)]
  [output : (& output n.NativeOutputKind)]
  [ordinal : i64]) : ExternalCheck
  (let
    [required : bool
      (match row.requirement
        [(n.Required) true]
        [_ false])]
    [forbidden : bool
      (match row.requirement
        [(n.Forbidden) true]
        [_ false])]
    (match (& row.feature)
      [(or (n.PositionIndependent) (n.AddressRandomization))
        (when
          (or
            (and required (not (pie-output? output)))
            (and forbidden (pie-output? output)))
          (return
            (reject
              (UnsupportedEvent)
              ordinal
              "position-independence disagrees with the output")))]
      [(n.NonExecutableStack)
        (cond
          [required
            (option! step "-z")
            (option! step "noexecstack")]
          [forbidden
            (option! step "-z")
            (option! step "execstack")]
          [else unit])]
      [(n.Relro)
        (cond
          [required
            (option! step "-z")
            (option! step "relro")]
          [forbidden
            (option! step "-z")
            (option! step "norelro")]
          [else unit])]
      [_
        (when
          required
          (return
            (reject
              (UnsupportedEvent)
              ordinal
              "hardening feature has no ELF linker control")))])
    (ExternalFine)))

;: The `-z` pair goes out as two elements so a driver gets `-Wl,-z -Wl,x`.
(define (control!
  [step : (&mut step ExternalStep)]
  [control : (& control n.NativeControl)]
  [mode : (& mode ExternalLinkMode)]
  [output : (& output n.NativeOutputKind)]
  [roots : (& roots (__tl_dyn-array n.NativeRootBinding))]
  [profile : (& profile n.NativeToolchainProfile)]
  [ordinal : i64]) : ExternalCheck
  (let
    [freestanding : bool
      (match mode
        [(FreestandingLink) true]
        [_ false])]
    (match control
      [(n.EntryControl policy)
        (match policy
          [(n.NoEntry) (ExternalFine)]
          [(or (n.CompilerEntry name) (n.RuntimeEntry name) (n.NamedEntry name))
            (option-value! step "-e" (& name) ordinal)])]
      [(n.StartupControl policy)
        (match policy
          [(or (n.NoStartup) (n.CompilerStartup _)) (ExternalFine)]
          [_
            (if freestanding
              (reject
                (UnsupportedProfile)
                ordinal
                "C startup requires a C-runtime profile")
              (ExternalFine))])]
      [(n.UnresolvedControl policy)
        (match policy
          [(n.RejectUnresolved)
            (match output
              [(n.ElfSharedObject)
                (option! step "-z")
                (option! step "defs")]
              [_ unit])
            (ExternalFine)]
          [(n.AllowSharedUnresolved)
            (match output
              [(n.ElfSharedObject) (ExternalFine)]
              [_
                (reject
                  (UnsupportedEvent)
                  ordinal
                  "unresolved policy needs a shared output")])]
          [(n.AllowAllUnresolved)
            (option! step "--unresolved-symbols=ignore-all")
            (ExternalFine)])]
      [(n.SectionGcControl policy)
        (match policy
          [(n.KeepAllSections) (option! step "--no-gc-sections")]
          [(n.CollectUnusedSections)
            (option! step "--gc-sections")
            ;; Compiler-owned abort-site rows stay only with their function.
            (when
              freestanding
              (option! step "-z")
              (option! step "start-stop-gc"))])
        (ExternalFine)]
      [(n.ExportsControl policy)
        (match policy
          [(n.ExplicitExports) (ExternalFine)]
          [(n.ExportDynamicGlobals)
            (option! step "--export-dynamic")
            (ExternalFine)]
          [(n.ExportAllGlobals)
            (match output
              [(n.ElfSharedObject) (ExternalFine)]
              [_
                (reject
                  (UnsupportedEvent)
                  ordinal
                  "export-all needs a shared output")])])]
      [(n.SonameControl name)
        (match output
          [(n.ElfSharedObject) (option-value! step "-soname" (& name) ordinal)]
          [_ (reject (UnsupportedEvent) ordinal "soname needs a shared output")])]
      [(n.InterpreterControl policy)
        (let
          [selected : n.InterpreterPolicy
            (match policy
              [(n.ProfileInterpreter) (clone.deep profile.interpreter)]
              [_ (clone.deep (deref policy))])]
          (match selected
            [(n.NoInterpreter)
              (match output
                [(n.StaticPieExecutable)
                  (option! step "--no-dynamic-linker")
                  (ExternalFine)]
                [(n.PieExecutable)
                  (reject
                    (UnsupportedEvent)
                    ordinal
                    "a PIE executable needs an interpreter")]
                [_ (ExternalFine)])]
            [(n.ExplicitInterpreter path)
              (match output
                [(n.PieExecutable)
                  (let
                    [bound : (Tuple bool String)
                      (root-host roots (& path.root-id))]
                    (if (tuple-ref bound 0)
                      (option-value!
                        step
                        "-dynamic-linker"
                        (&
                          (join-host (& (tuple-ref bound 1)) (& path.relative)))
                        ordinal)
                      (reject
                        (MissingRootBinding)
                        ordinal
                        "interpreter root has no binding")))]
                [_
                  (reject
                    (UnsupportedEvent)
                    ordinal
                    "interpreter needs a PIE executable")])]
            [(n.ProfileInterpreter)
              (reject
                (UnsupportedEvent)
                ordinal
                "profile interpreter is unresolved")]))]
      [(or (n.RpathControl _) (n.RunpathControl _))
        (reject
          (UnsupportedEvent)
          ordinal
          "rpath/runpath has no host-independent rendering")]
      [(n.WindowsImageControl _)
        (reject (UnsupportedEvent) ordinal "Windows image policy on ELF")]
      [(n.DebugControl debug) (debug! step debug ordinal)]
      [(n.HardeningControl row) (hardening! step row output ordinal)])))

(define (external-argument-safe? [text : (& text str)]) : bool
  (and
    (> (string.string-length text) 0)
    (not (starts-with? text "@"))
    (not (has-byte? text '\n'))))

;: Render every manifest event in order. Groups do not nest (GNU ld and lld
;: reject nested groups); preference scopes restore the enclosing mode.
(define (events!
  [step : (&mut step ExternalStep)]
  [request : (& q ExternalLinkRequest)]
  [mode : ExternalLinkMode]) : ExternalCheck
  (let
    [manifest : (& q n.NativeLinkManifest) (& request.input.manifest)]
    [profile : (& q n.NativeToolchainProfile) (& request.input.profile)]
    [c-runtime : bool
      (match mode
        [(CRuntimeLink) true]
        [_ false])]
    [group-depth : i64 0]
    [preference : (__tl_dyn-array bool) (__tl_make-array bool 64)]
    [preference-depth : i64 0]
    [static-base : bool
      (match manifest.output
        [(or (n.PieExecutable) (n.ElfSharedObject)) false]
        [_ true])]
    (for [i (iterator.range 0 (array-length (& manifest.events)))]
      (let
        [event : (& q n.NativeLinkEvent) (& (array-ref manifest.events i))]
        [ordinal : i64 (cast event.ordinal : i64)]
        [checked : ExternalCheck
          (match (& event.payload)
            [(n.FileInput path)
              (match path.kind
                [(or (n.ObjectFile) (n.StaticArchiveFile))
                  (file! step (& request.roots) path ordinal)]
                [(n.SharedObjectFile)
                  (if c-runtime
                    (file! step (& request.roots) path ordinal)
                    (reject
                      (UnsupportedProfile)
                      ordinal
                      "shared inputs require a C-runtime profile"))]
                [_
                  (reject
                    (UnsupportedEvent)
                    ordinal
                    "file kind has no ELF link input")])]
            [(n.ProfileFileInput _ path)
              (if c-runtime
                (file! step (& request.roots) path ordinal)
                (reject
                  (UnsupportedProfile)
                  ordinal
                  "profile inputs require a C-runtime profile"))]
            [(n.LibraryLookup name)
              (if c-runtime
                (begin
                  (arg! step (& (str_cat.str-cat "-l" name)))
                  (ExternalFine))
                (reject
                  (UnsupportedProfile)
                  ordinal
                  "native library requirements need a C-runtime profile"))]
            [(n.SearchRoot root)
              (let
                [bound : (Tuple bool String) (root-host (& request.roots) root)]
                (cond
                  [(not c-runtime)
                    (reject
                      (UnsupportedProfile)
                      ordinal
                      "search roots need a C-runtime profile")]
                  [(not (tuple-ref bound 0))
                    (reject
                      (MissingRootBinding)
                      ordinal
                      "search root has no binding")]
                  [else
                    (arg! step (& (str_cat.str-cat "-L" (tuple-ref bound 1))))
                    (ExternalFine)]))]
            [(n.DefaultLibrary action name)
              (cond
                [(not c-runtime)
                  (reject
                    (UnsupportedProfile)
                    ordinal
                    "default libraries need a C-runtime profile")]
                [else
                  ;; Nothing is ever inserted implicitly (-nostdlib), so a
                  ;; suppression already holds and only insertion renders.
                  (match action
                    [(n.InsertDefaultLibrary)
                      (arg! step (& (str_cat.str-cat "-l" name)))]
                    [_ unit])
                  (ExternalFine)])]
            [(n.BeginGroup _)
              (if (> group-depth 0)
                (reject (UnsupportedScope) ordinal "nested link groups")
                (begin
                  (set! group-depth 1)
                  (option! step "--start-group")
                  (ExternalFine)))]
            [(n.EndGroup _)
              (set! group-depth 0)
              (option! step "--end-group")
              (ExternalFine)]
            [(n.BeginWholeArchive _)
              (option! step "--whole-archive")
              (ExternalFine)]
            [(n.EndWholeArchive _)
              (option! step "--no-whole-archive")
              (ExternalFine)]
            [(n.BeginPreference _ choice)
              (if (>= preference-depth (array-length preference))
                (reject (UnsupportedScope) ordinal "preference nesting limit")
                (let
                  [want-static : bool
                    (match choice
                      [(n.PreferStatic) true]
                      [(n.PreferDynamic) false])]
                  (if (and want-static (not c-runtime))
                    (begin
                      (set! (array-ref preference preference-depth) true)
                      (set! preference-depth (+ preference-depth 1))
                      (option! step "-Bstatic")
                      (ExternalFine))
                    (if (not c-runtime)
                      (reject
                        (UnsupportedProfile)
                        ordinal
                        "dynamic selection needs a C-runtime profile")
                      (begin
                        (set!
                          (array-ref preference preference-depth)
                          want-static)
                        (set! preference-depth (+ preference-depth 1))
                        (option!
                          step
                          (if want-static
                            "-Bstatic"
                            "-Bdynamic"))
                        (ExternalFine))))))]
            [(n.EndPreference _)
              (set! preference-depth (- preference-depth 1))
              (let
                [restore : bool
                  (if (> preference-depth 0)
                    (array-ref preference (- preference-depth 1))
                    static-base)]
                (option!
                  step
                  (if restore
                    "-Bstatic"
                    "-Bdynamic"))
                (ExternalFine))]
            [(n.ForcedUndefined name)
              (option-value! step "-u" (& name) ordinal)]
            [(n.RetainedRoot kind name)
              (match kind
                [(n.RetainSymbol) (option-value! step "-u" (& name) ordinal)]
                [(n.RetainSection)
                  (reject
                    (UnsupportedEvent)
                    ordinal
                    "section retention has no GNU linker flag")])]
            ;; Runtime contracts are satisfied by the profile's runtime
            ;; identities, which validation already matched.
            [(n.RuntimeRoot _) (ExternalFine)]
            [(n.ExternalArgument arg)
              (if (external-argument-safe? (& arg.argv-element))
                (begin
                  (arg! step (& arg.argv-element))
                  (ExternalFine))
                (reject
                  (UnsafeArgument)
                  ordinal
                  "external argument is unsafe for this tool"))]
            [(n.Control control)
              (control!
                step
                control
                (& mode)
                (& manifest.output)
                (& request.roots)
                profile
                ordinal)]
            [_
              (reject
                (UnsupportedEvent)
                ordinal
                "event has no ELF linker rendering")])]
        (match checked
          [(ExternalFine) unit]
          [(ExternalReject _) (return checked)])))
    (ExternalFine)))

(define (admit [input : (& input n.NativeLinkSemanticInput)]) : ExternalCheck
  (let
    [limits : core.NativeLinkLimits (core.default-limits)]
    [validation : core.NativeLinkValidation (core.validate input (& limits))]
    (if validation.ok
      (ExternalFine)
      (reject
        (InvalidManifest)
        (if (> validation.count 0)
          (array-ref validation.diagnostics 0).event-ordinal
          -1)
        (if (> validation.count 0)
          (str_cat.str-cat
            (string.copy (& (array-ref validation.diagnostics 0).field))
            ": "
            (string.copy (& (array-ref validation.diagnostics 0).detail)))
          "manifest rejected")))))

(define (check-request
  [request : (& request ExternalLinkRequest)]
  [role : ExternalToolRole]) : ExternalCheck
  (when
    (not (safe-path? (& request.output)))
    (return (reject (InvalidOutputPath) -1 "output path is unsafe")))
  (match (admit (& request.input))
    [(ExternalReject why) (return (ExternalReject why))]
    [_ unit])
  (match (check-tool (& request.tool) role)
    [(ExternalReject why) (return (ExternalReject why))]
    [_ unit])
  (for [i (iterator.range 0 (array-length (& request.helpers)))]
    (match (check-tool (& (array-ref request.helpers i)) (LinkerTool))
      [(ExternalReject why) (return (ExternalReject why))]
      [_ unit])
    (when
      (driver? (& (array-ref request.helpers i).flavor))
      (return
        (reject (ToolMismatch) -1 "a driver helper must be a direct linker"))))
  (when
    (and
      (not (driver? (& request.tool.flavor)))
      (> (array-length (& request.helpers)) 0))
    (return (reject (ToolMismatch) -1 "direct tools take no helper binding")))
  (match (check-env (& request.env))
    [(ExternalReject why) (return (ExternalReject why))]
    [_ unit])
  (check-roots (& request.roots)))

(define (planned [step : ExternalStep] [checked : ExternalCheck]) : ExternalPlanResult
  (match checked
    [(ExternalReject why) (ExternalRejected why)]
    [(ExternalFine) (ExternalPlanned step)]))

;: Shared link body. `prefix` holds the mode flags the caller selected.
(define (render-link-with
  [request : (& request ExternalLinkRequest)]
  [mode : ExternalLinkMode]
  [prefix : (& prefix svec.Vec)]) : ExternalPlanResult
  (let
    [step : ExternalStep
      (new-step
        (LinkerTool)
        (& request.tool)
        (& request.helpers)
        (& request.env)
        (array-length (& request.input.manifest.events))
        (& request.output))]
    (for [i (iterator.range 0 (svec.len prefix))]
      (svec.push-ref! (&mut step.argv) (svec.get prefix i "")))
    (let
      [checked : ExternalCheck (events! (&mut step) request mode)]
      (match checked
        [(ExternalReject why) (return (ExternalRejected why))]
        [_ unit])
      (arg! (&mut step) "-o")
      (arg! (&mut step) (& request.output))
      (ExternalPlanned step))))

(define (render-archive [request : (& q ExternalLinkRequest)]) : ExternalPlanResult
  (let
    [manifest : (& q n.NativeLinkManifest) (& request.input.manifest)]
    [step : ExternalStep
      (new-step
        (ArchiverTool)
        (& request.tool)
        (& request.helpers)
        (& request.env)
        (array-length (& manifest.events))
        (& request.output))]
    ;; GNU ar and llvm-ar: replace, create, index, deterministic headers.
    (arg! (&mut step) "rcsD")
    (arg! (&mut step) (& request.output))
    (for [i (iterator.range 0 (array-length (& manifest.events)))]
      (let
        [event : (& q n.NativeLinkEvent) (& (array-ref manifest.events i))]
        [ordinal : i64 (cast event.ordinal : i64)]
        [checked : ExternalCheck
          (match (& event.payload)
            [(n.FileInput path)
              (match path.kind
                [(n.ObjectFile)
                  (file! (&mut step) (& request.roots) path ordinal)]
                [_
                  (reject
                    (UnsupportedEvent)
                    ordinal
                    "archive members must be objects")])]
            ;; Members keep their bytes; link-time controls apply when a
            ;; consumer links them, so only member-changing controls reject.
            [(n.Control control)
              (match control
                [(n.EntryControl (n.NoEntry)) (ExternalFine)]
                [(n.StartupControl (n.NoStartup)) (ExternalFine)]
                [(or (n.UnresolvedControl _)
                     (n.ExportsControl (n.ExplicitExports))
                     (n.SectionGcControl (n.KeepAllSections)) (n.DebugControl _)
                     (n.InterpreterControl (n.NoInterpreter))
                     (n.HardeningControl _))
                  (ExternalFine)]
                [_
                  (reject
                    (UnsupportedEvent)
                    ordinal
                    "control cannot apply to an archive")])]
            [_
              (reject
                (UnsupportedEvent)
                ordinal
                "archive jobs take only object members; link requirements belong to consumers")])]
        (match checked
          [(ExternalReject why) (return (ExternalRejected why))]
          [_ unit])))
    (ExternalPlanned step)))

;: Freestanding executable or static archive from the compiler-owned profile.
;: Every C-runtime profile is `UnsupportedProfile` here; external_link_plan_c
;: owns those rows.
;: First event that only a C-runtime profile can satisfy: a native library,
;: search root, default library, profile file, shared input or raw argument.
(define (c-requirement [manifest : (& m n.NativeLinkManifest)]) : i64
  (for [i (iterator.range 0 (array-length (& manifest.events)))]
    (when
      (match (& (array-ref manifest.events i).payload)
        [(or (n.LibraryLookup _) (n.SearchRoot _) (n.DefaultLibrary _ _)
             (n.ProfileFileInput _ _) (n.ExternalArgument _))
          true]
        [(n.FileInput path)
          (match path.kind
            [(n.SharedObjectFile) true]
            [_ false])]
        [_ false])
      (return (cast (array-ref manifest.events i).ordinal : i64))))
  -1)

(define (render [request : (& request ExternalLinkRequest)]) : ExternalPlanResult
  (let
    [requirement : i64 (c-requirement (& request.input.manifest))]
    (when
      (>= requirement 0)
      (return
        (ExternalRejected
          (ExternalRejection
            (UnsupportedProfile)
            requirement
            "native C requirements need an explicit C-runtime profile (external_link_plan_c)"))))
    (let
      [archive : bool
        (match request.input.manifest.output
          [(n.StaticArchive) true]
          [_ false])]
      [checked : ExternalCheck
        (check-request
          request
          (if archive
            (ArchiverTool)
            (LinkerTool)))]
      (match checked
        [(ExternalReject why) (return (ExternalRejected why))]
        [_ unit])
      (match request.input.profile.runtime
        [(n.CompilerFreestanding) unit]
        [_
          (return
            (ExternalRejected
              (ExternalRejection
                (UnsupportedProfile)
                -1
                "C-runtime profiles render through external_link_plan_c")))])
      (match request.input.profile.target
        [(n.LinuxX86_64) unit]
        [_
          (return
            (ExternalRejected
              (ExternalRejection
                (UnsupportedProfile)
                -1
                "not a GNU/Linux target")))])
      (when archive (return (render-archive request)))
      (match request.input.manifest.output
        [(n.FreestandingStaticExecutable) unit]
        [_
          (return
            (ExternalRejected
              (ExternalRejection
                (UnsupportedOutput)
                -1
                "freestanding plans link static executables or archives")))])
      (when
        (driver? (& request.tool.flavor))
        (return
          (ExternalRejected
            (ExternalRejection
              (ToolMismatch)
              -1
              "freestanding links use a direct linker"))))
      (let
        [prefix : svec.Vec (svec.new)]
        (svec.push-ref! (&mut prefix) "-static")
        (svec.push-ref! (&mut prefix) "-nostdlib")
        (render-link-with request (FreestandingLink) (& prefix))))))

;: Assemble one compiler-generated source beneath a bound root.
(define (render-assemble
  [tool : (& tool ExternalToolBinding)]
  [roots : (& roots (__tl_dyn-array n.NativeRootBinding))]
  [source : (& source n.NativePathRef)]
  [env : (& env (__tl_dyn-array ExternalEnvRow))]
  [output : (& output str)]) : ExternalPlanResult
  (let
    [helpers : (__tl_dyn-array ExternalToolBinding)
      (__tl_make-array ExternalToolBinding 0)]
    [checks : (Array ExternalCheck 3)
      (array
        (check-tool tool (AssemblerTool))
        (check-env env)
        (check-roots roots))]
    (for [i (iterator.range 0 3)]
      (match (& (array-ref checks i))
        [(ExternalReject why)
          (return (ExternalRejected (clone.deep (deref why))))]
        [_ unit]))
    (when
      (not (safe-path? output))
      (return
        (ExternalRejected
          (ExternalRejection (InvalidOutputPath) -1 "output path is unsafe"))))
    (let
      [step : ExternalStep
        (new-step (AssemblerTool) tool (& helpers) env 1 output)]
      (match tool.flavor
        [(GnuAs) (arg! (&mut step) "--64")]
        [_
          (arg! (&mut step) "-triple=x86_64-unknown-linux-gnu")
          (arg! (&mut step) "-filetype=obj")])
      (arg! (&mut step) "-o")
      (arg! (&mut step) output)
      (let
        [checked : ExternalCheck (file! (&mut step) roots source -1)]
        (planned step checked)))))

(define (content-text [content : (& content n.ExpectedContent)]) : String
  (match content
    [(n.UnspecifiedContent) "unspecified"]
    [(n.ExactContent identity)
      (let
        [hex : String "0123456789abcdef"]
        [out : String "sha256:"]
        (for [i (iterator.range 0 32)]
          (let
            [b : i64 (cast (array-ref identity.sha256 i) : i64)]
            (set!
              out
              (str_cat.str-cat
                out
                (string.substring (& hex) (/ b 16) 1)
                (string.substring (& hex) (% b 16) 1)))))
        out)]))

(define (shape-text [shape : (& shape ExternalFileShape)]) : String
  (match shape
    [(ElfFile) "elf"]
    [(ArchiveFile) "archive"]
    [(AnyFile) "file"]))

;: Deterministic text for goldens and diagnostics; never executed.
(define (step-text [step : (& t ExternalStep)]) : String
  (let
    [out : String
      (str_cat.str-cat
        "tool "
        (flavor-name (& step.tool.flavor))
        " "
        (string.copy (& step.tool.host-path))
        " "
        (content-text (& step.tool.content))
        "\n")]
    (for [i (iterator.range 0 (array-length (& step.helpers)))]
      (let
        [helper : (& t ExternalToolBinding) (& (array-ref step.helpers i))]
        (set!
          out
          (str_cat.str-cat
            out
            "helper "
            (flavor-name (& helper.flavor))
            " "
            (string.copy (& helper.host-path))
            " "
            (content-text (& helper.content))
            "\n"))))
    (for [i (iterator.range 0 (array-length (& step.env)))]
      (set!
        out
        (str_cat.str-cat
          out
          "env "
          (string.copy (& (array-ref step.env i).name))
          "="
          (string.copy (& (array-ref step.env i).value))
          "\n")))
    (for [i (iterator.range 0 (svec.len (& step.argv)))]
      (set! out (str_cat.str-cat out "arg " (svec.get (& step.argv) i "") "\n")))
    (for [i (iterator.range 0 step.input-count)]
      (let
        [check : (& t ExternalFileCheck) (& (array-ref step.inputs i))]
        (set!
          out
          (str_cat.str-cat
            out
            "check "
            (shape-text (& check.shape))
            " "
            (string.copy (& check.root-host))
            " "
            (string.copy (& check.relative))
            " "
            (content-text (& check.content))
            "\n"))))
    (str_cat.str-cat out "output " (string.copy (& step.output)) "\n")))

(define (rejection-text [why : (& why ExternalRejection)]) : String
  (str_cat.str-cat
    "rejected "
    (reason-name (& why.reason))
    " at "
    (string.int->string why.ordinal)
    ": "
    (string.copy (& why.detail))))

(define (result-text [result : (& result ExternalPlanResult)]) : String
  (match result
    [(ExternalPlanned step) (step-text step)]
    [(ExternalRejected why) (rejection-text why)]))