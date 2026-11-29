;; compiler_windows_coff_core.tl - Shared Windows COFF linkability and
;; one-optimization object-or-assembly emission.
(import compiler_backend_state as be_state)
(import compiler_owned_view as owned_view)
(import stdlib.str_cat_runtime as str_cat)
(cfg test (import stdlib.io))
(import stdlib.iterator)
(import stdlib.text_buf)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as windows_coff_svec)
(import compiler_object as cobj)
(import compiler_object_asm)
(import compiler_profile_state as profile_state)
(import compiler_object_coff)
(import compiler_object_layout as layout)
(import compiler_runtime_bindings as bindings)
(import compiler_driver_core)
(import compiler_lower)
(import compiler_typecheck_core)
(import compiler_ast_types)
(import compiler_backend)
(import compiler_ir_types)
(import compiler_diagnostic)
(import sym_i64_env)

(defenum CompilerWindowsCoffLinkability
  (Linkable)
  (Unavailable be_state.CompilerDirectObjectFallbackReason))

(defenum CompilerWindowsBatchSideAssembly
  (None)
  (Some String))

(defenum ResultCompilerWindowsBatchArtifact
  (CoffObject
    String
    CompilerWindowsBatchSideAssembly
    compiler_diagnostic.CompilerAdvisoryList)
  (Assembly
    text_buf.TextBuf
    be_state.CompilerDirectObjectFallbackReason
    compiler_diagnostic.CompilerAdvisoryList)
  (Err
    (Box compiler_diagnostic.CompilerDiagnostic)
    compiler_diagnostic.CompilerAdvisoryList))

(define (compiler-windows-coff-symbol-kind-text
  [kind : cobj.CompilerObjectSymbolKind]) : String
  (match kind
    [(Function) "function"]
    [(Data) "data"]
    [_ ""]))

;; Whether a direct Windows object may relocate against external `name`: the
;; runtime binding table admits it to the object route (#8318).
(define (compiler-windows-coff-extern-linkable?
  [name : String]
  [kind : cobj.CompilerObjectSymbolKind]) : bool
  (bindings.compiler-runtime-binding-object-route?
    "windows-x86_64"
    (& name)
    (& (compiler-windows-coff-symbol-kind-text kind))))

(define (compiler-windows-coff-relocation-target-linkable?
  [symbols : cobj.CompilerObjectSymbolList]
  [target : String]) : bool
  (let
    [count : i64 (cobj.compiler-object-symbol-list-count symbols)]
    [index : i64 0]
    [ok : bool true]
    [done : bool false]
    (while (and (not done) (< index count))
      (match (cobj.compiler-object-symbol-list-ref symbols index)
        [(Symbol name binding kind _)
          (if (string.eq name target)
            (begin
              (match binding
                [(Extern)
                  (set! ok (compiler-windows-coff-extern-linkable? name kind))]
                [_ (set! ok true)])
              (set! done true))
            (+= index 1))]))
    ok))

;; The index of the first relocation against an external symbol the binding
;; table does not admit, or -1. A relocation against a local symbol is checked
;; by the image's own target resolution instead.
(define (compiler-windows-coff-undeclared-relocation
  [symbols : cobj.CompilerObjectSymbolList]
  [relocs : cobj.CompilerObjectRelocationList]) : i64
  (let
    [count : i64 (cobj.compiler-object-relocation-list-count relocs)]
    [index : i64 0]
    [found : i64 -1]
    (while (and (< found 0) (< index count))
      (match (cobj.compiler-object-relocation-list-ref relocs index)
        [(Relocation _ _ _ target)
          (if (compiler-windows-coff-relocation-target-linkable?
            (owned_view.compiler-owned-shared-view symbols)
            target)
            (+= index 1)
            (set! found index))]))
    found))

(define (compiler-windows-coff-relocations-linkable?
  [symbols : cobj.CompilerObjectSymbolList]
  [relocs : cobj.CompilerObjectRelocationList]) : bool
  (< (compiler-windows-coff-undeclared-relocation symbols relocs) 0))

;; The fallback for relocation `index`: its section, its containing label and
;; that label's offset, and the undeclared symbol.
(define (compiler-windows-coff-undeclared-external
  [image : cobj.CompilerObjectImage]
  [index : i64]) : be_state.CompilerDirectObjectFallbackReason
  (match (cobj.compiler-object-relocation-list-ref image.relocations index)
    [(Relocation section label _ target)
      (UndeclaredExternal
        (string.copy (layout.compiler-object-layout-spec image section).name)
        (owned_view.compiler-owned-shared-view label)
        (layout.compiler-object-layout-section-label-offset
          image
          section
          (& label))
        target)]))

(define (compiler-windows-coff-linkability [image : cobj.CompilerObjectImage]) : CompilerWindowsCoffLinkability
  (let
    [undeclared : i64
      (compiler-windows-coff-undeclared-relocation
        (owned_view.compiler-owned-shared-view image.symbols)
        (owned_view.compiler-owned-shared-view image.relocations))]
    (cond
      [(not (compiler_object_coff.compiler-object-coff-image-supported? image))
        (Unavailable UnsupportedCoffImage)]
      [(>= undeclared 0)
        (Unavailable
          (compiler-windows-coff-undeclared-external
            (owned_view.compiler-owned-shared-view image)
            undeclared))]
      [(not
          (cobj.compiler-object-symbol-list-contains?
            image.symbols
            "_tl_start"
            (Export)
            (Function)))
        (Unavailable MissingEntrySymbol)]
      [(<
          (layout.compiler-object-layout-section-label-offset
            image
            cobj.text-id
            "tl_setup_argv")
          0)
        (Unavailable MissingRuntimeEntry)]
      [(<=
          (layout.compiler-object-layout-section-raw-size image cobj.text-id)
          0)
        (Unavailable EmptyTextSection)]
      [else (Linkable)])))

(define (compiler-windows-coff-linkable? [image : cobj.CompilerObjectImage]) : bool
  (match (compiler-windows-coff-linkability image)
    [(Linkable) true]
    [(Unavailable _) false]))

(cfg
  test
  (test
    compiler-windows-coff-typed-missing-entry
    (match (compiler-windows-coff-linkability
      (compiler_object_coff.compiler-object-coff-smoke-image))
      [(Unavailable (MissingEntrySymbol)) unit]
      [_ (io.panic "COFF missing-entry reason changed")])))

(define (compiler-windows-batch-diagnostic
  [input-path : String]
  [message : String]) : (Box compiler_diagnostic.CompilerDiagnostic)
  (box (compiler_diagnostic.compiler-diagnostic-at-start input-path message)))

(define (compiler-windows-batch-backend-diagnostic
  [input-path : String]
  [diag : (Box compiler_diagnostic.CompilerDiagnostic)]) : (Box
    compiler_diagnostic.CompilerDiagnostic)
  (box
    (compiler_diagnostic.compiler-diagnostic-with-fallback-path
      (deref diag)
      input-path)))

(define (compiler-windows-batch-emit-assembly
  [backend-state : be_state.CompilerBackendState]
  [pools : compiler_ast_types.AstNodePoolContext]
  [input-path : String]
  [program : compiler_ir_types.CompilerIrProgram]
  [spans : compiler_ir_types.CompilerSourceSpans]
  [mode : be_state.CompilerBackendMode]
  [emit-entry : bool]
  [category : be_state.CompilerDirectObjectFallbackReason]
  [profile-state : profile_state.CompilerProfileState]
  [typecheck-state : compiler_typecheck_core.TcJobState]
  [lower-state : compiler_lower.CompilerLowerState]) : ResultCompilerWindowsBatchArtifact
  (begin
    (cfg
      compile-profile
      (compiler_driver_core.compiler-driver-profile-start-phase profile-state))
    (match (compiler_backend.compiler-backend-emit-program-target-with-mode-final-buffer-with-pools-and-crt-and-profile-state-backend-state
      backend-state
      pools
      program
      (Windows)
      mode
      spans
      emit-entry
      false
      profile-state)
      [(Ok asm)
        (begin
          (cfg
            compile-profile
            (compiler_driver_core.compiler-driver-profile-finish-phase
              profile-state
              "backend.assembly"))
          (compiler_driver_core.compiler-driver-allocation-profile-snapshot-for-job!
            typecheck-state
            "backend.assembly"
            lower-state)
          (Assembly
            asm
            category
            (compiler_driver_core.compiler-driver-advisories-for-job
              typecheck-state)))]
      [(Err diag)
        (begin
          (cfg
            compile-profile
            (compiler_driver_core.compiler-driver-profile-finish-phase
              profile-state
              "backend.assembly"))
          (compiler_driver_core.compiler-driver-allocation-profile-snapshot-for-job!
            typecheck-state
            "backend.assembly-error"
            lower-state)
          (Err
            (compiler-windows-batch-backend-diagnostic input-path diag)
            (compiler_driver_core.compiler-driver-advisories-for-job
              typecheck-state)))])))

(define (compiler-windows-coff-object-program-eligibility
  [backend-state : be_state.CompilerBackendState]
  [pools : compiler_ast_types.AstNodePoolContext]
  [program : compiler_ir_types.CompilerIrProgram]
  [profile-state : profile_state.CompilerProfileState]) : be_state.CompilerBackendObjectEligibility
  (compiler_backend.compiler-backend-object-program-eligibility-with-pools-and-profile-state
    backend-state
    pools
    program
    (Windows)
    profile-state))

(define (compiler-windows-batch-emit-optimized
  [backend-state : be_state.CompilerBackendState]
  [pools : compiler_ast_types.AstNodePoolContext]
  [input-path : String]
  [program : compiler_ir_types.CompilerIrProgram]
  [spans : compiler_ir_types.CompilerSourceSpans]
  [mode : be_state.CompilerBackendMode]
  [emit-entry : bool]
  [force-assembly : bool]
  [emit-side-assembly : bool]
  [profile-state : profile_state.CompilerProfileState]
  [typecheck-state : compiler_typecheck_core.TcJobState]
  [lower-state : compiler_lower.CompilerLowerState]) : ResultCompilerWindowsBatchArtifact
  ;; A direct COFF object is linkable only through the freestanding runtime's
  ;; `_tl_start`, so a no-entry (library) image takes the assembly route.
  (if (or force-assembly (not emit-entry))
    (compiler-windows-batch-emit-assembly
      backend-state
      pools
      input-path
      program
      spans
      mode
      emit-entry
      (if force-assembly
        ForcedAssembly
        MissingEntrySymbol)
      profile-state
      typecheck-state
      lower-state)
    (match (compiler-windows-coff-object-program-eligibility
      backend-state
      pools
      (owned_view.compiler-owned-shared-view program)
      profile-state)
      [(Unsupported category)
        (compiler-windows-batch-emit-assembly
          backend-state
          pools
          input-path
          program
          spans
          mode
          emit-entry
          category
          profile-state
          typecheck-state
          lower-state)]
      [(Eligible)
        (begin
          (cfg
            compile-profile
            (compiler_driver_core.compiler-driver-profile-start-phase
              profile-state))
          (match (compiler_backend.compiler-backend-emit-program-object-image-target-with-mode-with-pools-and-crt-and-profile-state-backend-state
            backend-state
            pools
            (owned_view.compiler-owned-shared-view program)
            (Windows)
            mode
            (owned_view.compiler-owned-shared-view spans)
            emit-entry
            false
            profile-state)
            [(Ok image)
              (begin
                (cfg
                  compile-profile
                  (compiler_driver_core.compiler-driver-profile-finish-phase
                    profile-state
                    "backend.object-image"))
                (compiler_driver_core.compiler-driver-allocation-profile-snapshot-for-job!
                  typecheck-state
                  "backend.object-image"
                  lower-state)
                (match (compiler-windows-coff-linkability
                  (owned_view.compiler-owned-shared-view image))
                  [(Linkable)
                    (begin
                      (cfg
                        compile-profile
                        (compiler_driver_core.compiler-driver-profile-start-phase
                          profile-state))
                      (match (compiler_object_coff.compiler-object-coff-render
                        image)
                        [(Ok object)
                          (begin
                            (cfg
                              compile-profile
                              (compiler_driver_core.compiler-driver-profile-finish-phase
                                profile-state
                                "render.coff-object"))
                            (compiler_driver_core.compiler-driver-allocation-profile-snapshot-for-job!
                              typecheck-state
                              "render.coff-object"
                              lower-state)
                            (if emit-side-assembly
                              (match (compiler_object_asm.compiler-object-asm-render
                                image)
                                [(Ok asm)
                                  (CoffObject
                                    object
                                    (Some asm)
                                    (compiler_driver_core.compiler-driver-advisories-for-job
                                      typecheck-state))]
                                [(Err message)
                                  (Err
                                    (compiler-windows-batch-diagnostic
                                      input-path
                                      (str_cat.str-cat
                                        "assembly side artifact rendering failed: "
                                        message))
                                    (compiler_driver_core.compiler-driver-advisories-for-job
                                      typecheck-state))])
                              (CoffObject
                                object
                                None
                                (compiler_driver_core.compiler-driver-advisories-for-job
                                  typecheck-state))))]
                        [(Err message)
                          (begin
                            (cfg
                              compile-profile
                              (compiler_driver_core.compiler-driver-profile-finish-phase
                                profile-state
                                "render.coff-object"))
                            (Err
                              (compiler-windows-batch-diagnostic
                                input-path
                                (str_cat.str-cat
                                  "COFF serialization failed: "
                                  message))
                              (compiler_driver_core.compiler-driver-advisories-for-job
                                typecheck-state)))]))]
                  [(Unavailable category)
                    (compiler-windows-batch-emit-assembly
                      backend-state
                      pools
                      input-path
                      program
                      spans
                      mode
                      emit-entry
                      category
                      profile-state
                      typecheck-state
                      lower-state)]))]
            [(Err diag)
              (begin
                (cfg
                  compile-profile
                  (compiler_driver_core.compiler-driver-profile-finish-phase
                    profile-state
                    "backend.object-image"))
                (compiler_driver_core.compiler-driver-allocation-profile-snapshot-for-job!
                  typecheck-state
                  "backend.object-image-error"
                  lower-state)
                (Err
                  (compiler-windows-batch-backend-diagnostic input-path diag)
                  (compiler_driver_core.compiler-driver-advisories-for-job
                    typecheck-state)))]))])))

(define (compiler-windows-batch-emit-lowered
  [backend-state : be_state.CompilerBackendState]
  [pools : compiler_ast_types.AstNodePoolContext]
  [input-path : String]
  [program : compiler_ir_types.CompilerIrProgram]
  [spans : compiler_ir_types.CompilerSourceSpans]
  [mode : be_state.CompilerBackendMode]
  [opt-level : i64]
  [emit-entry : bool]
  [force-assembly : bool]
  [emit-side-assembly : bool]
  [profile-state : profile_state.CompilerProfileState]
  [typecheck-state : compiler_typecheck_core.TcJobState]
  [lower-state : compiler_lower.CompilerLowerState]) : ResultCompilerWindowsBatchArtifact
  ;; The batch takes the Buffer route's optimize step: it snapshots the
  ;; allocation profile and releases the lowered IR after optimization.
  (match (compiler_driver_core.compiler-driver-optimize-for-backend
    (compiler_driver_core.CompilerDriverOutputRoute.Buffer)
    pools
    program
    spans
    opt-level
    profile-state
    backend-state
    typecheck-state
    lower-state)
    [(Exhausted)
      (Err
        (box
          (compiler_driver_core.compiler-driver-ty-node-pool-exhausted-diagnostic
            input-path))
        (compiler_driver_core.compiler-driver-advisories-for-job
          typecheck-state))]
    [(Program optimized optimized-spans)
      (compiler-windows-batch-emit-optimized
        backend-state
        pools
        input-path
        optimized
        optimized-spans
        mode
        emit-entry
        force-assembly
        emit-side-assembly
        profile-state
        typecheck-state
        lower-state)]))

(define (compiler-windows-coff-clone-source-spans
  [spans : (& spans compiler_ir_types.CompilerSourceSpans)]) : compiler_ir_types.CompilerSourceSpans
  (match spans
    [(Spans entries instructions count facts)
      (let
        [entry-slots : (__tl_dyn-array
          compiler_ir_types.CompilerSourceSpansEntry)
          (__tl_make-array
            compiler_ir_types.CompilerSourceSpansEntry
            entries.len)]
        [instr-slots : (__tl_dyn-array
          compiler_ir_types.CompilerSourceSpansInstrEntry)
          (__tl_make-array
            compiler_ir_types.CompilerSourceSpansInstrEntry
            instructions.len)]
        (for [index (iterator.range 0 entries.len)]
          (let
            [item : (& spans compiler_ir_types.CompilerSourceSpansEntry)
              (& (array-ref entries.slots index))]
            (set!
              (array-ref entry-slots index)
              (compiler_ir_types.CompilerSourceSpansEntry
                (compiler_ir_types.CompilerIrSymbolId item.name.value)
                item.path-id
                (compiler_ast_types.AstSourceSpan
                  item.span.start-line
                  item.span.start-col
                  item.span.end-line
                  item.span.end-col)))))
        (for [index (iterator.range 0 instructions.len)]
          (let
            [item : (& spans compiler_ir_types.CompilerSourceSpansInstrEntry)
              (& (array-ref instructions.slots index))]
            (set!
              (array-ref instr-slots index)
              (compiler_ir_types.CompilerSourceSpansInstrEntry
                (compiler_ir_types.CompilerIrSymbolId item.function.value)
                item.id
                item.path-id
                (compiler_ast_types.AstSourceSpan
                  item.span.start-line
                  item.span.start-col
                  item.span.end-line
                  item.span.end-col)
                item.kind))))
        (compiler_ir_types.CompilerSourceSpans.Spans
          (compiler_ir_types.CompilerSourceSpansEntryList
            entry-slots
            entries.len)
          (compiler_ir_types.compiler-source-spans-instr-entry-list-from-slots
            instr-slots
            instructions.len
            instructions.debug?)
          count
          (compiler_ir_types.compiler-spmd-decisions-escape facts)))]))

(define (compiler-windows-batch-emit-lowered-result
  [input-path : String]
  [lowered : compiler_driver_core.ResultCompilerDriverLowered]
  [mode : be_state.CompilerBackendMode]
  [opt-level : i64]
  [emit-entry : bool]
  [force-assembly : bool]
  [emit-side-assembly : bool]) : ResultCompilerWindowsBatchArtifact
  (match lowered
    [(Ok
        program
        spans
        pools
        profile-state
        backend-state
        typecheck-state
        lower-state)
      (let
        [emit-program : compiler_ir_types.CompilerIrProgram
          (if (compiler_driver_core.compiler-driver-retirement-clone-shells?
            opt-level)
            (compiler_ir_types.compiler-ir-clone-program-shell
              pools
              (& program))
            program)]
        [emit-spans : compiler_ir_types.CompilerSourceSpans
          (if (compiler_driver_core.compiler-driver-retirement-clone-shells?
            opt-level)
            (compiler-windows-coff-clone-source-spans (& spans))
            spans)]
        [out : ResultCompilerWindowsBatchArtifact
          (begin
            (compiler_ast_types.ast-node-pool-reader-use! pools)
            (if (>= opt-level 1)
              (compiler_driver_core.compiler-driver-retire-lowered-source-arena!)
              unit)
            (compiler-windows-batch-emit-lowered
              backend-state
              pools
              input-path
              emit-program
              emit-spans
              mode
              opt-level
              emit-entry
              force-assembly
              emit-side-assembly
              profile-state
              typecheck-state
              lower-state))]
        (if (= opt-level 0)
          (compiler_driver_core.compiler-driver-retire-lowered-source-arena!)
          unit)
        (compiler_driver_core.compiler-driver-release-lower-arenas-after-emit!
          lower-state)
        (compiler_ast_types.ast-node-pool-reader-clear!)
        (compiler_driver_core.compiler-driver-restore-frontend-return-arena!)
        out)]
    [(Err diag advisories)
      (compiler_driver_core.compiler-driver-restore-frontend-return-arena!)
      (Err diag advisories)]))

(define (compiler-windows-batch-state-emit-file
  [state : compiler_driver_core.CompilerDriverState]
  [input-path : String]
  [stdlib-roots : windows_coff_svec.Vec]
  [opt-level : i64]
  [mode : be_state.CompilerBackendMode]
  [cfgs : sym_i64_env.SymI64Env]
  [emit-entry : bool]
  [force-assembly : bool]) : ResultCompilerWindowsBatchArtifact
  (begin
    (cfg
      compile-profile
      (compiler_driver_core.compiler-driver-profile-start-total
        (compiler_driver_core.compiler-driver-state-profile state)))
    (let
      [target : be_state.CompilerBackendTarget (Windows)]
      [lowered : compiler_driver_core.ResultCompilerDriverLowered
        (compiler_driver_core.compiler-driver-load-and-lower-escaping-with-state-and-retirement
          (owned_view.compiler-owned-shared-view state)
          (owned_view.compiler-owned-shared-view input-path)
          target
          stdlib-roots
          mode
          (compiler_driver_core.compiler-driver-state-target-cfgs
            state
            target
            cfgs)
          (>= opt-level 1)
          opt-level)]
      ;; No builtin reinstall here; this state's parse-derived table is still
      ;; installed and id values are spelling-derived and state-independent.
      (compiler-windows-batch-emit-lowered-result
        input-path
        lowered
        mode
        opt-level
        emit-entry
        force-assembly
        false))))