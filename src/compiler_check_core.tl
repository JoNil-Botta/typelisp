(import cli_event_core as events)
(import cli_option_core as cli_option)

;; compiler_check_core.tl - Shared selfhost check/typecheck helpers.
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(cfg compile-profile (import stdlib.str_cat_runtime as str_cat))
(cfg compile-profile (import stdlib.io))
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as svec)
(cfg compile-profile (import stdlib.profile))
(import compiler_load)
(import compiler_lower as lower)
(import compiler_dependency_tlci)
(import compiler_source_overlay as source_overlay)
(import compiler_parse_core as parser)
(import compiler_ast_types as ast)
(import compiler_cfg_core as cfg_core)
(import compiler_diagnostic as cdiag)
(import compiler_intern as ci)
(import compiler_typecheck_api)
(import compiler_typecheck_core as tc)
(import compiler_target_cfg_core as target_cfg)
(import tli_cli_core as tli_cli)
(import sym_i64_env)
(import package_profile_core as pkg_profile)

;; The observed consumer runs before checker pools retire. Fact producers
;; supply their observer and publication callback; ordinary check imports do
;; not depend on their record schema or collector.
(defstruct CompilerCheckLoadedProgram
  (decls ast.AstDeclList)
  (paths ast.AstDeclPathList)
  (unsafe-excluded-functions tc.TcUnusedUnsafeExcludedFunctions))

(defenum CompilerCheckPreparation
  (Unchanged)
  (Prepare
    (->
      (& source str)
      ast.AstDeclList
      ast.AstDeclPathList
      bool
      CompilerCheckLoadedProgram)))

;; The entry of a prepared check. `Parsed` is the caller's pre-expansion parse
;; (lint, #7427): the caller reset the session pools, parsed into them with
;; the request's cfgs and owns the parse state those cfgs carry. The check
;; loads that program as is, without a pool reset or a second parse.
(defenum CompilerCheckEntry
  (Text String)
  (Parsed ast.AstProgram))

(defenum CompilerSemanticCheckInput
  (Source String String)
  (PreparedSource String CompilerCheckEntry CompilerCheckPreparation)
  (PreparedPackageSource
    String
    CompilerCheckEntry
    String
    compiler_load.CompilerPkgDeps
    CompilerCheckPackageGraph
    CompilerCheckPreparation)
  (File String)
  (PackageEntry String String compiler_load.CompilerPkgDeps bool))

;; What observes one check: the semantic observer installed on its job,
;; whether its parse records binding tokens, and the consumer run once the
;; check has ended while its facts are still live.
(defstruct CompilerCheckObservation
  (observer tc.TcSemanticObserver)
  (binding-origins bool)
  (consumer-context i64)
  (consumer (-> i64 unit)))

(defstruct CompilerObservedCheckRequest
  (input CompilerSemanticCheckInput)
  (stdlib-roots svec.Vec)
  (cfgs sym_i64_env.SymI64Env)
  (job-state tc.TcJobState)
  (observation CompilerCheckObservation))

;; An installed observation. Parses that should carry its origins use
;; `compiler-check-observe-cfgs`; `compiler-check-observe-finish!` restores the
;; job and runs the consumer.
(defstruct CompilerCheckObserving
  (job tc.TcJobState)
  (parse-state parser.CompilerParseState)
  (previous-parser-control i64)
  (previous tc.TcSemanticObserver)
  (consumer-context i64)
  (consumer (-> i64 unit)))

;; A check observed only when a consumer asked for its facts.
(defenum CompilerCheckObserver
  (Unobserved)
  (Observed CompilerCheckObservation))

(defenum CompilerCheckObserverState
  (Idle)
  (Active CompilerCheckObserving))

;: A copy of `observer`; an observation is its addresses and flags.
(define (compiler-check-observer-copy [observer : (& CompilerCheckObserver)])
  (:cold) : CompilerCheckObserver
  (match observer
    [(Unobserved) Unobserved]
    [(Observed observation)
      (Observed
        (CompilerCheckObservation
          observation.observer
          observation.binding-origins
          observation.consumer-context
          observation.consumer))]))

(define (compiler-check-observer-begin!
  [job : tc.TcJobState]
  [observer : CompilerCheckObserver])
  (:cold) : CompilerCheckObserverState
  (match observer
    [(Unobserved) Idle]
    [(Observed observation)
      (Active (compiler-check-observe-begin! job observation))]))

(define (compiler-check-observer-cfgs
  [state : (& CompilerCheckObserverState)]
  [cfgs : sym_i64_env.SymI64Env])
  (:cold) : sym_i64_env.SymI64Env
  (match state
    [(Idle) cfgs]
    [(Active observing) (compiler-check-observe-cfgs observing cfgs)]))

(define (compiler-check-observer-finish! [state : CompilerCheckObserverState])
  (:cold) : unit
  (match state
    [(Idle) unit]
    [(Active observing) (compiler-check-observe-end! observing true)]))

;: End an observation whose check did not run, delivering nothing.
(define (compiler-check-observer-abandon! [state : CompilerCheckObserverState])
  (:cold) : unit
  (match state
    [(Idle) unit]
    [(Active observing) (compiler-check-observe-end! observing false)]))

(define (compiler-check-observe-begin!
  [job : tc.TcJobState]
  [observation : CompilerCheckObservation])
  (:cold) : CompilerCheckObserving
  (let
    [previous-parser-control : i64 (tc.tc-job-state-parser-control job)]
    [parse-state : parser.CompilerParseState (parser.compiler-parse-state-new)]
    [_binding-tokens : unit
      (parser.compiler-parse-state-set-binding-origins!
        (&mut parse-state)
        observation.binding-origins)]
    [previous : tc.TcSemanticObserver (tc.tc-job-state-semantic-observer job)]
    (tc.tc-job-state-set-semantic-observer! job observation.observer)
    (CompilerCheckObserving
      job
      parse-state
      previous-parser-control
      previous
      observation.consumer-context
      observation.consumer)))

(define (compiler-check-observe-cfgs
  [observing : (& CompilerCheckObserving)]
  [cfgs : sym_i64_env.SymI64Env])
  (:cold) : sym_i64_env.SymI64Env
  (parser.compiler-parse-state-cfgs (& observing.parse-state) cfgs))

(define (compiler-check-observe-finish! [observing : CompilerCheckObserving])
  (:cold) : unit
  (compiler-check-observe-end! observing true))

(define (compiler-check-observe-end!
  [observing : CompilerCheckObserving]
  [deliver : bool])
  (:cold) : unit
  (tc.tc-job-state-set-semantic-observer! observing.job observing.previous)
  (when deliver (observing.consumer observing.consumer-context))
  (parser.compiler-parse-origin-reset!
    (parser.compiler-parse-array-data-addr
      observing.parse-state.semantic-origins))
  (tc.tc-job-state-set-parser-control!
    observing.job
    observing.previous-parser-control))

(defenum ResultCompilerCheck
  (:must-use)
  (Ok tc.CompilerTypecheckSummary cdiag.CompilerAdvisoryList)
  (Err (Box cdiag.CompilerDiagnosticList) cdiag.CompilerAdvisoryList))

(defenum ResultCompilerCheckWithPaths
  (:must-use)
  (Ok
    tc.CompilerTypecheckSummary
    ast.AstDeclPathList
    cdiag.CompilerAdvisoryList)
  (Err (Box cdiag.CompilerDiagnosticList) cdiag.CompilerAdvisoryList))

;; A check answered from one admitted overlay generation (#7455): the check's
;; own result and the ledger of every source it consumed, in first-read order.
(defstruct CompilerCheckOverlayResult
  (check ResultCompilerCheck)
  (ledger source_overlay.CompilerSourceLedger))

(defenum ResultCompilerCheckOverlay
  (:must-use)
  (Checked CompilerCheckOverlayResult)
  (Rejected source_overlay.CompilerSourceOverlayError))

(defstruct CompilerCheckOverlayPackageResult
  (check ResultCompilerCheckWithPaths)
  (ledger source_overlay.CompilerSourceLedger))

(defenum ResultCompilerCheckOverlayPackage
  (:must-use)
  (Checked CompilerCheckOverlayPackageResult)
  (Rejected source_overlay.CompilerSourceOverlayError))

(define (compiler-check-advisories-for-job [job-state : tc.TcJobState])
  (:cold) : cdiag.CompilerAdvisoryList
  (cdiag.compiler-advisory-sink-snapshot
    (tc.tc-job-state-advisory-sink job-state)))

(define (compiler-check-serial-advisories)
  (:cold) : cdiag.CompilerAdvisoryList
  (compiler-check-advisories-for-job (tc.tc-serial-job-state)))

(cfg
  compile-profile
  (define compiler-check-profile-start-ms : i64
    0))

(cfg
  compile-profile
  (define (compiler-check-profile-start)
    (:cold) : unit
    (set! compiler-check-profile-start-ms (profile.now-ms))))

(cfg
  compile-profile
  (define (compiler-check-profile-finish [phase : String])
    (:cold) : unit
    (io.print-error
      (str_cat.str-cat
        "compile-profile|check."
        phase
        "|"
        (string.int->string
          (- (profile.now-ms) compiler-check-profile-start-ms))
        "|0|0|0\n"))))

(define (compiler-check-language-cfgs)
  (:cold) : sym_i64_env.SymI64Env
  (target_cfg.compiler-target-cfgs
    (target_cfg.compiler-target-cfg-host)
    (cfg_core.compiler-cfg-empty)))

(define (compiler-check-diagnostic-with-fallback-path
  [diag : cdiag.CompilerDiagnostic]
  [path : String])
  (:cold) : cdiag.CompilerDiagnostic
  (cdiag.compiler-diagnostic-with-fallback-path diag path))

(define (compiler-check-diagnostics-with-fallback-path
  [diagnostics : cdiag.CompilerDiagnosticList]
  [path : String])
  (:cold) : cdiag.CompilerDiagnosticList
  (let
    [count : i64 (cdiag.compiler-diagnostic-list-count diagnostics)]
    [out : cdiag.CompilerDiagnosticList
      (cdiag.compiler-diagnostic-list-with-capacity count)]
    (for [index (iterator.range 0 count)]
      (cdiag.compiler-diagnostic-list-push!
        (&mut out)
        (compiler-check-diagnostic-with-fallback-path
          (cdiag.compiler-diagnostic-list-get diagnostics index)
          (owned_view.compiler-owned-shared-view path))))
    out))

(define (compiler-check-diagnostic-before?
  [left : (& left cdiag.CompilerDiagnostic)]
  [right : (& right cdiag.CompilerDiagnostic)])
  (:cold) : bool
  (let
    [left-primary : (& left cdiag.CompilerDiagnosticSpan) (& left.primary)]
    [right-primary : (& right cdiag.CompilerDiagnosticSpan) (& right.primary)]
    (if (string.eq (& left-primary.path) (& right-primary.path))
      (let
        [left-line : i64 left-primary.start-line]
        [right-line : i64 right-primary.start-line]
        (or
          (< left-line right-line)
          (and
            (= left-line right-line)
            (< left-primary.start-col right-primary.start-col))))
      false)))

(define (compiler-check-diagnostic-list-insert-source-order
  [diag : cdiag.CompilerDiagnostic]
  [sorted : (&mut sorted cdiag.CompilerDiagnosticList)])
  (:cold) : unit
  (let
    [count : i64 sorted.len]
    [index : i64 0]
    [found : bool false]
    (while (and (not found) (< index count))
      (if (compiler-check-diagnostic-before?
        (& diag)
        (cdiag.compiler-diagnostic-list-ref sorted index))
        (set! found true)
        (+= index 1)))
    (cdiag.compiler-diagnostic-list-insert! sorted index diag)))

(define (compiler-check-diagnostic-list-insert-all-source-order
  [incoming : cdiag.CompilerDiagnosticList]
  [sorted : (&mut sorted cdiag.CompilerDiagnosticList)])
  (:cold) : unit
  (let
    [count : i64 (cdiag.compiler-diagnostic-list-count incoming)]
    (for [index (iterator.range 0 count)]
      (compiler-check-diagnostic-list-insert-source-order
        (cdiag.compiler-diagnostic-list-get incoming index)
        sorted))))

;; The job's configured per-root error limit (`--max-errors`).
(define (compiler-check-error-limit [job-state : tc.TcJobState]) : i64
  (cdiag.compiler-error-budget-limit (tc.tc-job-state-error-budget job-state)))

(define (compiler-check-diagnostics-within-budget
  [diagnostics : cdiag.CompilerDiagnosticList]
  [budget : cdiag.CompilerErrorBudget])
  (:cold) : (Box cdiag.CompilerDiagnosticList)
  (let
    [owned : cdiag.CompilerDiagnosticList diagnostics]
    (cdiag.compiler-error-budget-apply! budget (&mut owned))
    (box owned)))

;; A root's parse errors join its check errors in source order, and its error
;; budget applies once to that stream.
(define (compiler-check-result-within-budget
  [parse-diagnostics : cdiag.CompilerDiagnosticList]
  [budget : cdiag.CompilerErrorBudget]
  [result : ResultCompilerCheck])
  (:cold) : ResultCompilerCheck
  (let
    [count : i64 (cdiag.compiler-diagnostic-list-count parse-diagnostics)]
    [owned-parse : cdiag.CompilerDiagnosticList
      (cdiag.compiler-diagnostic-list-with-capacity count)]
    (for [index (iterator.range 0 count)]
      (cdiag.compiler-diagnostic-list-push!
        (&mut owned-parse)
        (cdiag.compiler-diagnostic-list-get parse-diagnostics index)))
    (match result
      [(Ok summary advisories)
        (if (= count 0)
          (Ok summary advisories)
          (Err
            (compiler-check-diagnostics-within-budget owned-parse budget)
            advisories))]
      [(Err semantic-diagnostics advisories)
        (if (= count 0)
          (Err
            (compiler-check-diagnostics-within-budget
              (deref semantic-diagnostics)
              budget)
            advisories)
          (begin
            (compiler-check-diagnostic-list-insert-all-source-order
              (deref semantic-diagnostics)
              (&mut owned-parse))
            (Err
              (compiler-check-diagnostics-within-budget owned-parse budget)
              advisories)))])))

(define (compiler-check-reset-pools!)
  (:cold) : unit
  (compiler_load.compiler-load-session-reset-pools!))

(define (compiler-check-reset-interns!)
  (:cold) : unit
  (compiler_load.compiler-load-session-reset-interns!)
  (tc.compiler-typecheck-reset-intern-owned-state!))

(define (compiler-check-program
  [path : String]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-scope : String]
  [job-state : tc.TcJobState])
  (:cold) : ResultCompilerCheck
  (begin
    (cfg compile-profile (compiler-check-profile-start))
    (match (events.compiler-phase
      "typecheck"
      (& path)
      (compiler_typecheck_api.typecheck-compiler-request-checked
        (compiler_typecheck_api.TypecheckRequest
          (compiler_load.compiler-load-serial-test-session-state)
          (tc.tc-prefix-snapshot-serial-test-cache-state-shared-view)
          job-state
          (ast.ast-program decls)
          paths
          stdlib-roots
          (compiler_load.compiler-load-dirname (& path))
          cfgs
          cache-scope
          (ast.ast-node-pool-context-capture-active)
          (ci.intern-compat-state-capture-active)
          (tc.tc-job-state-semantic-observer job-state)
          false)))
      [(Ok summary ctx _ checked-paths)
        (begin
          (cfg compile-profile (compiler-check-profile-finish "typecheck"))
          (if (lower.lower-checked-program-has-unsupported-callable-reference-parameter?
            (& (compiler_load.compiler-load-serial-test-session-state))
            (& path)
            ctx
            checked-paths)
            (Err
              (cdiag.compiler-diagnostic-list-box-single
                (box
                  (cdiag.compiler-diagnostic-with-fallback-path
                    (lower.lower-function-reference-support-diagnostic)
                    path)))
              (compiler-check-advisories-for-job job-state))
            (Ok summary (compiler-check-advisories-for-job job-state))))]
      [(or (Partial diag _ _ _) (Err diag))
        (begin
          (cfg compile-profile (compiler-check-profile-finish "typecheck"))
          (Err
            (box
              (compiler-check-diagnostics-with-fallback-path (deref diag) path))
            (compiler-check-advisories-for-job job-state)))])))

;; A load that reported several independent failures returns the last one and
;; keeps all of them for the session to take; check reports every one.
(define (compiler-check-load-diagnostics
  [diag : (Box cdiag.CompilerDiagnostic)])
  (:cold) : (Box cdiag.CompilerDiagnosticList)
  (box
    (compiler_load.compiler-load-session-take-load-diagnostics
      (& compiler_load.compiler-load-active-session-state)
      (__tl-box-place diag))))

(define (compiler-check-loaded-with-prelude
  [path : String]
  [prelude-decls : ast.AstDeclList]
  [prelude-paths : ast.AstDeclPathList]
  [loaded : compiler_load.ResultCompilerLoadWithPaths]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-scope : String]
  [job-state : tc.TcJobState]
  [preparation : CompilerCheckPreparation])
  (:cold) : ResultCompilerCheck
  (match loaded
    [(Ok entry-decls entry-paths entry-modules _)
      (let
        [_load-finished : unit
          (cfg compile-profile (compiler-check-profile-finish "load"))]
        [decls : ast.AstDeclList
          (compiler_load.compiler-load-decl-list-append
            (& prelude-decls)
            (& entry-decls))]
        [paths : ast.AstDeclPathList
          (compiler_load.compiler-load-decl-path-list-append
            (& prelude-paths)
            (&
              (ast.ast-decl-path-list-with-modules
                entry-paths
                (& entry-modules))))]
        [program : CompilerCheckLoadedProgram
          (match preparation
            [(Unchanged)
              (CompilerCheckLoadedProgram
                decls
                paths
                tc.TcUnusedUnsafeExcludedFunctions.None)]
            [(Prepare prepare)
              (prepare
                (& path)
                decls
                paths
                (tc.tc-unused-unsafe-tracking-enabled?
                  (tc.tc-job-state-unused-unsafe job-state)))])]
        (tc.tc-unused-unsafe-exclude-functions!
          (tc.tc-job-state-unused-unsafe job-state)
          program.unsafe-excluded-functions)
        (compiler-check-program
          path
          program.decls
          program.paths
          stdlib-roots
          cfgs
          cache-scope
          job-state))]
    [(Err diag)
      (begin
        (cfg compile-profile (compiler-check-profile-finish "load"))
        (Err
          (compiler-check-load-diagnostics diag)
          (compiler-check-advisories-for-job job-state)))]))

(define (compiler-check-entry-parse
  [path : (& str)]
  [entry : CompilerCheckEntry]
  [cfgs : sym_i64_env.SymI64Env]
  [error-limit : i64])
  (:cold) : parser.ResultAstProgramRecovery
  (match entry
    [(Text source)
      (parser.parse-ast-source-recovery-diagnostic
        (string.copy path)
        (& source)
        cfgs
        error-limit)]
    [(Parsed program)
      (parser.ResultAstProgramRecovery.Parsed
        program
        (box (cdiag.compiler-diagnostic-list-empty)))]))

;; A `Parsed` entry already lives in the pools its caller reset.
(define (compiler-check-entry-reset-pools! [entry : (& CompilerCheckEntry)])
  (:cold) : unit
  (match entry
    [(Text _) (compiler-check-reset-pools!)]
    [(Parsed _) unit]))

(define (compiler-check-source-with-prelude-recovery
  [path : String]
  [entry : CompilerCheckEntry]
  [prelude-decls : ast.AstDeclList]
  [prelude-paths : ast.AstDeclPathList]
  [prelude-seen : sym_i64_env.SymI64Env]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-scope : String]
  [job-state : tc.TcJobState]
  [error-limit : i64]
  [preparation : CompilerCheckPreparation])
  (:cold) : ResultCompilerCheck
  (match (events.compiler-phase
    "parse"
    (& path)
    (compiler-check-entry-parse (& path) entry cfgs error-limit))
    [(Fatal diagnostics)
      (begin
        (cfg compile-profile (compiler-check-profile-finish "load"))
        (Err diagnostics (compiler-check-advisories-for-job job-state)))]
    [(Parsed program diagnostics)
      (let
        [parse-identity : compiler_load.CompilerLoadParseIdentity
          (compiler_load.compiler-load-parse-identity
            (& path)
            (& (compiler_load.compiler-load-canonical-module-id-from-path path))
            No)]
        [loaded : compiler_load.ResultCompilerLoadWithPaths
          (events.compiler-phase
            "load"
            (& path)
            (compiler_load.compiler-load-program-with-paths-and-roots-expect-cfg
              path
              program
              prelude-seen
              (& stdlib-roots)
              No
              cfgs
              parse-identity))]
        (compiler-check-result-within-budget
          (deref diagnostics)
          (tc.tc-job-state-error-budget job-state)
          (compiler-check-loaded-with-prelude
            path
            prelude-decls
            prelude-paths
            loaded
            stdlib-roots
            cfgs
            cache-scope
            job-state
            preparation)))]))

(define (compiler-check-loaded-cache-with-paths
  [path : String]
  [loaded : compiler_load.ResultCompilerLoadWithPaths]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-scope : String]
  [job-state : tc.TcJobState])
  (:cold) : ResultCompilerCheckWithPaths
  (match loaded
    [(Ok decls paths modules _)
      (let
        [owned-paths : ast.AstDeclPathList
          (ast.ast-decl-path-list-with-modules paths (& modules))]
        (begin
          (cfg compile-profile (compiler-check-profile-finish "load"))
          (match (compiler-check-program
            path
            decls
            (owned_view.compiler-owned-shared-view owned-paths)
            stdlib-roots
            cfgs
            cache-scope
            job-state)
            [(Ok summary advisories) (Ok summary owned-paths advisories)]
            [(Err diag advisories)
              (Err
                (compiler-check-diagnostics-within-budget
                  (deref diag)
                  (tc.tc-job-state-error-budget job-state))
                advisories)])))]
    [(Err diag)
      (begin
        (cfg compile-profile (compiler-check-profile-finish "load"))
        (Err
          (compiler-check-load-diagnostics diag)
          (compiler-check-advisories-for-job job-state)))]))

(define (compiler-check-file-with-roots
  [path : String]
  [stdlib-roots : svec.Vec])
  (:cold) : ResultCompilerCheck
  (compiler-check-file-with-roots-and-cfg
    path
    stdlib-roots
    (compiler-check-language-cfgs)))

;: Check `source` once with `observer` installed on the serial job.
(define (compiler-check-source-observed
  [path : String]
  [source : String]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [observer : CompilerCheckObserver])
  (:cold) : ResultCompilerCheck
  (let
    [job : tc.TcJobState (tc.tc-serial-job-state)]
    [observing : CompilerCheckObserverState
      (compiler-check-observer-begin! job observer)]
    [result : ResultCompilerCheck
      (compiler-check-source-with-roots-and-cfg-and-job-state
        path
        source
        stdlib-roots
        (compiler-check-observer-cfgs (& observing) cfgs)
        job)]
    (compiler-check-observer-finish! observing)
    result))

(define (compiler-check-file-with-roots-and-cfg
  [path : String]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env])
  (:cold) : ResultCompilerCheck
  (match (events.compiler-phase
    "read"
    (& path)
    (compiler_load.compiler-load-try-read-file-text (& path)))
    [(OkIoString source)
      (compiler-check-source-with-roots-and-cfg path source stdlib-roots cfgs)]
    [(ErrIoString _)
      (Err
        (cdiag.compiler-diagnostic-list-box-single
          (compiler_load.compiler-load-source-read-diagnostic (& path)))
        (cdiag.compiler-advisory-list-empty))]))

(define (compiler-check-package-source-with-prelude-recovery
  [path : String]
  [entry : CompilerCheckEntry]
  [prelude-decls : ast.AstDeclList]
  [prelude-paths : ast.AstDeclPathList]
  [prelude-seen : sym_i64_env.SymI64Env]
  [stdlib-roots : svec.Vec]
  [manifest-dir : String]
  [deps : compiler_load.CompilerPkgDeps]
  [cfgs : sym_i64_env.SymI64Env]
  [job-state : tc.TcJobState]
  [error-limit : i64]
  [preparation : CompilerCheckPreparation])
  (:cold) : ResultCompilerCheck
  (match (compiler-check-entry-parse (& path) entry cfgs error-limit)
    [(Fatal diagnostics)
      (begin
        (cfg compile-profile (compiler-check-profile-finish "load"))
        (Err diagnostics (compiler-check-advisories-for-job job-state)))]
    [(Parsed program diagnostics)
      (let
        [parse-identity : compiler_load.CompilerLoadParseIdentity
          (compiler_load.compiler-load-parse-identity
            (& path)
            (& (compiler_load.compiler-load-canonical-module-id-from-path path))
            No)]
        [loaded : compiler_load.ResultCompilerLoadWithPaths
          (compiler_load.compiler-load-package-program-with-paths-and-roots-expect
            path
            program
            prelude-seen
            (& stdlib-roots)
            No
            (& manifest-dir)
            (& deps)
            cfgs
            parse-identity)]
        (compiler-check-result-within-budget
          (deref diagnostics)
          (tc.tc-job-state-error-budget job-state)
          (compiler-check-loaded-with-prelude
            path
            prelude-decls
            prelude-paths
            loaded
            (owned_view.compiler-owned-shared-view stdlib-roots)
            cfgs
            (compiler_typecheck_api.compiler-typecheck-prefix-cache-scope
              "typecheck-prefix-check"
              stdlib-roots
              cfgs)
            job-state
            preparation)))]))

(define (compiler-check-target-from-cfgs [cfgs : sym_i64_env.SymI64Env])
  (:cold) : target_cfg.CompilerTargetCfg
  (if (cfg_core.compiler-cfg-enabled? cfgs (ci.intern "windows"))
    (target_cfg.CompilerTargetCfg.Windows)
    (target_cfg.CompilerTargetCfg.Linux)))

(define (compiler-check-package-open-tli-and-deps!
  [entry-path : (& str)]
  [target : target_cfg.CompilerTargetCfg]
  [stdlib-roots : (& svec.Vec)]
  [manifest-dir : (& str)]
  [deps : (& compiler_load.CompilerPkgDeps)]
  [cfgs : sym_i64_env.SymI64Env]
  [graph-cfgs : sym_i64_env.SymI64Env]
  [graph-roots : (& svec.Vec)])
  (:cold) : tli_cli.ResultTliPackageCatalogOpen
  (let
    [load-state : compiler_load.CompilerLoadSessionState
      (compiler_load.compiler-load-serial-test-session-state)]
    [overlay-active : bool
      (compiler_load.compiler-load-session-state-source-provider-active?
        (& load-state))]
    (unless
      overlay-active
      (compiler_dependency_tlci.compiler-dependency-tlci-prepare-deps!
        (owned_view.compiler-owned-shared-view load-state)
        (string.copy manifest-dir)
        (compiler_load.clone-compiler-pkg-deps deps)))
    (match (tli_cli.tli-open-catalog-for-session!
      (& load-state)
      entry-path
      target
      stdlib-roots
      cfgs
      1
      false)
      [(Err msg)
        (Err
          (box
            (cdiag.compiler-diagnostic-at-start (string.copy entry-path) msg)))]
      [(Ok)
        (if overlay-active
          (let
            [profile
              (compiler_load.compiler-load-session-package-profile
                (& load-state))]
            (compiler_load.compiler-load-session-state-set-dependency-tlci-force-source!
              load-state
              true)
            (tli_cli.tli-check-overlay-package-dep-tlci!
              profile
              manifest-dir
              deps))
          (tli_cli.tli-open-transitive-package-deps-diagnostic-for-session!
            (& load-state)
            manifest-dir
            deps
            target
            graph-cfgs
            graph-roots
            false))])))

(define (compiler-check-package-finish-tli-and-deps!)
  (:cold) : unit
  (let
    [load-state : compiler_load.CompilerLoadSessionState
      (compiler_load.compiler-load-serial-test-session-state)]
    (when
      (compiler_load.compiler-load-session-state-source-provider-active?
        (& load-state))
      (compiler_load.compiler-load-session-state-set-dependency-tlci-force-source!
        (compiler_load.compiler-load-serial-test-session-state)
        false))
    (cfg
      dependency-tlci-verification
      (compiler_dependency_tlci.compiler-dependency-tlci-verification-record!
        (owned_view.compiler-owned-shared-view load-state)
        "runtime-finished"
        -1))
    (compiler_dependency_tlci.compiler-dependency-tlci-verification-finish!
      (owned_view.compiler-owned-shared-view load-state))
    (compiler_load.compiler-load-tli-release!)
    (match (compiler_load.compiler-load-session-state-dependency-catalog-release!
      load-state)
      [(Ok) unit]
      [(Err _) unit])))

(defstruct CompilerCheckPackageGraph
  (disable-debug bool)
  (cfgs cfg_core.CompilerCfgSnapshot)
  (roots svec.Vec))

(define (compiler-check-package-graph
  [cfgs : sym_i64_env.SymI64Env]
  [roots : svec.Vec]) : CompilerCheckPackageGraph
  (CompilerCheckPackageGraph
    false
    (cfg_core.compiler-cfg-snapshot-from-env cfgs)
    roots))

(defstruct CompilerCheckPackageConfig
  (cfgs cfg_core.CompilerCfgSnapshot)
  (graph CompilerCheckPackageGraph))

(define (compiler-check-package-config
  [cfgs : sym_i64_env.SymI64Env]
  [graph-cfgs : sym_i64_env.SymI64Env]
  [graph-roots : svec.Vec]) : CompilerCheckPackageConfig
  (CompilerCheckPackageConfig
    (cfg_core.compiler-cfg-snapshot-from-env cfgs)
    (compiler-check-package-graph graph-cfgs graph-roots)))

;; Package source requests from an editor can resolve local dependencies from
;; source before the user has built their artifacts. The graph's CLI-level
;; inputs must remain distinct from the current document's manifest settings.
(defenum CompilerCheckSourceProject
  (File)
  (Package
    String
    compiler_load.CompilerPkgDeps
    pkg_profile.PackageProfile
    CompilerCheckPackageConfig
    cli_option.CompilerInvocationPaths
    (__tl_dyn-array compiler_load.CompilerPackageManifestInput)))

(defenum CompilerCheckProjectScope
  (FileScope)
  (PackageScope compiler_load.CompilerCommandSession))

(define (compiler-check-source-project-begin!
  [project : (& CompilerCheckSourceProject)]
  [cfgs : sym_i64_env.SymI64Env]) : CompilerCheckProjectScope
  (match project
    [(File) FileScope]
    [(Package _ _ profile config paths manifests)
      (let
        [previous : compiler_load.CompilerCommandSession
          (compiler_load.compiler-command-session-enter-with-manifests
            paths
            (compiler_load.compiler-load-clone-manifest-inputs manifests))]
        [state : compiler_load.CompilerLoadSessionState
          (compiler_load.compiler-load-serial-test-session-state)]
        (compiler_load.compiler-load-session-set-package-profile!
          (compiler_load.compiler-load-serial-test-session-state)
          (pkg_profile.clone-package-profile profile))
        (compiler_load.compiler-load-session-state-set-package-graph-inputs!
          (& state)
          (compiler-check-target-from-cfgs cfgs)
          (cfg_core.compiler-cfg-snapshot-to-env (& config.graph.cfgs))
          (& config.graph.roots)
          config.graph.disable-debug)
        (compiler_load.compiler-load-session-state-set-dependency-tlci-force-source!
          state
          true)
        (PackageScope previous))]))

(define (compiler-check-source-project-finish!
  [scope : CompilerCheckProjectScope]) : unit
  (match scope
    [(FileScope) unit]
    [(PackageScope previous)
      (compiler_load.compiler-command-session-finish previous 0)
      unit]))

(define (compiler-check-package-source-prepared
  [path : String]
  [entry : CompilerCheckEntry]
  [stdlib-roots : svec.Vec]
  [manifest-dir : String]
  [deps : compiler_load.CompilerPkgDeps]
  [cfgs : sym_i64_env.SymI64Env]
  [graph : (& CompilerCheckPackageGraph)]
  [job-state : tc.TcJobState]
  [error-limit : i64]
  [preparation : CompilerCheckPreparation])
  (:cold) : ResultCompilerCheck
  (begin
    (compiler-check-entry-reset-pools! (& entry))
    (tc.tc-job-state-reset-advisories! job-state)
    (cdiag.compiler-error-budget-begin!
      (tc.tc-job-state-error-budget job-state)
      error-limit)
    (cfg compile-profile (compiler-check-profile-start))
    (match (compiler-check-package-open-tli-and-deps!
      (& path)
      (compiler-check-target-from-cfgs cfgs)
      (& stdlib-roots)
      (& manifest-dir)
      (& deps)
      cfgs
      (cfg_core.compiler-cfg-snapshot-to-env (& graph.cfgs))
      (& graph.roots))
      [(Err diag)
        (compiler-check-package-finish-tli-and-deps!)
        (Err
          (cdiag.compiler-diagnostic-list-box-single diag)
          (compiler-check-advisories-for-job job-state))]
      [(Ok)
        (let
          [result : ResultCompilerCheck
            (match (compiler_load.compiler-load-package-core-macro-prelude-with-roots-cfg
              (sym_i64_env.sym-i64-empty)
              (& stdlib-roots)
              (& manifest-dir)
              (& deps)
              cfgs)
              [(Ok prelude-decls prelude-paths prelude-modules prelude-seen)
                (compiler-check-package-source-with-prelude-recovery
                  path
                  entry
                  prelude-decls
                  (ast.ast-decl-path-list-with-modules
                    prelude-paths
                    (& prelude-modules))
                  prelude-seen
                  stdlib-roots
                  manifest-dir
                  deps
                  cfgs
                  job-state
                  error-limit
                  preparation)]
              [(Err diag)
                (begin
                  (cfg compile-profile (compiler-check-profile-finish "load"))
                  (Err
                    (compiler-check-load-diagnostics diag)
                    (compiler-check-advisories-for-job job-state)))])]
          (compiler-check-package-finish-tli-and-deps!)
          result)])))

(define (compiler-check-package-source-with-roots-and-cfg
  [path : String]
  [source : String]
  [stdlib-roots : svec.Vec]
  [manifest-dir : String]
  [deps : compiler_load.CompilerPkgDeps]
  [config : (& CompilerCheckPackageConfig)])
  (:cold) : ResultCompilerCheck
  (compiler-check-package-source-prepared
    path
    (CompilerCheckEntry.Text source)
    stdlib-roots
    manifest-dir
    deps
    (cfg_core.compiler-cfg-snapshot-to-env (& config.cfgs))
    (& config.graph)
    (tc.tc-serial-job-state)
    (compiler-check-error-limit (tc.tc-serial-job-state))
    CompilerCheckPreparation.Unchanged))

(define (compiler-check-package-begin! [job-state : tc.TcJobState])
  (:cold) : unit
  (begin
    (compiler-check-reset-pools!)
    (tc.tc-job-state-reset-advisories! job-state)
    (cdiag.compiler-error-budget-begin!
      (tc.tc-job-state-error-budget job-state)
      (compiler-check-error-limit job-state))
    (cfg compile-profile (compiler-check-profile-start))))

(define (compiler-check-package-loaded
  [path : String]
  [loaded : compiler_load.ResultCompilerLoadWithPaths]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [job-state : tc.TcJobState])
  (:cold) : ResultCompilerCheckWithPaths
  (compiler-check-loaded-cache-with-paths
    path
    loaded
    (owned_view.compiler-owned-shared-view stdlib-roots)
    cfgs
    (compiler_typecheck_api.compiler-typecheck-prefix-cache-scope
      "typecheck-prefix-check"
      stdlib-roots
      cfgs)
    job-state))

(define (compiler-check-package-entry-file-with-roots-and-cfg
  [path : String]
  [stdlib-roots : svec.Vec]
  [manifest-dir : String]
  [deps : compiler_load.CompilerPkgDeps]
  [emit-entry : bool]
  [cfgs : sym_i64_env.SymI64Env]
  [graph-cfgs : sym_i64_env.SymI64Env]
  [graph-roots : (& svec.Vec)]
  [job-state : tc.TcJobState])
  (:cold) : ResultCompilerCheckWithPaths
  (compiler-check-package-begin! job-state)
  (match (compiler-check-package-open-tli-and-deps!
    (& path)
    (compiler-check-target-from-cfgs cfgs)
    (& stdlib-roots)
    (& manifest-dir)
    (& deps)
    cfgs
    graph-cfgs
    graph-roots)
    [(Err diag)
      (compiler-check-package-finish-tli-and-deps!)
      (Err
        (cdiag.compiler-diagnostic-list-box-single diag)
        (compiler-check-advisories-for-job job-state))]
    [(Ok)
      (let
        [result : ResultCompilerCheckWithPaths
          (compiler-check-package-loaded
            (owned_view.compiler-owned-shared-view path)
            (events.compiler-phase
              "load"
              (& path)
              (compiler_load.compiler-load-package-file-with-runtime-cfg
                (& path)
                (& stdlib-roots)
                (& manifest-dir)
                (& deps)
                emit-entry
                cfgs))
            stdlib-roots
            cfgs
            job-state)]
        (compiler-check-package-finish-tli-and-deps!)
        result)]))

(define (compiler-check-source [path : String] [source : String])
  (:cold) : ResultCompilerCheck
  (compiler-check-source-with-roots-and-cfg
    path
    source
    (svec.new)
    (compiler-check-language-cfgs)))

(define (compiler-check-observed-request
  [request : CompilerObservedCheckRequest])
  (:cold) : ResultCompilerCheck
  (let
    [job : tc.TcJobState request.job-state]
    [observing : CompilerCheckObserving
      (compiler-check-observe-begin! job request.observation)]
    ;; A parsed entry's cfgs already carry the caller's parse state.
    [parse-cfgs : sym_i64_env.SymI64Env
      (match (& request.input)
        [(or (PreparedSource _ (Parsed _) _)
             (PreparedPackageSource _ (Parsed _) _ _ _ _))
          request.cfgs]
        [_ (compiler-check-observe-cfgs (& observing) request.cfgs)])]
    [result : ResultCompilerCheck
      (match request.input
        [(Source path source)
          (compiler-check-source-with-roots-and-cfg-and-job-state
            path
            source
            request.stdlib-roots
            parse-cfgs
            job)]
        [(PreparedSource path entry prepare)
          (compiler-check-source-prepared
            path
            entry
            request.stdlib-roots
            parse-cfgs
            job
            (compiler-check-error-limit job)
            prepare)]
        [(PreparedPackageSource path entry manifest-dir deps graph prepare)
          (compiler-check-package-source-prepared
            path
            entry
            request.stdlib-roots
            manifest-dir
            deps
            parse-cfgs
            (& graph)
            job
            (compiler-check-error-limit job)
            prepare)]
        [(File path)
          (compiler-check-source-with-roots-and-cfg-and-job-state
            (owned_view.compiler-owned-shared-view path)
            (compiler_load.compiler-load-session-read-source-text path)
            request.stdlib-roots
            parse-cfgs
            job)]
        [(PackageEntry path manifest-dir deps emit-entry)
          (match (compiler-check-package-entry-file-with-roots-and-cfg
            path
            (svec.clone-vec (& request.stdlib-roots))
            manifest-dir
            deps
            emit-entry
            parse-cfgs
            parse-cfgs
            (& request.stdlib-roots)
            job)
            [(Ok summary _ advisories) (Ok summary advisories)]
            [(Err diagnostics advisories) (Err diagnostics advisories)])])]
    (compiler-check-observe-finish! observing)
    result))

(define (compiler-check-source-prepared
  [path : String]
  [entry : CompilerCheckEntry]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [job-state : tc.TcJobState]
  [error-limit : i64]
  [preparation : CompilerCheckPreparation])
  (:cold) : ResultCompilerCheck
  (begin
    (compiler-check-entry-reset-pools! (& entry))
    (tc.tc-job-state-reset-advisories! job-state)
    (cdiag.compiler-error-budget-begin!
      (tc.tc-job-state-error-budget job-state)
      error-limit)
    (cfg compile-profile (compiler-check-profile-start))
    (match (tli_cli.tli-open-catalog-for-session!
      (& (compiler_load.compiler-load-serial-test-session-state))
      (& path)
      (compiler-check-target-from-cfgs cfgs)
      (& stdlib-roots)
      cfgs
      1
      false)
      [(Err tli-msg)
        (Err
          (cdiag.compiler-diagnostic-list-box-single
            (box (cdiag.compiler-diagnostic-at-start path tli-msg)))
          (compiler-check-advisories-for-job job-state))]
      [(Ok)
        (let
          [result : ResultCompilerCheck
            (match (compiler_load.compiler-load-core-macro-prelude-with-roots-cfg
              (sym_i64_env.sym-i64-empty)
              (& stdlib-roots)
              cfgs)
              [(Ok prelude-decls prelude-paths prelude-modules prelude-seen)
                (compiler-check-source-with-prelude-recovery
                  path
                  entry
                  prelude-decls
                  (ast.ast-decl-path-list-with-modules
                    prelude-paths
                    (& prelude-modules))
                  prelude-seen
                  (owned_view.compiler-owned-shared-view stdlib-roots)
                  cfgs
                  (compiler_typecheck_api.compiler-typecheck-prefix-cache-scope
                    "typecheck-prefix-check"
                    stdlib-roots
                    cfgs)
                  job-state
                  error-limit
                  preparation)]
              [(Err diag)
                (begin
                  (cfg compile-profile (compiler-check-profile-finish "load"))
                  (Err
                    (compiler-check-load-diagnostics diag)
                    (compiler-check-advisories-for-job job-state)))])]
          (compiler_load.compiler-load-tli-release!)
          result)])))

(define (compiler-check-source-with-roots-and-cfg-and-job-state
  [path : String]
  [source : String]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [job-state : tc.TcJobState])
  (:cold) : ResultCompilerCheck
  (compiler-check-source-prepared
    path
    (CompilerCheckEntry.Text source)
    stdlib-roots
    cfgs
    job-state
    (compiler-check-error-limit job-state)
    CompilerCheckPreparation.Unchanged))

(define (compiler-check-source-in-project
  [path : String]
  [source : String]
  [roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& CompilerCheckSourceProject)]
  [job : tc.TcJobState]) : ResultCompilerCheck
  (match project
    [(File)
      (compiler-check-source-prepared
        path
        (CompilerCheckEntry.Text source)
        roots
        cfgs
        job
        parser.parse-recovery-unlimited
        CompilerCheckPreparation.Unchanged)]
    [(Package manifest-dir deps _ config _ _)
      (let
        [scope : CompilerCheckProjectScope
          (compiler-check-source-project-begin! project cfgs)]
        [result : ResultCompilerCheck
          (compiler-check-package-source-prepared
            path
            (CompilerCheckEntry.Text source)
            roots
            (string.copy manifest-dir)
            (compiler_load.clone-compiler-pkg-deps deps)
            (cfg_core.compiler-cfg-snapshot-to-env (& config.cfgs))
            (& config.graph)
            job
            parser.parse-recovery-unlimited
            CompilerCheckPreparation.Unchanged)]
        (compiler-check-source-project-finish! scope)
        result)]))

(define (compiler-check-source-with-roots-and-cfg
  [path : String]
  [source : String]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env])
  (:cold) : ResultCompilerCheck
  (compiler-check-source-with-roots-and-cfg-and-job-state
    path
    source
    stdlib-roots
    cfgs
    (tc.tc-serial-job-state)))

;; An overlay may only replace sources outside every stdlib root.
(define (compiler-check-overlay-editable
  [overlay : (& overlay source_overlay.CompilerSourceOverlay)]
  [stdlib-roots : (& stdlib-roots svec.Vec)])
  (:cold) : source_overlay.CompilerSourceOverlayStatus
  (let
    [count : i64 (svec.len stdlib-roots)]
    [index : i64 0]
    [rejected : bool false]
    [status : source_overlay.CompilerSourceOverlayStatus (Ok)]
    (while (and (not rejected) (< index count))
      (let
        [root : String (svec.get stdlib-roots index "")]
        (match (source_overlay.compiler-source-overlay-check-not-under
          overlay
          (& root))
          [(Err failure)
            (set! status (Err failure))
            (set! rejected true)]
          [(Ok) unit])
        (+= index 1)))
    status))

;; The ledger's verdict on a finished overlay check: a recording failure, or,
;; when the check `passed`, an admitted entry it never read and whose candidate
;; it therefore did not check. A failing check keeps its diagnostics however
;; many entries it stopped short of.
(define (compiler-check-overlay-ledger-status
  [overlay : (& overlay source_overlay.CompilerSourceOverlay)]
  [ledger : (& ledger source_overlay.CompilerSourceLedger)]
  [passed : bool])
  (:cold) : source_overlay.CompilerSourceOverlayStatus
  (if (source_overlay.compiler-source-ledger-failed? ledger)
    (Err (source_overlay.compiler-source-ledger-failure ledger))
    (let
      [unread : svec.Vec
        (source_overlay.compiler-source-overlay-unread overlay ledger)]
      [first : String (svec.get (& unread) 0 "")]
      (if (or (not passed) (= (svec.len (& unread)) 0))
        (Ok)
        (Err
          (source_overlay.compiler-source-overlay-error
            source_overlay.compiler-source-overlay-error-unread
            (& first)
            "the check never read an admitted overlay source"))))))

;; Check `path` with `overlay` answering its admitted sources. The root and
;; every import are resolved exactly as in `compiler-check-file-with-roots-and-cfg`;
;; only the bytes of an admitted resolved source differ. The overlay is
;; installed on the serial session for the duration of the check.
(define (compiler-check-file-with-overlay
  [path : String]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [overlay : source_overlay.CompilerSourceOverlay])
  (:cold) : ResultCompilerCheckOverlay
  (match (compiler-check-overlay-editable (& overlay) (& stdlib-roots))
    [(Err failure) (Rejected failure)]
    [(Ok)
      (let
        [state : compiler_load.CompilerLoadSessionState
          (compiler_load.compiler-load-serial-test-session-state)]
        [_install : unit
          (compiler_load.compiler-load-session-state-source-provider-install!
            (&mut state)
            (owned_view.compiler-owned-shared-view overlay))]
        [source : String
          (compiler_load.compiler-load-session-read-source-text (& path))]
        [check : ResultCompilerCheck
          (compiler-check-source-with-roots-and-cfg
            path
            source
            stdlib-roots
            cfgs)]
        [ledger : source_overlay.CompilerSourceLedger
          (compiler_load.compiler-load-session-state-source-provider-finish!
            (&mut state))]
        (match (compiler-check-overlay-ledger-status
          (& overlay)
          (& ledger)
          (match (& check)
            [(Ok _ _) true]
            [(Err _ _) false]))
          [(Err failure) (Rejected failure)]
          [(Ok) (Checked (CompilerCheckOverlayResult check ledger))]))]))

;; The package-entry form of `compiler-check-file-with-overlay`.
(define (compiler-check-package-entry-file-with-overlay
  [path : String]
  [stdlib-roots : svec.Vec]
  [manifest-dir : String]
  [deps : compiler_load.CompilerPkgDeps]
  [emit-entry : bool]
  [cfgs : sym_i64_env.SymI64Env]
  [overlay : source_overlay.CompilerSourceOverlay])
  (:cold) : ResultCompilerCheckOverlayPackage
  (match (compiler-check-overlay-editable (& overlay) (& stdlib-roots))
    [(Err failure) (Rejected failure)]
    [(Ok)
      (let
        [state : compiler_load.CompilerLoadSessionState
          (compiler_load.compiler-load-serial-test-session-state)]
        [_install : unit
          (compiler_load.compiler-load-session-state-source-provider-install!
            (&mut state)
            (owned_view.compiler-owned-shared-view overlay))]
        [check : ResultCompilerCheckWithPaths
          (compiler-check-package-entry-file-with-roots-and-cfg
            path
            (svec.clone-vec (& stdlib-roots))
            manifest-dir
            deps
            emit-entry
            cfgs
            cfgs
            (& stdlib-roots)
            (tc.tc-serial-job-state))]
        [ledger : source_overlay.CompilerSourceLedger
          (compiler_load.compiler-load-session-state-source-provider-finish!
            (&mut state))]
        (match (compiler-check-overlay-ledger-status
          (& overlay)
          (& ledger)
          (match (& check)
            [(Ok _ _ _) true]
            [(Err _ _) false]))
          [(Err failure) (Rejected failure)]
          [(Ok) (Checked (CompilerCheckOverlayPackageResult check ledger))]))]))