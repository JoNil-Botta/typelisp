;; compiler_typecheck_api.tl - Public typechecker API used by compiler tools.
(import compiler_owned_view as owned_view)
(import stdlib.vector)
(import stdlib.string)
(import (vector.vector String) as svec)
(import compiler_typecheck_core as tc_core)
(import compiler_load as load)
(import compiler_specialize as spec)
(import compiler_ast_types as ast)
(import compiler_symbols as csym)
(import compiler_cfg_core as cfg_core)
(import compiler_parse_core as parser)
(import compiler_diagnostic as cdiag)
(import sym_i64_env)
(import compiler_builtin_ids as cbi)
(import compiler_intern as ci)

(define (compiler-typecheck-prefix-cache-scope
  [kind : String]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env])
  (:cold) : String
  (load.compiler-load-prelude-cache-key kind (& stdlib-roots) cfgs))

(define (compiler-typecheck-reset-load-session!)
  (:cold) : unit
  (load.compiler-load-session-reset-pools!)
  (load.compiler-load-session-reset-interns!)
  (cbi.compiler-builtin-initialize-for-parse!)
  (tc_core.compiler-typecheck-reset-intern-owned-state!))

;; One typecheck run: the loader, prefix-snapshot and job state it runs in, the
;; program and its declaration paths, the stdlib roots and cfgs its imports load
;; with, the prefix-cache scope, and the pools and intern state the program
;; lives in.
(defstruct TypecheckRequest
  (load-state load.CompilerLoadSessionState)
  (prefix-cache tc_core.TcPrefixSnapshotCacheState)
  (job-state tc_core.TcJobState)
  (program ast.AstProgram)
  (paths ast.AstDeclPathList)
  (stdlib-roots svec.Vec)
  ;; The directory of the load's entry, which generated imports name their
  ;; moduleless sources below (`compiler-load-source-identity`).
  (source-root String)
  (cfgs sym_i64_env.SymI64Env)
  (cache-scope String)
  (pools ast.AstNodePoolContext)
  (intern-state ci.InternCompatState)
  (semantic-observer tc_core.TcSemanticObserver)
  (retain-global-call-effects bool))

;; A serial/test run: the serial loader, prefix-cache and job state, and the
;; active pools and intern state, captured in that order.
(define (typecheck-request-serial
  [program : ast.AstProgram]
  [paths : ast.AstDeclPathList]
  [stdlib-roots : svec.Vec]
  [source-root : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-scope : String])
  (:cold) : TypecheckRequest
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [load-state : load.CompilerLoadSessionState
      (load.compiler-load-serial-test-session-state)]
    (TypecheckRequest
      load-state
      (tc_core.tc-prefix-snapshot-serial-test-cache-state-shared-view)
      (tc_core.tc-serial-job-state)
      program
      paths
      stdlib-roots
      (string.copy source-root)
      cfgs
      cache-scope
      pools
      (ci.intern-compat-state-capture-active)
      (tc_core.TcSemanticObserver 0)
      false)))

(define (typecheck-compiler-request [request : TypecheckRequest])
  (:cold) : tc_core.ResultCompilerTypecheck
  (tc_core.tc-typecheck-checked-result-summary
    (typecheck-compiler-request-checked request)))

;; Serial/test entries.
(define (typecheck-compiler-program-with-paths-cache
  [program : ast.AstProgram]
  [paths : ast.AstDeclPathList]
  [stdlib-roots : svec.Vec]
  [source-root : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-scope : String])
  (:cold) : tc_core.ResultCompilerTypecheck
  (typecheck-compiler-request
    (typecheck-request-serial
      program
      paths
      stdlib-roots
      source-root
      cfgs
      cache-scope)))

(define (typecheck-compiler-program-with-paths
  [program : ast.AstProgram]
  [paths : ast.AstDeclPathList])
  (:cold) : tc_core.ResultCompilerTypecheck
  (typecheck-compiler-program-with-paths-cache
    program
    paths
    (svec.new)
    ""
    (typecheck-compiler-source-language-cfgs)
    (tc_core.tc-prefix-default-cache-scope)))

(defenum ResultCompilerDocExpand
  (Ok ast.AstProgram ast.AstDeclPathList)
  (Err (Box cdiag.CompilerDiagnostic)))

(define (typecheck-post-expand-keep [result : tc_core.ResultMacroExpand])
  (:cold) : tc_core.ResultMacroExpand
  result)

;; POST-EXPAND sees the expanded program before specialization: a test harness
;; prunes it to what its tests reach (#11196); other callers keep it whole.
(define (typecheck-compiler-generate-and-expand!
  [load-state : load.CompilerLoadSessionState]
  [job-state : tc_core.TcJobState]
  [program : (& ast.AstProgram)]
  [paths : (& ast.AstDeclPathList)]
  [stdlib-roots : svec.Vec]
  [source-root : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [intern-state : (&mut ci.InternCompatState)]
  [post-expand : (-> tc_core.ResultMacroExpand tc_core.ResultMacroExpand)])
  (:cold) : tc_core.ResultMacroExpand
  (tc_core.tc-spmd-inline-helper-stack-reset-for-job! job-state)
  (tc_core.tc-macro-call-site-state-reset!
    (tc_core.tc-job-state-macro-call-sites job-state))
  (let
    [owner-context : spec.SpecOwnerContext
      (spec.spec-owner-context-new pools intern-state)]
    [generated-result : spec.ResultGenProgramWithPaths
      (spec.gen-normalize-program-with-paths-and-pools-and-intern-state
        program
        paths
        ""
        owner-context)]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    ;; Publish generated IDs before legacy macro/symbol consumers run.
    (ci.intern-compat-state-install! intern-state)
    (match generated-result
      [(Ok generated generated-paths)
        (let
          [expanded : tc_core.ResultMacroExpand
            (tc_core.macro-expand-program-with-paths-and-pools-roots-cfg-with-load-state-and-job-state-and-intern-state
              load-state
              job-state
              generated
              generated-paths
              pools
              stdlib-roots
              source-root
              cfgs
              (owned_view.compiler-owned-reference-shared-view intern-state))]
          [macro-result : tc_core.ResultMacroExpand (post-expand expanded)]
          (ast.ast-node-pool-context-capture-writes! pools)
          (ci.intern-compat-state-capture-from-globals! intern-state)
          macro-result)]
      [(Err diag) (Err diag)])))

(define (typecheck-compiler-specialize-expanded!
  [expanded : ast.AstProgram]
  [expanded-paths : ast.AstDeclPathList]
  [pools : ast.AstNodePoolContext]
  [intern-state : (&mut ci.InternCompatState)])
  (:cold) : spec.ResultSpecProgramWithPaths
  (if (not (spec.compiler-specialize-needed-with-pools (& expanded) pools))
    (Ok expanded expanded-paths)
    (let
      [owner-context : spec.SpecOwnerContext
        (spec.spec-owner-context-new pools intern-state)]
      [normalized-result : spec.ResultGenProgramWithPaths
        (spec.gen-normalize-program-with-paths-and-pools-and-intern-state
          (& expanded)
          (& expanded-paths)
          (tc_core.tc-decl-path-list-last (& expanded-paths) "")
          owner-context)]
      ;; Publish explicit normalization mutations before matching either result
      ;; or entering legacy phases.
      (unsafe
        (ast.ast-node-pool-context-install! pools))
      (ci.intern-compat-state-install! intern-state)
      (match normalized-result
        [(Ok normalized normalized-paths)
          (if (not
            (spec.compiler-specialize-needed-with-pools (& normalized) pools))
            (Ok normalized normalized-paths)
            (let
              [symbol-result : csym.ResultCompilerSymbolsDiagnostic
                (csym.build-compiler-symbols-diagnostic-with-paths
                  (& normalized)
                  (& normalized-paths))]
              (ast.ast-node-pool-context-capture-writes! pools)
              (ci.intern-compat-state-capture-from-globals! intern-state)
              (match symbol-result
                [(Ok _)
                  (let
                    [specialized-result : spec.ResultSpecProgramWithPaths
                      (spec.compiler-specialize-program-with-paths-and-pools-and-intern-state
                        (& normalized)
                        (& normalized-paths)
                        (tc_core.tc-decl-path-list-last (& normalized-paths) "")
                        pools
                        intern-state)]
                    (unsafe
                      (ast.ast-node-pool-context-install! pools))
                    (ci.intern-compat-state-install! intern-state)
                    specialized-result)]
                [(Err diag) (Err diag)])))]
        [(Err diag) (Err diag)]))))

(define (typecheck-compiler-doc-expand-program-with-paths-and-load-state-and-job-state-and-pools-and-intern-state
  [load-state : load.CompilerLoadSessionState]
  [job-state : tc_core.TcJobState]
  [program : ast.AstProgram]
  [paths : ast.AstDeclPathList]
  [stdlib-roots : svec.Vec]
  [source-root : (& str)]
  [pools : ast.AstNodePoolContext]
  [intern-state : ci.InternCompatState])
  (:cold) : ResultCompilerDocExpand
  (let
    [saved-selection : ast.AstPoolSelection (ast.ast-pool-selection-save)]
    [_select : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools))]
    [intern-state : ci.InternCompatState intern-state]
    [phase-result : ResultCompilerDocExpand
      (match (typecheck-compiler-generate-and-expand!
        load-state
        job-state
        (& program)
        (& paths)
        stdlib-roots
        source-root
        (typecheck-compiler-source-language-cfgs)
        pools
        (&mut intern-state)
        typecheck-post-expand-keep)
        [(Ok expanded expanded-paths) (Ok expanded expanded-paths)]
        [(Err diag) (Err diag)])]
    (unsafe
      (ast.ast-pool-selection-restore! saved-selection))
    phase-result))

(cfg
  test
  (define compiler-typecheck-pipeline-runs : i64
    0))

;; Generate declaration families before type-directed macro expansion; then
;; normalize generated declarations, specialize if needed, and typecheck once.
;; Summary and checked callers use the same owner publication and pool guards.
(define (typecheck-compiler-request-checked [request : TypecheckRequest])
  (:cold) : tc_core.ResultCompilerTypecheckChecked
  (typecheck-compiler-request-checked-with-post-expand
    request
    typecheck-post-expand-keep))

(define (typecheck-compiler-request-checked-with-post-expand
  [request : TypecheckRequest]
  [post-expand : (-> tc_core.ResultMacroExpand tc_core.ResultMacroExpand)])
  (:cold) : tc_core.ResultCompilerTypecheckChecked
  (let
    [saved-selection : ast.AstPoolSelection (ast.ast-pool-selection-save)]
    [_select : unit
      (unsafe
        (ast.ast-node-pool-context-install! request.pools))]
    [observer-job : tc_core.TcJobState request.job-state]
    [_parser-owner : unit
      (tc_core.tc-job-state-set-parser-control!
        observer-job
        (parser.compiler-parse-control-from-cfg request.cfgs))]
    [previous-observer : tc_core.TcSemanticObserver
      (tc_core.tc-job-state-semantic-observer observer-job)]
    [_observer-installed : unit
      (tc_core.tc-job-state-set-semantic-observer!
        observer-job
        request.semantic-observer)]
    [checked-result : tc_core.ResultCompilerTypecheckChecked
      (match request
        [(TypecheckRequest
            load-state
            prefix-cache
            job-state
            program
            paths
            stdlib-roots
            source-root
            cfgs
            cache-scope
            pools
            request-intern-state
            _semantic-observer
            retain-global-call-effects)
          (let
            [_pipeline-probe : unit
              (cfg test (+= compiler-typecheck-pipeline-runs 1) unit)]
            [intern-state : ci.InternCompatState request-intern-state]
            (tc_core.tc-typecheck-checked-result-with-pool-check
              job-state
              (match (typecheck-compiler-generate-and-expand!
                (owned_view.compiler-owned-shared-view load-state)
                job-state
                (& program)
                (& paths)
                (owned_view.compiler-owned-shared-view stdlib-roots)
                (& source-root)
                cfgs
                pools
                (&mut intern-state)
                post-expand)
                [(Ok expanded expanded-paths)
                  (match (typecheck-compiler-specialize-expanded!
                    expanded
                    expanded-paths
                    pools
                    (&mut intern-state))
                    [(Ok final-program final-paths)
                      (tc_core.typecheck-compiler-specialized-program-with-paths-checked-cache-with-pools-and-source-names-and-prefix-cache-state-and-intern-state
                        load-state
                        prefix-cache
                        job-state
                        final-program
                        final-paths
                        stdlib-roots
                        cache-scope
                        pools
                        (ci.intern-source-name-session-handle
                          (ci.intern-source-name-session-from-state
                            intern-state))
                        intern-state
                        retain-global-call-effects)]
                    [(Err diag)
                      (Err (cdiag.compiler-diagnostic-list-box-single diag))])]
                [(Err diag)
                  (Err (cdiag.compiler-diagnostic-list-box-single diag))])))])]
    (tc_core.tc-job-state-set-semantic-observer! observer-job previous-observer)
    ;; Only query-local views refer to the positional index. Later lowering
    ;; queries rebuild it from their retained program in the same job.
    (tc_core.tc-module-decl-index-release!
      (tc_core.tc-job-state-macro-state observer-job))
    (unsafe
      (ast.ast-pool-selection-restore! saved-selection))
    checked-result))

(define (typecheck-compiler-program-with-paths-checked-cache
  [program : ast.AstProgram]
  [paths : ast.AstDeclPathList]
  [stdlib-roots : svec.Vec]
  [source-root : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-scope : String])
  (:cold) : tc_core.ResultCompilerTypecheckChecked
  (typecheck-compiler-request-checked
    (typecheck-request-serial
      program
      paths
      stdlib-roots
      source-root
      cfgs
      cache-scope)))

(define (typecheck-compiler-program-with-paths-checked
  [program : ast.AstProgram]
  [paths : ast.AstDeclPathList])
  (:cold) : tc_core.ResultCompilerTypecheckChecked
  (typecheck-compiler-program-with-paths-checked-cache
    program
    paths
    (svec.new)
    ""
    (typecheck-compiler-source-language-cfgs)
    (tc_core.tc-prefix-default-cache-scope)))

(define (typecheck-compiler-program [program : ast.AstProgram])
  (:cold) : tc_core.ResultCompilerTypecheck
  (typecheck-compiler-program-with-paths program (ast.ast-decl-path-list-new)))

(define (typecheck-compiler-source-language-cfgs)
  (:cold) : sym_i64_env.SymI64Env
  (cbi.compiler-builtin-initialize-for-parse!)
  (cfg_core.compiler-cfg-empty))

(define (typecheck-compiler-source-load [src : String])
  (:cold) : load.ResultCompilerLoadWithPaths
  (let
    [stdlib-roots : svec.Vec (svec.new)]
    ;; In-process source tests run without embedded stdlib; mark `stdlib/` as
    ;; the stdlib provider root so real stdlib imports keep stdlib provenance.
    [_stdlib-root : unit
      (begin
        (svec.push-ref! (&mut stdlib-roots) "stdlib")
        (load.compiler-load-session-state-note-configured-stdlib-roots!
          (& load.compiler-load-active-session-state)
          (& stdlib-roots)))]
    [cfgs : sym_i64_env.SymI64Env (typecheck-compiler-source-language-cfgs)]
    (match (load.compiler-load-core-macro-prelude-with-roots-cfg
      (sym_i64_env.sym-i64-empty)
      (& stdlib-roots)
      cfgs)
      [(Ok prelude-decls prelude-paths prelude-modules prelude-seen)
        (match (load.compiler-load-source-with-paths-and-roots-cfg
          ""
          (& src)
          prelude-seen
          (& stdlib-roots)
          cfgs)
          [(Ok entry-decls entry-paths entry-modules seen)
            (Ok
              (load.compiler-load-decl-list-append
                (& prelude-decls)
                (& entry-decls))
              (load.compiler-load-decl-path-list-append
                (& prelude-paths)
                (& entry-paths))
              (load.compiler-load-decl-module-list-append
                (& prelude-modules)
                (& entry-modules))
              seen)]
          [(Err diag) (Err diag)])]
      [(Err diag) (Err diag)])))

(define (typecheck-compiler-source-decl-has-stdlib-import?
  [decl : (& ast.AstDecl)])
  (:cold) : bool
  (match decl
    [(Import _ (Spec (Module) path _ _ _))
      (load.compiler-load-stdlib-import?
        (load.compiler-load-dotted-module-path path))]
    [(Unsafe inner-box)
      (typecheck-compiler-source-decl-has-stdlib-import? inner-box)]
    [_ false]))

(define (typecheck-compiler-source-program-has-stdlib-import?
  [program : (& ast.AstProgram)])
  (:cold) : bool
  (match program
    [(Program decls-box)
      (let
        [n : i64 (ast.ast-decl-list-len decls-box)]
        [i : i64 0]
        (while (< i n)
          (when
            (typecheck-compiler-source-decl-has-stdlib-import?
              (ast.ast-decl-list-ref-borrowed decls-box i))
            (return true))
          (+= i 1))
        false)]))

(define (typecheck-compiler-source [src : String])
  (:cold) : tc_core.ResultCompilerTypecheck
  (let
    [_cache-reset : unit (tc_core.tc-prefix-snapshot-cache-clear!)]
    [_dedup-reset : unit (ast.ty-node-dedup-clear!)]
    [_reset-before : unit (tc_core.compiler-typecheck-reset-file-state!)]
    [result : tc_core.ResultCompilerTypecheck
      (match (parser.parse-ast-source-diagnostic "" (& src))
        [(Ok program)
          ;; Keep synthetic in-memory fixtures on the historical direct path,
          ;; but route real stdlib imports through the loader so macro imports
          ;; see loaded stdlib macro definitions and alias markers.
          (if (typecheck-compiler-source-program-has-stdlib-import? (& program))
            (match (typecheck-compiler-source-load src)
              [(Ok decls paths _ _)
                (typecheck-compiler-program-with-paths
                  (ast.ast-program decls)
                  paths)]
              [(Err diag)
                (Err (cdiag.compiler-diagnostic-list-box-single diag))])
            (typecheck-compiler-program program))]
        [(Err diag) (Err (cdiag.compiler-diagnostic-list-box-single diag))])]
    (tc_core.compiler-typecheck-reset-file-state!)
    result))

(define (compiler-typecheck-summary-score
  [summary : tc_core.CompilerTypecheckSummary])
  (:cold) : i64
  (match summary
    [(CompilerTypecheckSummary values functions externs)
      (+ values (+ (* functions 10) (* externs 100)))]))