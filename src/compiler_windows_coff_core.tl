;; compiler_windows_coff_core.tl - Windows COFF batch emission.
(import compiler_backend_state as be_state)
(import compiler_owned_view as owned_view)
(import stdlib.iterator)
(import stdlib.text_buf)
(import stdlib.vector)
(import (vector.vector String) as windows_coff_svec)
(import compiler_assemble_windows_x64 as windows_asm)
(import compiler_object_coff as coff)
(import compiler_profile_state as profile_state)
(import compiler_driver_core)
(import compiler_lower)
(import compiler_typecheck_core)
(import compiler_ast_types)
(import compiler_backend)
(import compiler_ir_types)
(import compiler_diagnostic)
(import sym_i64_env)
(cfg test (import stdlib.test))

(defenum ResultCompilerWindowsBatchArtifact
  (:must-use)
  (CoffObject String compiler_diagnostic.CompilerAdvisoryList)
  (Assembly text_buf.TextBuf String compiler_diagnostic.CompilerAdvisoryList)
  (Err
    (Box compiler_diagnostic.CompilerDiagnostic)
    compiler_diagnostic.CompilerAdvisoryList))

;; A COFF serializer Err is fatal: it keeps its message and never selects
;; Assembly.
(define (compiler-windows-batch-coff-artifact
  [input-path : String]
  [assembled : coff.ResultCompilerObjectCoff]
  [advisories : compiler_diagnostic.CompilerAdvisoryList]) : ResultCompilerWindowsBatchArtifact
  (match assembled
    [(Ok object) (CoffObject object advisories)]
    [(Err message)
      (Err
        (box
          (compiler_diagnostic.compiler-diagnostic-object-assembly
            input-path
            "COFF"
            message))
        advisories)]))

(define (compiler-windows-batch-backend-diagnostic
  [input-path : String]
  [diag : (Box compiler_diagnostic.CompilerDiagnostic)]) : (Box
    compiler_diagnostic.CompilerDiagnostic)
  (box
    (compiler_diagnostic.compiler-diagnostic-with-fallback-path
      (deref diag)
      input-path)))

(define (compiler-windows-batch-emit-optimized
  [backend-state : be_state.CompilerBackendState]
  [pools : compiler_ast_types.AstNodePoolContext]
  [input-path : String]
  [program : compiler_ir_types.CompilerIrProgram]
  [spans : compiler_ir_types.CompilerSourceSpans]
  [mode : be_state.CompilerBackendMode]
  [emit-entry : bool]
  [force-assembly : bool]
  [profile-state : profile_state.CompilerProfileState]
  [typecheck-state : compiler_typecheck_core.TcJobState]
  [lower-state : compiler_lower.CompilerLowerState]) : ResultCompilerWindowsBatchArtifact
  (cfg
    compile-profile
    (compiler_driver_core.compiler-driver-profile-start-phase profile-state))
  (let
    [emitted
      (compiler_backend.compiler-backend-emit-program-target-with-mode-final-buffer-with-pools-and-crt-and-profile-state-backend-state
        backend-state
        pools
        program
        (Windows)
        mode
        spans
        emit-entry
        false
        profile-state)]
    [advisories
      (begin
        (cfg
          compile-profile
          (compiler_driver_core.compiler-driver-profile-finish-phase
            profile-state
            "backend.assembly"))
        (compiler_driver_core.compiler-driver-advisories-for-job
          typecheck-state))]
    (match emitted
      [(Err diag)
        (compiler_driver_core.compiler-driver-allocation-profile-snapshot-for-job!
          typecheck-state
          "backend.assembly-error"
          lower-state)
        (compiler_driver_core.compiler-driver-release-optimize-output!)
        (Err
          (compiler-windows-batch-backend-diagnostic input-path diag)
          advisories)]
      [(Ok asm)
        (compiler_driver_core.compiler-driver-allocation-profile-snapshot-for-job!
          typecheck-state
          "backend.assembly"
          lower-state)
        (compiler_driver_core.compiler-driver-release-optimize-output!)
        (if (or force-assembly (not emit-entry))
          (Assembly
            asm
            (if force-assembly
              "forced-assembly"
              "missing-entry-symbol")
            advisories)
          (let
            [final-text : String (text_buf.render asm)]
            [_start : unit
              (cfg
                compile-profile
                (compiler_driver_core.compiler-driver-profile-start-phase
                  profile-state)
                unit)]
            [assembled (windows_asm.assemble-windows-x64 (& final-text))]
            (cfg
              compile-profile
              (compiler_driver_core.compiler-driver-profile-finish-phase
                profile-state
                "assemble.coff-object"))
            (compiler_driver_core.compiler-driver-allocation-profile-snapshot-for-job!
              typecheck-state
              "assemble.coff-object"
              lower-state)
            (compiler-windows-batch-coff-artifact
              input-path
              assembled
              advisories)))])))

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
  [closed-executable : bool]
  [force-assembly : bool]) : ResultCompilerWindowsBatchArtifact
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
            (compiler_driver_core.compiler-driver-set-closed-executable!
              backend-state
              closed-executable
              opt-level
              emit-entry
              false
              (compiler_ir_types.compiler-source-spans-debug? (& emit-spans)))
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
        (compiler_driver_core.compiler-driver-closed-executable-image?
          target
          opt-level
          cfgs
          emit-entry)
        force-assembly))))

(cfg
  test
  (test
    compiler-windows-batch-coff-serializer-err-is-fatal
    (let
      [forced : coff.ResultCompilerObjectCoff
        (Err "COFF object exceeds the output size limit")]
      (match (compiler-windows-batch-coff-artifact
        "input.tl"
        forced
        (compiler_diagnostic.compiler-advisory-list-empty))
        [(Err diag _)
          (let
            [notes
              (compiler_diagnostic.compiler-diagnostic-notes
                (& (__tl-box-place diag)))]
            (test.assert-owned-string-eq
              (compiler_diagnostic.compiler-diagnostic-code-or-empty
                (& (__tl-box-place diag)))
              "E0730"
              "object assembly code")
            (test.assert-i64-eq
              (compiler_diagnostic.compiler-diagnostic-note-list-count
                (& notes))
              1
              "one note")
            (test.assert-owned-string-eq
              (compiler_diagnostic.compiler-diagnostic-note-list-get
                (& notes)
                0)
              "COFF object exceeds the output size limit"
              "original serializer message"))]
        [(CoffObject _ _) (test.assert-true false "Err selected an object")]
        [(Assembly _ _ _) (test.assert-true false "Err fell back to assembly")]))))