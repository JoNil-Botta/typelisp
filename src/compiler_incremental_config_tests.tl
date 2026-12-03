(import cli_option_core as cli)
(import compile_cli_core as compile_cli)
(import sym_i64_env)
(import compiler_ast_types as ast)
(import test_cli_core as test_cli)
(import compiler_cfg_core as cfg_core)
(import compiler_incremental_config as projection)
(import compiler_incremental_identity as identity)
(import compiler_intern as ci)
(import compiler_load as load)
(import compiler_target_cfg_core as target_cfg)
(import stdlib.crypto_sha256 as sha256)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.vector)
(import user_config_core as user_config)
(import (vector.vector String) as svec)

(define (config-require [ok? : bool] [message : String]) : unit
  (unless ok? (io.panic message)))

(define (config-options) : cli.CliCompileOptions
  (let
    [options : cli.CliCompileOptions (cli.cli-compile-options)]
    (set! options.target Linux)
    (set! options.has-target true)
    (set! options.opt-level 0)
    (set! options.backend-mode Sse2)
    (set! options.has-backend-mode true)
    options))

(define (config-cfg-env [config : (& load.ResolvedCompilerConfig)]) : sym_i64_env.SymI64Env
  (load.compiler-pkg-graph-cfgs
    (target_cfg.clone-compiler-target-cfg (& config.values.target))
    (& config.values.cfgs)
    config.values.debug))

(define (config-effective-cfgs [config : (& load.ResolvedCompilerConfig)]) : cfg_core.CompilerCfgSnapshot
  (cfg_core.compiler-cfg-snapshot-from-env (config-cfg-env config)))

(define (config-backend-context
  [config : (& load.ResolvedCompilerConfig)]
  [mode : projection.CompilerIncrementalRuntimeMode]
  [shared-object? : bool]
  [paths : projection.CompilerIncrementalDebugPaths]) : projection.CompilerIncrementalConfigContext
  (projection.compiler-incremental-runtime-backend-context
    config
    mode
    shared-object?
    (config-cfg-env config)
    paths))

(define (config-mode) : projection.CompilerIncrementalRuntimeMode
  (projection.CompilerIncrementalRuntimeMode (FreestandingEntry) false))

(define (config-context
  [kind : (& identity.CompilerIncrementalQueryKind)]
  [config : (& load.ResolvedCompilerConfig)]) : projection.CompilerIncrementalConfigContext
  (match kind
    [(SourceDiscovery) (Discovery)]
    [(or (Parse) (Typecheck) (MacroExpansion) (Comptime))
      (Frontend (config-effective-cfgs config))]
    [(TlciCatalog) (Catalog Linux true)]
    [(HostTransformer) (Transformer Linux false (Unmapped))]
    [(Lower) (RuntimeLower (config-mode) true)]
    [(or (Optimize) (IrSummary) (IrDump _)) (RuntimeOptimize)]
    [(or (Assembly) (Object))
      (config-backend-context config (config-mode) false (Unmapped))]
    [(NativeLink) (Discovery)]))

(define (config-fixture-child [domain : String] [length : i64]) : identity.CompilerIncrementalChildIdentity
  (identity.CompilerIncrementalChildIdentity
    domain
    1
    length
    (sha256.Sha256Digest (make-array u8 32))))

;; The owning phase supplies a typed child alongside its config. Keep that
;; child fixed across mutations, so a change measures this query alone.
(define (config-query
  [kind : identity.CompilerIncrementalQueryKind]
  [input : identity.CompilerIncrementalInput]) : identity.CompilerIncrementalIdentity
  (let
    [inputs (__tl_make-array identity.CompilerIncrementalInput 2)]
    (set!
      (array-ref inputs 0)
      (identity.OrderedChild
        "phase-input"
        0
        (config-fixture-child "typelisp.phase-input" 5)))
    (set! (array-ref inputs 1) input)
    (config-query-from-inputs kind inputs)))

(define (config-query-from-inputs
  [kind : identity.CompilerIncrementalQueryKind]
  [inputs : (__tl_dyn-array identity.CompilerIncrementalInput)]) : identity.CompilerIncrementalIdentity
  (match (identity.compiler-incremental-identity-encode
    (identity.CompilerIncrementalQuery
      kind
      (Available (config-fixture-child "typelisp.compiler-build" 4))
      inputs)
    (& (identity.compiler-incremental-identity-default-limits)))
    [(Ok encoded) encoded]
    [(Err error) (io.panic error.message)]))

(define (config-encode-with
  [kind : identity.CompilerIncrementalQueryKind]
  [config : (& load.ResolvedCompilerConfig)]
  [context : (& projection.CompilerIncrementalConfigContext)]) : identity.CompilerIncrementalIdentity
  (let
    [input (config-projection (& kind) config context)]
    (config-query kind input)))

(define (config-projection
  [kind : (& identity.CompilerIncrementalQueryKind)]
  [config : (& load.ResolvedCompilerConfig)]
  [context : (& projection.CompilerIncrementalConfigContext)]) : identity.CompilerIncrementalInput
  (match (projection.compiler-incremental-config-input
    config
    kind
    context
    (& (identity.compiler-incremental-identity-default-limits)))
    [(Ok input) input]
    [(Err _) (io.panic "fixture projection was ineligible")]))

(define (config-encode
  [kind : identity.CompilerIncrementalQueryKind]
  [config : (& load.ResolvedCompilerConfig)]) : identity.CompilerIncrementalIdentity
  (let
    [context : projection.CompilerIncrementalConfigContext
      (config-context (& kind) config)]
    (config-encode-with kind config (& context))))

(define (config-query-kind [index : i64]) : identity.CompilerIncrementalQueryKind
  (match index
    [0 (SourceDiscovery)]
    [1 (Parse)]
    [2 (MacroExpansion)]
    [3 (Comptime)]
    [4 (Typecheck)]
    [5 (TlciCatalog)]
    [6 (HostTransformer)]
    [7 (Lower)]
    [8 (Optimize)]
    [9 (Assembly)]
    [10 (Object)]
    [11 (IrSummary)]
    [_ (IrDump "after-sccp")]))

(define (config-field-effect?
  [effects : (& load.ResolvedCompilerEffects)]
  [kind : (& identity.CompilerIncrementalQueryKind)]) : bool
  (match kind
    [(SourceDiscovery) effects.discovery]
    [(or (Parse) (MacroExpansion) (Comptime) (Typecheck)) effects.frontend]
    [(TlciCatalog) effects.tlci-catalog]
    [(HostTransformer) false]
    [(Lower) effects.runtime-lower]
    [(or (Optimize) (IrSummary) (IrDump _)) effects.runtime-optimize]
    [(or (Assembly) (Object)) effects.runtime-codegen]
    [(NativeLink) false]))

(define (config-change-field!
  [field : load.ResolvedCompilerField]
  [config : (&mut load.ResolvedCompilerConfig)]) : unit
  (match field
    [(Target) (set! config.values.target Windows)]
    [(BackendMode) (set! config.values.backend-mode Avx512)]
    [(OptLevel) (set! config.values.opt-level 1)]
    [(StdlibRoots)
      (svec.push-ref! (&mut config.values.stdlib-roots) "another-stdlib")]
    [(Cfg) (svec.push-ref! (&mut config.values.cfgs) "closed-executable-image")]
    [(Debug) (set! config.values.debug true)]
    [(Profile) (set! config.values.profile Release)]))

(define (config-assert-query-difference
  [left : (& identity.CompilerIncrementalIdentity)]
  [right : (& identity.CompilerIncrementalIdentity)]
  [different? : bool]
  [label : (& str)]) : unit
  (match (identity.compiler-incremental-identity-compare
    left
    right
    (& (identity.compiler-incremental-identity-default-limits)))
    [(Hit) (config-require (not different?) (string.copy label))]
    [(Miss miss)
      (config-require
        (and
          different?
          (= miss.category identity.compiler-incremental-miss-input-value)
          (string.eq (& miss.path) "inputs.configuration"))
        (string.copy label))]
    [(Corrupt error) (io.panic error.message)]))

(test
  incremental-resolved-config-mutation-matrix
  (let
    [fields : (Array load.ResolvedCompilerField 7)
      (array Target BackendMode OptLevel StdlibRoots Debug Profile Cfg)]
    [options : cli.CliCompileOptions (config-options)]
    [_ : unit (set! options.opt-level 2)]
    [base : load.ResolvedCompilerConfig
      (load.compiler-resolve-source-config (& options))]
    (config-require
      (and
        (= (array-length fields) (load.resolved-compiler-field-count))
        (=
          (array-length fields)
          (comptime (enum-variant-count (type load.ResolvedCompilerField)))))
      "add a mutation for each resolved field")
    (config-require
      (= (comptime (struct-field-count (type load.ResolvedCompilerConfig))) 3)
      "classify changes to the resolved envelope as values, bindings or origins")
    (for [index (iterator.range 0 (array-length fields))]
      (let
        [row (array-ref fields index)]
        [effects : load.ResolvedCompilerEffects
          (load.resolved-compiler-field-effects row)]
        [mutated : load.ResolvedCompilerConfig
          (load.compiler-resolve-source-config (& options))]
        (config-change-field! row (&mut mutated))
        (for [query-index (iterator.range 0 13)]
          (let
            [expected?
              (config-field-effect?
                (& effects)
                (& (config-query-kind query-index)))]
            (config-assert-query-difference
              (& (config-encode (config-query-kind query-index) (& base)))
              (& (config-encode (config-query-kind query-index) (& mutated)))
              expected?
              (& effects.name))))))))

(test
  incremental-config-phase-boundaries
  (let
    [options : cli.CliCompileOptions (config-options)]
    [base : load.ResolvedCompilerConfig
      (load.compiler-resolve-source-config (& options))]
    [changed : load.ResolvedCompilerConfig
      (load.compiler-resolve-source-config (& options))]
    (set! changed.values.opt-level 1)
    (for [index (iterator.range 0 13)]
      (config-assert-query-difference
        (& (config-encode (config-query-kind index) (& base)))
        (& (config-encode (config-query-kind index) (& changed)))
        (or (= index 7) (= index 8) (>= index 11))
        "opt 0 to opt 1 changes imported startup planning and optimization"))
    (set! changed.values.backend-mode Scalar)
    (config-assert-query-difference
      (& (config-encode (TlciCatalog) (& base)))
      (& (config-encode (TlciCatalog) (& changed)))
      false
      "SSE2 and scalar advertise the same catalog records")
    (set! changed.values.backend-mode Avx512)
    (config-assert-query-difference
      (&
        (config-encode-with
          (TlciCatalog)
          (& base)
          (& (projection.Catalog Linux false))))
      (&
        (config-encode-with
          (TlciCatalog)
          (& changed)
          (& (projection.Catalog Linux false))))
      false
      "metadata without SPMD records is backend independent")
    (for [index (iterator.range 5 7)]
      (let
        [windows-context : projection.CompilerIncrementalConfigContext
          (if (= index 5)
            (Catalog Windows true)
            (Transformer Windows false (Unmapped)))]
        (config-assert-query-difference
          (& (config-encode (config-query-kind index) (& base)))
          (&
            (config-encode-with
              (config-query-kind index)
              (& base)
              (& windows-context)))
          true
          "build-host ABI affects the host query")))
    (config-assert-query-difference
      (& (config-encode (HostTransformer) (& base)))
      (&
        (config-encode-with
          (HostTransformer)
          (& base)
          (& (projection.Transformer Linux true (Unmapped)))))
      true
      "the host lowering debug setting belongs to the host independently")
    (set! options.paths.debug-path-remap "/workspace=src")
    (let
      [remapped : load.ResolvedCompilerConfig
        (load.compiler-resolve-source-config (& options))]
      (for [index (iterator.range 0 13)]
        (let
          [backend? : bool (or (= index 9) (= index 10))]
          [context : projection.CompilerIncrementalConfigContext
            (if backend?
              (config-backend-context
                (& remapped)
                (config-mode)
                false
                (Remapped "." "src"))
              (config-context (& (config-query-kind index)) (& remapped)))]
          (config-assert-query-difference
            (& (config-encode (config-query-kind index) (& base)))
            (&
              (config-encode-with
                (config-query-kind index)
                (& remapped)
                (& context)))
            backend?
            "logical path remapping changes only emission identities"))))
    (config-assert-query-difference
      (& (config-encode (Lower) (& base)))
      (&
        (config-encode-with
          (Lower)
          (& base)
          (&
            (projection.RuntimeLower
              (projection.CompilerIncrementalRuntimeMode (NoEntry) true)
              true))))
      true
      "entry and PIC are lowering inputs")))

(test
  incremental-config-equivalent-resolutions
  (let
    [a : cli.CliCompileOptions (config-options)]
    [b : cli.CliCompileOptions (config-options)]
    [settings : load.CompilerPkgSettings (load.compiler-pkg-settings-empty)]
    (set! a.paths.cwd "/workspace-one/project")
    (set! b.paths.cwd "Q:\\workspace-two\\project\\child")
    (set! a.has-opt-level false)
    (set! b.has-opt-level true)
    (set! b.has-profile true)
    (set! b.paths.temp-root "Q:\\temporary")
    (set! b.paths.lazy-imports (not a.paths.lazy-imports))
    (svec.push-ref! (&mut a.stdlib-roots) "/workspace-one/project/lib")
    (svec.push-ref! (&mut b.stdlib-roots) "Q:\\workspace-two\\project\\lib")
    (svec.push-ref! (&mut a.cfgs) "first")
    (svec.push-ref! (&mut a.cfgs) "second")
    (svec.push-ref! (&mut b.cfgs) "second")
    (svec.push-ref! (&mut b.cfgs) "linux")
    (svec.push-ref! (&mut b.cfgs) "compiler-backtrace")
    (svec.push-ref! (&mut b.cfgs) "first")
    (svec.push-ref! (&mut b.cfgs) "second")
    (let
      [left : load.ResolvedCompilerConfig
        (load.compiler-pkg-resolve-root-config (& settings) "." (& a))]
      [right : load.ResolvedCompilerConfig
        (load.compiler-pkg-resolve-root-config (& settings) ".." (& b))]
      (for [index (iterator.range 0 13)]
        (config-assert-query-difference
          (& (config-encode (config-query-kind index) (& left)))
          (& (config-encode (config-query-kind index) (& right)))
          false
          "equivalent values survive reordered cfgs, different origins and relocated roots")))))

(test
  incremental-config-cfg-shadowing
  (let
    [options : cli.CliCompileOptions (config-options)]
    [config : load.ResolvedCompilerConfig
      (load.compiler-resolve-source-config (& options))]
    [base
      (load.compiler-pkg-graph-cfgs
        Linux
        (& config.values.cfgs)
        config.values.debug)]
    [first (cfg_core.compiler-cfg-bind base "feature" 2)]
    [second (cfg_core.compiler-cfg-bind first "feature" 0)]
    [equivalent (cfg_core.compiler-cfg-bind base "feature" 0)]
    [a : projection.CompilerIncrementalConfigContext
      (Frontend (cfg_core.compiler-cfg-snapshot-from-env first))]
    [b : projection.CompilerIncrementalConfigContext
      (Frontend (cfg_core.compiler-cfg-snapshot-from-env second))]
    [c : projection.CompilerIncrementalConfigContext
      (Frontend (cfg_core.compiler-cfg-snapshot-from-env equivalent))]
    (config-assert-query-difference
      (& (config-encode-with (Typecheck) (& config) (& a)))
      (& (config-encode-with (Typecheck) (& config) (& b)))
      true
      "effective cfg values are material")
    (config-assert-query-difference
      (& (config-encode-with (Typecheck) (& config) (& b)))
      (& (config-encode-with (Typecheck) (& config) (& c)))
      false
      "a shadowed cfg binding contributes no identity material")))

(define (config-request-inequality
  [left : (& identity.CompilerIncrementalIdentity)]
  [right : (& identity.CompilerIncrementalIdentity)]) : bool
  (match (identity.compiler-incremental-identity-compare
    left
    right
    (& (identity.compiler-incremental-identity-default-limits)))
    [(Miss miss)
      (= miss.category identity.compiler-incremental-miss-query-kind)]
    [_ false]))

(test
  incremental-config-distinct-query-requests
  (let
    [options : cli.CliCompileOptions (config-options)]
    [config : load.ResolvedCompilerConfig
      (load.compiler-resolve-source-config (& options))]
    (config-require
      (config-request-inequality
        (& (config-encode (IrSummary) (& config)))
        (& (config-encode (Assembly) (& config))))
      "IR summary and assembly are distinct requests")
    (config-require
      (config-request-inequality
        (& (config-encode (IrDump "after-sccp") (& config)))
        (& (config-encode (IrDump "after-dce") (& config))))
      "named pass dumps are distinct requests")))

(test
  incremental-config-ineligible-inputs
  (let
    [options : cli.CliCompileOptions (config-options)]
    [config : load.ResolvedCompilerConfig
      (load.compiler-resolve-source-config (& options))]
    [limits : identity.CompilerIncrementalIdentityLimits
      (identity.compiler-incremental-identity-default-limits)]
    (config-require
      (match (projection.compiler-incremental-config-input
        (& config)
        (& (Typecheck))
        (& (projection.Discovery))
        (& limits))
        [(Err (MissingPhaseInputs)) true]
        [_ false])
      "a cfg-pruned query needs its own derived values")
    (config-require
      (match (projection.compiler-incremental-config-input
        (& config)
        (& (Typecheck))
        (&
          (projection.Frontend
            (cfg_core.CompilerCfgSnapshot
              (__tl_make-array String 0)
              (__tl_make-array i64 0)
              0)))
        (& limits))
        [(Err (InvalidEffectiveConfiguration)) true]
        [_ false])
      "a missing target cfg preset is ineligible")
    (set! config.values.debug true)
    (config-require
      (match (projection.compiler-incremental-config-input
        (& config)
        (& (Assembly))
        (&
          (config-backend-context
            (& config)
            (config-mode)
            false
            (Remapped "/private/checkout" "src")))
        (& limits))
        [(Err (UnresolvedDebugPaths)) true]
        [_ false])
      "machine-local remap prefixes need a logical binding")
    (config-require
      (match (projection.compiler-incremental-config-input
        (& config)
        (& (identity.NativeLink))
        (& (projection.Discovery))
        (& limits))
        [(Err (NativeLinkProjection)) true]
        [_ false])
      "native link uses its separately owned typed child")
    (config-require
      (match (projection.compiler-incremental-external-projection (TestPlan))
        [(Err (TestToolProjection)) true]
        [_ false])
      "test plan projection is ineligible")
    (config-require
      (match (projection.compiler-incremental-external-projection
        (DocRendering))
        [(Err (DocToolProjection)) true]
        [_ false])
      "doc rendering projection is ineligible")
    (config-require
      (match (projection.compiler-incremental-external-projection
        (ConfiguredLint))
        [(Err (LintToolProjection)) true]
        [_ false])
      "lint projection is ineligible")))

(define (config-reject-projection? [domain : String] [schema : i64]) : bool
  (let
    [inputs (__tl_make-array identity.CompilerIncrementalInput 1)]
    (set!
      (array-ref inputs 0)
      (ConfigurationProjection
        (identity.CompilerIncrementalContentIdentity
          domain
          schema
          1
          (sha256.Sha256Digest (make-array u8 32)))))
    (match (identity.compiler-incremental-identity-encode
      (identity.CompilerIncrementalQuery
        (Lower)
        (Available (config-fixture-child "typelisp.compiler-build" 4))
        inputs)
      (& (identity.compiler-incremental-identity-default-limits)))
      [(Err error) (= error.code identity.compiler-incremental-error-value)]
      [(Ok _) false])))

(test
  incremental-config-query-codec-rejects-mismatched-family-and-schema
  (config-require
    (config-reject-projection? "typelisp.config.frontend" 1)
    "lower rejects a frontend-only projection")
  (config-require
    (config-reject-projection? "typelisp.config.lower" 2)
    "unknown projection schema fails closed")
  (let
    [external : identity.CompilerIncrementalIdentity
      (config-query
        (NativeLink)
        (ImportedArtifact
          "example"
          "lib/example.a"
          "native-link-manifest"
          (config-fixture-child "typelisp.native-link" 4)))]
    (config-require
      (match (identity.compiler-incremental-identity-compare
        (& external)
        (& external)
        (& (identity.compiler-incremental-identity-default-limits)))
        [(Hit) true]
        [_ false])
      "link query accepts an externally owned typed child")))

;; Selection flags and replay seeds stay in the test invocation. Only the
;; effective compiler cfgs travel through the ordinary resolved config.
(define (config-from-test [invocation : (& test_cli.TestInvocation)]) : load.ResolvedCompilerConfig
  (let
    [options : cli.CliCompileOptions (config-options)]
    (set! options.cfgs (svec.clone-vec (& invocation.compiler.cfgs)))
    (load.compiler-resolve-source-config (& options))))

(test
  incremental-config-test-plan-independence
  (let
    [invocation : test_cli.TestInvocation (test_cli.tltest-invocation)]
    [metadata : ast.AstTestMetadata
      (ast.ast-test-metadata-new (Some "fixture") true 0 "")]
    [base : load.ResolvedCompilerConfig (config-from-test (& invocation))]
    (set! invocation.tool.name-filter-set true)
    (set! invocation.tool.name-filter "feature")
    (config-require
      (test_cli.tltest-test-name-selected? "test-feature" (& invocation))
      "filter admits substrings")
    (set! invocation.tool.name-filter-set false)
    (set! invocation.tool.name-exact-set true)
    (set! invocation.tool.name-exact "feature")
    (config-require
      (not (test_cli.tltest-test-name-selected? "test-feature" (& invocation)))
      "exact selector requires equality")
    (config-require
      (match (test_cli.tltest-test-selection (& metadata) (& invocation))
        [(Ignored _) true]
        [_ false])
      "source metadata marks a test ignored")
    (set! invocation.tool.include-ignored true)
    (config-require
      (match (test_cli.tltest-test-selection (& metadata) (& invocation))
        [(SlowSkipped) true]
        [_ false])
      "ignored admission is separate from slow admission")
    (set! invocation.tool.include-slow true)
    (config-require
      (match (test_cli.tltest-test-selection (& metadata) (& invocation))
        [(Run) true]
        [_ false])
      "admission flags change the test plan")
    (set! invocation.tool.list-only true)
    (set! invocation.tool.shuffle true)
    (set! invocation.tool.seed-set true)
    (set! invocation.tool.seed (cast 42 : u64))
    (config-require
      (!=
        (test_cli.tltest-shuffle-initial-state invocation.tool.seed)
        (test_cli.tltest-shuffle-initial-state (cast 43 : u64)))
      "replay uses its explicit typed seed")
    (let
      [selected : load.ResolvedCompilerConfig (config-from-test (& invocation))]
      (for [index (iterator.range 0 13)]
        (config-assert-query-difference
          (& (config-encode (config-query-kind index) (& base)))
          (& (config-encode (config-query-kind index) (& selected)))
          false
          "test selection and seed are independent of compiler projections")))
    (set! invocation.tool.seed-set false)
    (config-require
      (and
        (test_cli.tltest-prepare-shuffle! (&mut invocation))
        invocation.tool.seed-set)
      "entropy is resolved by the test tool into an explicit replay seed")
    (config-assert-query-difference
      (& (config-encode (Typecheck) (& base)))
      (& (config-encode (Typecheck) (& (config-from-test (& invocation)))))
      false
      "an acquired seed stays in the test plan")
    (svec.push-ref! (&mut invocation.compiler.cfgs) "test-feature")
    (let
      [configured : load.ResolvedCompilerConfig
        (config-from-test (& invocation))]
      (svec.push-ref! (&mut invocation.compiler.cfgs) "test-feature")
      (config-assert-query-difference
        (& (config-encode (Typecheck) (& configured)))
        (& (config-encode (Typecheck) (& (config-from-test (& invocation)))))
        false
        "repeatable equivalent test cfgs canonicalize")
      (config-assert-query-difference
        (& (config-encode (Typecheck) (& base)))
        (& (config-encode (Typecheck) (& configured)))
        true
        "test cfg reaches the ordinary frontend projection"))))

(define (config-typecheck-fingerprint
  [config : (& load.ResolvedCompilerConfig)]
  [context : (& projection.CompilerIncrementalConfigContext)]) : (Array u8 32)
  (let
    [encoded : identity.CompilerIncrementalIdentity
      (config-encode-with (Typecheck) config context)]
    (sha256.digest-bytes (& encoded.fingerprint))))

(test
  incremental-config-fresh-owners
  (let
    [options : cli.CliCompileOptions (config-options)]
    [config : load.ResolvedCompilerConfig
      (load.compiler-resolve-source-config (& options))]
    (svec.push-ref! (&mut config.values.cfgs) "source-feature")
    (let
      [before : projection.CompilerIncrementalConfigContext
        (Frontend (config-effective-cfgs (& config)))]
      [first : (Array u8 32)
        (with-scratch (config-typecheck-fingerprint (& config) (& before)))]
      (ci.intern-reset!)
      (ci.intern "unrelated-name")
      (let
        [after : projection.CompilerIncrementalConfigContext
          (Frontend (config-effective-cfgs (& config)))]
        [second : (Array u8 32)
          (with-scratch (config-typecheck-fingerprint (& config) (& after)))]
        (config-require
          (sha256.digest-eq?
            (& (sha256.Sha256Digest first))
            (& (sha256.Sha256Digest second)))
          "effective cfg names survive a fresh arena and interner")))))

(test
  incremental-config-user-preferences
  (let
    [saved : user_config.UserConfig (user_config.user-config-values)]
    [before : load.ResolvedCompilerConfig
      (load.compiler-resolve-source-config (& (config-options)))]
    (user_config.user-config-install!
      (user_config.UserConfig 9 "always" "quiet" "/local/private/cache"))
    (let
      [after : load.ResolvedCompilerConfig
        (load.compiler-resolve-source-config (& (config-options)))]
      (config-require
        (and
          (= (user_config.user-config-jobs) 9)
          (user_config.user-config-colour?)
          (user_config.user-config-quiet?)
          (string.eq (user_config.user-config-cache-dir) "/local/private/cache"))
        "operational preferences changed")
      (user_config.user-config-install! saved)
      (for [index (iterator.range 0 13)]
        (config-assert-query-difference
          (& (config-encode (config-query-kind index) (& before)))
          (& (config-encode (config-query-kind index) (& after)))
          false
          "machine-local preferences leave reusable compiler identities unchanged")))))

(test
  incremental-config-imported-ir-hydration
  (let
    [config : load.ResolvedCompilerConfig
      (load.compiler-resolve-source-config (& (config-options)))]
    [no-imports : projection.CompilerIncrementalConfigContext
      (RuntimeLower (config-mode) false)]
    [selected-imports : projection.CompilerIncrementalConfigContext
      (RuntimeLower (config-mode) true)]
    [_ : unit (set! config.values.opt-level 1)]
    [o1 (config-encode-with (Lower) (& config) (& selected-imports))]
    [no-imports-o1 (config-encode-with (Lower) (& config) (& no-imports))]
    (set! config.values.opt-level 2)
    (let
      [o2 (config-encode-with (Lower) (& config) (& selected-imports))]
      (config-assert-query-difference
        (& o1)
        (& o2)
        true
        "O2 can add referenced imported HAS_IR bodies to Lower")
      (config-assert-query-difference
        (& no-imports-o1)
        (& (config-encode-with (Lower) (& config) (& no-imports)))
        false
        "without hydrated modules O1 and O2 lower with the same policy")
      (set! config.values.opt-level 3)
      (config-assert-query-difference
        (& o2)
        (& (config-encode-with (Lower) (& config) (& selected-imports)))
        false
        "O2 and Os use the same imported body hydration policy"))))

(test
  incremental-config-backend-code-model
  (let
    [config : load.ResolvedCompilerConfig
      (load.compiler-resolve-source-config (& (config-options)))]
    [normal
      (config-backend-context
        (& config)
        (projection.CompilerIncrementalRuntimeMode (NoEntry) false)
        false
        (Unmapped))]
    [shared
      (config-backend-context
        (& config)
        (projection.CompilerIncrementalRuntimeMode (NoEntry) false)
        true
        (Unmapped))]
    (for [index (iterator.range 9 11)]
      (config-assert-query-difference
        (& (config-encode-with (config-query-kind index) (& config) (& normal)))
        (& (config-encode-with (config-query-kind index) (& config) (& shared)))
        true
        "Linux no-entry emission changes with the shared-object relocation model"))))

(define (config-assert-outlining-effect
  [base : (& load.ResolvedCompilerConfig)]
  [enabled : (& load.ResolvedCompilerConfig)]
  [entry : projection.CompilerIncrementalEntry]
  [expected? : bool]) : unit
  (let
    [before
      (config-backend-context
        base
        (projection.CompilerIncrementalRuntimeMode entry false)
        false
        (Unmapped))]
    [after
      (config-backend-context
        enabled
        (projection.CompilerIncrementalRuntimeMode entry false)
        false
        (Unmapped))]
    (for [index (iterator.range 9 11)]
      (config-assert-query-difference
        (& (config-encode-with (config-query-kind index) base (& before)))
        (& (config-encode-with (config-query-kind index) enabled (& after)))
        expected?
        "closed-image CFG follows the resolved machine outlining flag"))))

(test
  incremental-config-machine-outlining
  (let
    [options (config-options)]
    [base (load.compiler-resolve-source-config (& options))]
    [enabled (load.compiler-resolve-source-config (& options))]
    (svec.push-ref! (&mut enabled.values.cfgs) "closed-executable-image")
    (set! base.values.opt-level 2)
    (set! enabled.values.opt-level 2)
    (config-assert-outlining-effect
      (& base)
      (& enabled)
      (FreestandingEntry)
      true)
    (config-assert-outlining-effect (& base) (& enabled) (NoEntry) false)
    (config-assert-outlining-effect (& base) (& enabled) (CrtEntry) false)
    (set! base.values.debug true)
    (set! enabled.values.debug true)
    (config-assert-outlining-effect
      (& base)
      (& enabled)
      (FreestandingEntry)
      false)
    (set! base.values.debug false)
    (set! enabled.values.debug false)
    (set! base.values.opt-level 1)
    (set! enabled.values.opt-level 1)
    (config-assert-outlining-effect
      (& base)
      (& enabled)
      (FreestandingEntry)
      false)
    (set! base.values.opt-level 3)
    (set! enabled.values.opt-level 3)
    (config-assert-outlining-effect
      (& base)
      (& enabled)
      (FreestandingEntry)
      true)
    (set! base.values.target Windows)
    (set! enabled.values.target Windows)
    (config-assert-outlining-effect
      (& base)
      (& enabled)
      (FreestandingEntry)
      true)
    (set! base.values.opt-level 1)
    (set! enabled.values.opt-level 1)
    (config-assert-outlining-effect
      (& base)
      (& enabled)
      (FreestandingEntry)
      false)
    (set! base.values.opt-level 2)
    (set! enabled.values.opt-level 2)
    (config-assert-outlining-effect
      (& base)
      (& enabled)
      (FreestandingEntry)
      true)))

(test
  incremental-config-builtin-cfg
  (let
    [options (config-options)]
    [base (load.compiler-resolve-source-config (& options))]
    [_ : unit (svec.push-ref! (&mut options.cfgs) "compiler-reborrow-bound")]
    [explicit (load.compiler-resolve-source-config (& options))]
    [union-env
      (cfg_core.compiler-cfg-bind
        (config-cfg-env (& explicit))
        "compiler-reborrow-bound"
        (cfg_core.compiler-cfg-union-value))]
    [union-context : projection.CompilerIncrementalConfigContext
      (Frontend (cfg_core.compiler-cfg-snapshot-from-env union-env))]
    [shadowed-context : projection.CompilerIncrementalConfigContext
      (Frontend
        (cfg_core.compiler-cfg-snapshot-from-env
          (cfg_core.compiler-cfg-bind union-env "compiler-reborrow-bound" 1)))]
    [implicit-key (config-encode (Typecheck) (& base))]
    (config-assert-query-difference
      (& implicit-key)
      (& (config-encode (Typecheck) (& explicit)))
      false
      "explicit builtin enablement equals the implicit default")
    (config-assert-query-difference
      (& implicit-key)
      (& (config-encode-with (Typecheck) (& explicit) (& union-context)))
      true
      "an effective builtin union binding changes analysis")
    (config-assert-query-difference
      (& implicit-key)
      (& (config-encode-with (Typecheck) (& explicit) (& shadowed-context)))
      false
      "a shadowed union binding does not affect the builtin")))

(define (config-expected-child-name [index : i64]) : String
  (match index
    [1 "discovery"]
    [2 "parse"]
    [3 "macro-expansion"]
    [4 "comptime"]
    [(or 5 7) "frontend"]
    [6 "transformer"]
    [(or 8 12) "lower"]
    [_ "optimize"]))

(define (config-reuse-key
  [index : i64]
  [config : (& load.ResolvedCompilerConfig)]
  [projection? : bool]
  [semantic? : bool]) : identity.CompilerIncrementalIdentity
  (let
    [kind (config-query-kind index)]
    [child-count : i64
      (if semantic?
        (if (= index 0)
          2
          1)
        0)]
    [inputs
      (__tl_make-array
        identity.CompilerIncrementalInput
        (+
          child-count
          (if projection?
            1
            0)))]
    (when
      semantic?
      (if (= index 0)
        (begin
          (set! (array-ref inputs 0) (LogicalName "example" ""))
          (set!
            (array-ref inputs 1)
            (SourceContent
              "example.tl"
              (identity.CompilerIncrementalContentIdentity
                "typelisp.source-content"
                1
                4
                (sha256.Sha256Digest (make-array u8 32))))))
        (set!
          (array-ref inputs 0)
          (OrderedChild
            (config-expected-child-name index)
            0
            (config-fixture-child "typelisp.semantic-output" 5)))))
    (when
      projection?
      (set!
        (array-ref inputs child-count)
        (config-projection (& kind) config (& (config-context (& kind) config)))))
    (config-query-from-inputs kind inputs)))

(define (config-admit
  [requested : (& identity.CompilerIncrementalIdentity)]
  [cached : (& identity.CompilerIncrementalIdentity)]
  [required : (& projection.CompilerIncrementalObservations)]
  [available : (& projection.CompilerIncrementalObservations)]) : projection.CompilerIncrementalObservationAdmission
  (projection.compiler-incremental-reuse-admission
    requested
    cached
    required
    available
    (& (identity.compiler-incremental-identity-default-limits))))

(test
  incremental-config-reuse-requires-family-inputs
  (let
    [config (load.compiler-resolve-source-config (& (config-options)))]
    [none (projection.CompilerIncrementalObservations false false false false)]
    [build-only (config-reuse-key 7 (& config) false false)]
    (config-require
      (match (config-admit (& build-only) (& build-only) (& none) (& none))
        [(Recompute (MissingConfigurationProjection)) true]
        [_ false])
      "a compiler-build-only Lower hit is ineligible")
    (for [index (iterator.range 0 13)]
      (let
        [complete (config-reuse-key index (& config) true true)]
        [no-projection (config-reuse-key index (& config) false true)]
        [no-child (config-reuse-key index (& config) true false)]
        [wrong-child (config-encode (config-query-kind index) (& config))]
        (config-require
          (match (config-admit (& complete) (& complete) (& none) (& none))
            [(Available) true]
            [_ false])
          "the family projection and its semantic input admit a hit")
        (config-require
          (match (config-admit
            (& no-projection)
            (& no-projection)
            (& none)
            (& none))
            [(Recompute (MissingConfigurationProjection)) true]
            [_ false])
          "every compiler family requires its own projection")
        (config-require
          (match (config-admit (& no-child) (& no-child) (& none) (& none))
            [(Recompute (MissingSemanticInputs)) true]
            [_ false])
          "every family including TLCI catalog requires its semantic input")
        (config-require
          (match (config-admit
            (& wrong-child)
            (& wrong-child)
            (& none)
            (& none))
            [(Recompute (MissingSemanticInputs)) true]
            [_ false])
          "an unrelated child cannot stand in for the required semantic input")))))

(define (config-parse-compile-request [batch? : bool] [flag : (& str)]) : compile_cli.CompileCliRequest
  (let
    [framed (svec.new)]
    [request : compile_cli.CompileCliRequest (compile_cli.compile-cli-request)]
    (svec.push-ref! (&mut framed) "typelisp")
    (svec.push-ref! (&mut framed) "compile")
    (if batch?
      (begin
        (svec.push-ref! (&mut framed) "--batch")
        (svec.push-ref! (&mut framed) "inputs.txt"))
      (svec.push-ref! (&mut framed) "example.tl"))
    (unless
      (string.eq flag "")
      (svec.push-ref! (&mut framed) (string.copy flag)))
    (let
      [args : cli.CliArgs (cli.cli-args "compile" "" 2 (svec.len (& framed)))]
      (set! args.framed framed)
      (match (compile_cli.compile-cli-dispatch args (&mut request))
        [(Run _) (config-require (not batch?) "expected single compile")]
        [(Batch _) (config-require batch? "expected batch compile")]
        [(Error message) (io.panic message)]
        [_ (io.panic "expected compile request")])
      request)))

(test
  incremental-config-observation-admission
  (let
    [config (load.compiler-resolve-source-config (& (config-options)))]
    [hit (config-reuse-key 9 (& config) true true)]
    [none (projection.CompilerIncrementalObservations false false false false)]
    [flags : (Array String 4)
      (array
        "--verify-ir"
        "--trace-passes"
        "--profile-allocations"
        "--prefix-cache-stats")]
    (for [route (iterator.range 0 2)]
      (let
        [batch? : bool (= route 1)]
        [baseline
          (projection.compiler-incremental-compile-observations
            (& (config-parse-compile-request batch? "")))]
        (config-require
          (match (config-admit (& hit) (& hit) (& baseline) (& none))
            [(Available) true]
            [_ false])
          "an ordinary compile admits an uninstrumented hit")
        (for [index (iterator.range 0 (array-length flags))]
          (unless
            (or (and batch? (= index 1)) (and (not batch?) (= index 3)))
            (let
              [required
                (projection.compiler-incremental-compile-observations
                  (&
                    (config-parse-compile-request
                      batch?
                      (& (array-ref flags index)))))]
              [payload
                (projection.CompilerIncrementalObservations
                  (= index 0)
                  (= index 1)
                  (= index 2)
                  (= index 3))]
              (config-require
                (match (config-admit (& hit) (& hit) (& required) (& none))
                  [(Recompute (VerifyIrRequired)) (= index 0)]
                  [(Recompute (PassTraceRequired)) (= index 1)]
                  [(Recompute (AllocationProfileRequired)) (= index 2)]
                  [(Recompute (PrefixCacheStatsRequired)) (= index 3)]
                  [_ false])
                "a parsed observation flag returns its exact missing-capability reason")
              (config-require
                (match (config-admit (& hit) (& hit) (& required) (& payload))
                  [(Available) true]
                  [_ false])
                "the same semantic hit can reproduce the requested observation"))))))))