;; Phase-local configuration operands for canonical incremental identities.
;; Callers supply the derived controls at their owning phase boundary. Other
;; inputs (source, compiler, selected artifacts, dependency results) are query
;; children; machine-local bindings and origins never enter this module.
;; In particular, resolved stdlib bindings back typed discovery observations;
;; sysroot, selected TLI and package/tool contents are typed dependencies.
;; Jobs, cache controls, lock/update policy, working/staging/output paths and
;; presentation preferences are invocation controls owned outside the query.
(import build_run_core as build_run)
(import compile_cli_core as compile_cli)
(import compiler_cfg_core as cfg_core)
(import compiler_driver_core as driver)
(import compiler_incremental_binary as binary)
(import compiler_incremental_identity as identity)
(import compiler_load as load)
(import compiler_opt_level as opt)
(import compiler_target_cfg_core as target_cfg)
(import compiler_tli_compact_ir as compact_ir)
(import sym_i64_env)
(import cli_option_core as cli)
(import tlci_core as tlci)
(import stdlib.byte_buf_core)
(import stdlib.byte_le)
(import stdlib.hashmap)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.string)
(import stdlib.vector)
(import (hashmap.hashmap String i64) as cfg_map)
(import (vector.vector String) as svec)
(import (sort.vec String) as cfg_sort)

(defenum CompilerIncrementalEntry
  (NoEntry)
  (FreestandingEntry)
  (CrtEntry))

(defstruct CompilerIncrementalRuntimeMode
  (entry CompilerIncrementalEntry)
  (pic? bool))

;; The path owner expresses its resolved rule in logical paths. An absolute
;; prefix that cannot be bound to a logical root is ineligible.
(defenum CompilerIncrementalDebugPaths
  (Unmapped)
  (Remapped String String)
  (UnresolvedRemap))

(defenum CompilerIncrementalConfigContext
  (Discovery)
  (Frontend cfg_core.CompilerCfgSnapshot)
  (Catalog target_cfg.CompilerTargetCfg bool)
  (Transformer target_cfg.CompilerTargetCfg bool CompilerIncrementalDebugPaths)
  (RuntimeLower CompilerIncrementalRuntimeMode bool)
  (RuntimeOptimize)
  (RuntimeBackend
    CompilerIncrementalRuntimeMode
    bool
    bool
    CompilerIncrementalDebugPaths))

(define (compiler-incremental-runtime-backend-context
  [config : (& load.ResolvedCompilerConfig)]
  [mode : CompilerIncrementalRuntimeMode]
  [shared-object-code-model? : bool]
  [cfgs : sym_i64_env.SymI64Env]
  [paths : CompilerIncrementalDebugPaths]) : CompilerIncrementalConfigContext
  (let
    [emit-entry : bool
      (match (& mode.entry)
        [(NoEntry) false]
        [_ true])]
    [crt-entry : bool
      (match (& mode.entry)
        [(CrtEntry) true]
        [_ false])]
    [level : i64 config.values.opt-level]
    [closed-image? : bool
      (driver.compiler-driver-closed-executable-image?
        (build_run.source-tool-backend-target
          (target_cfg.clone-compiler-target-cfg (& config.values.target)))
        level
        cfgs
        emit-entry)]
    (RuntimeBackend
      mode
      shared-object-code-model?
      (driver.compiler-driver-machine-outlining?
        closed-image?
        level
        emit-entry
        crt-entry
        config.values.debug)
      paths)))

(defenum CompilerIncrementalConfigIneligible
  (MissingPhaseInputs)
  (MissingConfigurationProjection)
  (MissingSemanticInputs)
  (DifferentReuseKey)
  (InvalidReuseKey)
  (InvalidEffectiveConfiguration)
  (UnresolvedDebugPaths)
  (ProjectionLimit)
  (NativeLinkProjection)
  (LintToolProjection)
  (TestToolProjection)
  (DocToolProjection)
  (VerifyIrRequired)
  (PassTraceRequired)
  (AllocationProfileRequired)
  (PrefixCacheStatsRequired))

(defenum ResultCompilerIncrementalConfigInput
  (Ok identity.CompilerIncrementalInput)
  (Err CompilerIncrementalConfigIneligible))

;; These effects have distinct owners. No compiler projection can stand in
;; for a tool plan or the native-link manifest/profile identity.
(defenum CompilerIncrementalExternalEffect
  (NativeLink)
  (ConfiguredLint)
  (TestPlan)
  (DocRendering))

(define (compiler-incremental-external-projection
  [effect : CompilerIncrementalExternalEffect]) : ResultCompilerIncrementalConfigInput
  (Err
    (match effect
      [(NativeLink) (NativeLinkProjection)]
      [(ConfiguredLint) (LintToolProjection)]
      [(TestPlan) (TestToolProjection)]
      [(DocRendering) (DocToolProjection)])))

(defstruct CompilerIncrementalObservations
  (verify-ir? bool)
  (trace-passes? bool)
  (profile-allocations? bool)
  (prefix-cache-stats? bool))

(define (compiler-incremental-compile-observations
  [request : (& compile_cli.CompileCliRequest)]) : CompilerIncrementalObservations
  (CompilerIncrementalObservations
    request.verify-ir
    request.trace-passes
    request.allocation-profile
    request.prefix-cache-stats))

(defenum CompilerIncrementalObservationAdmission
  (Available)
  (Recompute CompilerIncrementalConfigIneligible))

;; A capability means the admitted payload can reproduce the requested
;; observation. The caller recomputes on the first missing capability.
(define (compiler-incremental-observation-admission
  [required : (& CompilerIncrementalObservations)]
  [available : (& CompilerIncrementalObservations)]) : CompilerIncrementalObservationAdmission
  (cond
    [(and required.verify-ir? (not available.verify-ir?))
      (Recompute (VerifyIrRequired))]
    [(and required.trace-passes? (not available.trace-passes?))
      (Recompute (PassTraceRequired))]
    [(and required.profile-allocations? (not available.profile-allocations?))
      (Recompute (AllocationProfileRequired))]
    [(and required.prefix-cache-stats? (not available.prefix-cache-stats?))
      (Recompute (PrefixCacheStatsRequired))]
    [else (Available)]))

(define (config-push-flag!
  [out : (&mut byte_buf_core.ByteBufBuilder)]
  [flag : bool]) : unit
  (binary.compiler-incremental-binary-push-u8!
    out
    (if flag
      1
      0)))

(define (config-push-target!
  [out : (&mut byte_buf_core.ByteBufBuilder)]
  [target : (& target_cfg.CompilerTargetCfg)]) : unit
  (binary.compiler-incremental-binary-push-u8!
    out
    (match target
      [(Linux) 1]
      [(Windows) 2])))

(define (config-push-backend!
  [out : (&mut byte_buf_core.ByteBufBuilder)]
  [mode : (& cli.CliBackendMode)]) : unit
  (binary.compiler-incremental-binary-push-u8!
    out
    (match mode
      [(Scalar) 1]
      [(Sse2) 2]
      [(Avx2) 3]
      [(Avx512) 4])))

(define (config-push-runtime-mode!
  [out : (&mut byte_buf_core.ByteBufBuilder)]
  [mode : (& CompilerIncrementalRuntimeMode)]) : unit
  (binary.compiler-incremental-binary-push-u8!
    out
    (match mode.entry
      [(NoEntry) 1]
      [(FreestandingEntry) 2]
      [(CrtEntry) 3]))
  (config-push-flag! out mode.pic?))

;; Bound both the temporary sorted cfg table and the un-hashed material.
;; Logical path spellings may include parent-relative stdlib roots.
(define config-max-entries : i64
  1024)
(define config-max-text-bytes : i64
  1024)
(define config-max-material-bytes : i64
  65536)

(define (config-text-valid?
  [text : (& str)]
  [allow-empty? : bool]
  [limits : (& identity.CompilerIncrementalIdentityLimits)]) : bool
  (and
    (<= (string.string-length text) config-max-text-bytes)
    (identity.compiler-incremental-text-valid?
      text
      allow-empty?
      limits.max-string-bytes)))

(define (config-logical-path?
  [path : (& str)]
  [allow-empty? : bool]
  [limits : (& identity.CompilerIncrementalIdentityLimits)]) : bool
  (and
    (config-text-valid? path allow-empty? limits)
    (not (string.is-string-prefix-at path "/" 0))
    (not (string.contains path "\\"))
    (not (string.contains path ":"))))

(define (config-discovery!
  [out : (&mut byte_buf_core.ByteBufBuilder)]
  [roots : (& svec.Vec)]
  [limits : (& identity.CompilerIncrementalIdentityLimits)]) : bool
  (let
    [count : i64 (svec.len roots)]
    (when
      (or (> count config-max-entries) (> count limits.max-records))
      (return false))
    (byte_le.push-u32! out count)
    (for [index (iterator.range 0 count)]
      (let
        [root : String (svec.get roots index "")]
        (unless (config-logical-path? (& root) false limits) (return false))
        (binary.compiler-incremental-binary-push-string! out (& root))
        (when
          (> (byte_buf_core.byte-buf-builder-len out) config-max-material-bytes)
          (return false))))
    true))

(define (config-cfg-enabled-value?
  [bindings : (& cfg_map.Map)]
  [values : (& (__tl_dyn-array i64))]
  [name : (& str)]) : bool
  (match (cfg_map.get-borrowed bindings name)
    [(LookupFound index) (= (array-ref values index) 1)]
    [(LookupMissing) false]))

(define (config-has-target-cfgs?
  [bindings : (& cfg_map.Map)]
  [target : (& target_cfg.CompilerTargetCfg)]
  [values : (& (__tl_dyn-array i64))]) : bool
  (match target
    [(Linux)
      (let
        [names (target_cfg.compiler-target-linux-cfg-names)]
        (for [index (iterator.range 0 (array-length names))]
          (unless
            (config-cfg-enabled-value?
              bindings
              values
              (& (array-ref names index)))
            (return false)))
        true)]
    [(Windows)
      (let
        [names (target_cfg.compiler-target-windows-cfg-names)]
        (for [index (iterator.range 0 (array-length names))]
          (unless
            (config-cfg-enabled-value?
              bindings
              values
              (& (array-ref names index)))
            (return false)))
        true)]))

;; The snapshot walks the cfg environment from newest to oldest. Its first
;; binding for each name wins, including zero and the analysis union value.
(define (config-frontend!
  [out : (&mut byte_buf_core.ByteBufBuilder)]
  [config : (& load.ResolvedCompilerConfig)]
  [cfgs : (& cfg_core.CompilerCfgSnapshot)]
  [limits : (& identity.CompilerIncrementalIdentityLimits)]) : bool
  (when
    (or
      (< cfgs.len 0)
      (> cfgs.len config-max-entries)
      (> cfgs.len limits.max-records)
      (> cfgs.len (array-length cfgs.slots))
      (> cfgs.len (array-length cfgs.values))
      (> (svec.len (& config.values.cfgs)) config-max-entries))
    (return false))
  (let
    [bindings : cfg_map.Map (cfg_map.with-capacity cfgs.len)]
    [names : svec.Vec (svec.with-capacity cfgs.len)]
    [builtin-name : String (cfg_core.compiler-cfg-reborrow-bound-name)]
    [material-size : i64 4]
    (for [index (iterator.range 0 cfgs.len)]
      (let
        [_ : unit
          (unless
            (config-text-valid? (& (array-ref cfgs.slots index)) false limits)
            (return false))]
        [name : String (string.copy (& (array-ref cfgs.slots index)))]
        (unless
          (cfg_map.contains-borrowed? (& bindings) (& name))
          (cfg_map.insert-ref! (&mut bindings) (string.copy (& name)) index)
          ;; An ordinary explicit builtin binding is redundant, but
          ;; analysis union remains distinct from ordinary enablement.
          (unless
            (and
              (string.eq (& name) (& builtin-name))
              (!=
                (array-ref cfgs.values index)
                (cfg_core.compiler-cfg-union-value)))
            (+= material-size (+ 12 (string.string-length (& name))))
            (when (> material-size config-max-material-bytes) (return false))
            (svec.push-ref! (&mut names) name)))))
    (unless
      (and
        (config-has-target-cfgs?
          (& bindings)
          (& config.values.target)
          (& cfgs.values))
        (if config.values.debug
          (config-cfg-enabled-value?
            (& bindings)
            (& cfgs.values)
            "compiler-backtrace")
          (not (cfg_map.contains-borrowed? (& bindings) "compiler-backtrace"))))
      (return false))
    (for [index (iterator.range 0 (svec.len (& config.values.cfgs)))]
      (let
        [name : String (svec.get (& config.values.cfgs) index "")]
        (unless
          (or
            (string.eq (& name) "compiler-backtrace")
            (cfg_map.contains-borrowed? (& bindings) (& name)))
          (return false))))
    (cfg_sort.sort! (&mut names) sort.string-less?)
    (byte_le.push-u32! out (svec.len (& names)))
    (for [index (iterator.range 0 (svec.len (& names)))]
      (let
        [name : String (svec.get (& names) index "")]
        [binding : i64
          (match (cfg_map.get-borrowed (& bindings) (& name))
            [(LookupFound value) value]
            [(LookupMissing) (return false)])]
        (binary.compiler-incremental-binary-push-string! out (& name))
        (byte_le.push-u64! out (array-ref cfgs.values binding))))
    true))

(defenum CompilerIncrementalConfigWrite
  (Written)
  (Ineligible CompilerIncrementalConfigIneligible))

(define (config-write-debug-paths!
  [out : (&mut byte_buf_core.ByteBufBuilder)]
  [paths : (& CompilerIncrementalDebugPaths)]
  [limits : (& identity.CompilerIncrementalIdentityLimits)]) : CompilerIncrementalConfigWrite
  (match paths
    [(Unmapped)
      (config-push-flag! out false)
      (Written)]
    [(Remapped from to)
      (if (and
        (config-logical-path? from false limits)
        (config-logical-path? to true limits))
        (begin
          (config-push-flag! out true)
          (binary.compiler-incremental-binary-push-string! out from)
          (binary.compiler-incremental-binary-push-string! out to)
          (Written))
        (Ineligible (UnresolvedDebugPaths)))]
    [(UnresolvedRemap) (Ineligible (UnresolvedDebugPaths))]))

(define (config-backend!
  [out : (&mut byte_buf_core.ByteBufBuilder)]
  [values : (& load.ResolvedCompilerValues)]
  [mode : (& CompilerIncrementalRuntimeMode)]
  [shared-object-code-model? : bool]
  [machine-outlining? : bool]
  [paths : (& CompilerIncrementalDebugPaths)]
  [limits : (& identity.CompilerIncrementalIdentityLimits)]) : CompilerIncrementalConfigWrite
  (config-push-target! out (& values.target))
  (config-push-backend! out (& values.backend-mode))
  (config-push-runtime-mode! out mode)
  (config-push-flag! out (opt.opt-level-full? values.opt-level))
  (config-push-flag! out (opt.opt-level-size? values.opt-level))
  (config-push-flag! out values.debug)
  (config-push-flag! out shared-object-code-model?)
  (config-push-flag! out machine-outlining?)
  (config-write-debug-paths! out paths limits))

(define (config-write!
  [out : (&mut byte_buf_core.ByteBufBuilder)]
  [config : (& load.ResolvedCompilerConfig)]
  [kind : (& identity.CompilerIncrementalQueryKind)]
  [context : (& CompilerIncrementalConfigContext)]
  [limits : (& identity.CompilerIncrementalIdentityLimits)]) : CompilerIncrementalConfigWrite
  (match kind
    [(SourceDiscovery)
      (match context
        [(Discovery)
          (if (config-discovery! out (& config.values.stdlib-roots) limits)
            (Written)
            (Ineligible (InvalidEffectiveConfiguration)))]
        [_ (Ineligible (MissingPhaseInputs))])]
    [(or (Parse) (MacroExpansion) (Comptime) (Typecheck))
      (match context
        [(Frontend cfgs)
          (if (config-frontend! out config cfgs limits)
            (Written)
            (Ineligible (InvalidEffectiveConfiguration)))]
        [_ (Ineligible (MissingPhaseInputs))])]
    [(TlciCatalog)
      (match context
        [(Catalog host callables?)
          (config-push-target! out host)
          (byte_le.push-u32! out tlci.tlci-host-abi-version)
          (byte_le.push-u32! out tlci.tlci-callback-abi-version)
          ;; Empty catalogs have no SPMD selection. Scalar and SSE2 advertise
          ;; the same scalar callable ABI.
          (binary.compiler-incremental-binary-push-u8!
            out
            (if callables?
              (match config.values.backend-mode
                [(or (Scalar) (Sse2)) 1]
                [(Avx2) (return (Ineligible (InvalidEffectiveConfiguration)))]
                [(Avx512) 2])
              0))
          (Written)]
        [_ (Ineligible (MissingPhaseInputs))])]
    [(HostTransformer)
      (match context
        [(Transformer host lower-debug? paths)
          (config-push-target! out host)
          (byte_le.push-u32! out tlci.tlci-host-abi-version)
          (byte_le.push-u32! out tlci.tlci-callback-abi-version)
          ;; Native transformer emission uses a scalar, entry-less Opt 1
          ;; image. Lowering uses the restored host session's debug setting.
          ;; Located aborts may use a host path remap even without line tables.
          (config-push-backend! out (& (cli.Scalar)))
          (config-push-flag! out lower-debug?)
          (config-push-flag! out false)
          (config-push-runtime-mode!
            out
            (& (CompilerIncrementalRuntimeMode (NoEntry) false)))
          (binary.compiler-incremental-binary-push-u8! out 1)
          (config-write-debug-paths! out paths limits)]
        [_ (Ineligible (MissingPhaseInputs))])]
    [(Lower)
      (match context
        [(RuntimeLower mode has-hydrated-modules?)
          (config-push-target! out (& config.values.target))
          (config-push-backend! out (& config.values.backend-mode))
          (config-push-runtime-mode! out mode)
          (config-push-flag! out config.values.debug)
          (binary.compiler-incremental-binary-push-u8!
            out
            (compact_ir.tli-compact-ir-hydration-policy
              has-hydrated-modules?
              config.values.opt-level))
          (Written)]
        [_ (Ineligible (MissingPhaseInputs))])]
    [(or (Optimize) (IrSummary) (IrDump _))
      (match context
        [(RuntimeOptimize)
          (binary.compiler-incremental-binary-push-u8!
            out
            config.values.opt-level)
          (config-push-flag! out config.values.debug)
          (Written)]
        [_ (Ineligible (MissingPhaseInputs))])]
    [(or (Assembly) (Object))
      (match context
        [(RuntimeBackend
            mode
            shared-object-code-model?
            machine-outlining?
            paths)
          (config-backend!
            out
            (& config.values)
            mode
            shared-object-code-model?
            machine-outlining?
            paths
            limits)]
        [_ (Ineligible (MissingPhaseInputs))])]
    [(NativeLink) (Ineligible (NativeLinkProjection))]))

(define (compiler-incremental-config-input
  [config : (& load.ResolvedCompilerConfig)]
  [kind : (& identity.CompilerIncrementalQueryKind)]
  [context : (& CompilerIncrementalConfigContext)]
  [limits : (& identity.CompilerIncrementalIdentityLimits)]) : ResultCompilerIncrementalConfigInput
  (unless
    (identity.compiler-incremental-limits-valid? limits)
    (return (Err (ProjectionLimit))))
  (unless
    (and (>= config.values.opt-level 0) (<= config.values.opt-level 3))
    (return (Err (InvalidEffectiveConfiguration))))
  (let
    [out : byte_buf_core.ByteBufBuilder
      (byte_buf_core.byte-buf-builder-with-capacity 32)]
    (match (config-write! (&mut out) config kind context limits)
      [(Ineligible reason) (Err reason)]
      [(Written)
        (let
          [material : (__tl_dyn-array u8)
            (byte_buf_core.byte-buf-builder-finish-array (& out))]
          (match (identity.compiler-incremental-content-identity
            (identity.compiler-incremental-configuration-domain kind)
            (& material)
            limits)
            [(Ok child) (Ok (ConfigurationProjection child))]
            [(Err _) (Err (ProjectionLimit))]))])))

;; The phase input is the preceding semantic result, serialized as a
;; single named child. Additional imports and facts keep their own records.
(define (compiler-incremental-phase-child-name
  [kind : (& identity.CompilerIncrementalQueryKind)]) : String
  (match kind
    [(SourceDiscovery) ""]
    [(Parse) "discovery"]
    [(MacroExpansion) "parse"]
    [(Comptime) "macro-expansion"]
    [(Typecheck) "comptime"]
    [(TlciCatalog) "frontend"]
    [(HostTransformer) "transformer"]
    [(Lower) "frontend"]
    [(or (Optimize) (IrDump _)) "lower"]
    [(or (IrSummary) (Assembly) (Object)) "optimize"]
    [(NativeLink) ""]))

(define (config-reuse-input-admission
  [query : (& identity.CompilerIncrementalDecodedQuery)]) : CompilerIncrementalObservationAdmission
  (when
    (match (& query.kind)
      [(NativeLink) true]
      [_ false])
    (return (Recompute (NativeLinkProjection))))
  (let
    [phase-child : String
      (compiler-incremental-phase-child-name (& query.kind))]
    [projection? : bool false]
    [phase-child? : bool false]
    [source? : bool false]
    [logical-name? : bool false]
    (for [index (iterator.range 0 (array-length query.inputs))]
      (match (& (array-ref query.inputs index))
        [(ConfigurationProjection _) (set! projection? true)]
        [(SourceContent _ _) (set! source? true)]
        [(LogicalName _ _) (set! logical-name? true)]
        [(OrderedChild name ordinal child)
          (when
            (and
              (= ordinal 0)
              (string.eq name (& phase-child))
              (string.eq
                (& child.domain)
                (& identity.compiler-incremental-semantic-output-domain)))
            (set! phase-child? true))]
        [_ unit]))
    (cond
      [(not projection?) (Recompute (MissingConfigurationProjection))]
      [(not
          (if (string.eq (& phase-child) "")
            (and source? logical-name?)
            phase-child?))
        (Recompute (MissingSemanticInputs))]
      [else (Available)])))

;; Compiler consumers use this admission boundary after finding a candidate.
;; The generic transcript codec also serves structural graph and trace fixtures
;; and permits queries whose phase inputs have not yet been provided.
(define (compiler-incremental-reuse-admission
  [requested : (& identity.CompilerIncrementalIdentity)]
  [cached : (& identity.CompilerIncrementalIdentity)]
  [required : (& CompilerIncrementalObservations)]
  [available : (& CompilerIncrementalObservations)]
  [limits : (& identity.CompilerIncrementalIdentityLimits)]) : CompilerIncrementalObservationAdmission
  (match (identity.compiler-incremental-identity-compare
    requested
    cached
    limits)
    [(Miss _) (Recompute (DifferentReuseKey))]
    [(Corrupt _) (Recompute (InvalidReuseKey))]
    [(Hit)
      (match (identity.compiler-incremental-decode-identity-metadata
        requested
        limits)
        [(Err _) (Recompute (InvalidReuseKey))]
        [(Ok query)
          (match (config-reuse-input-admission (& query))
            [(Recompute reason) (Recompute reason)]
            [(Available)
              (compiler-incremental-observation-admission required available)])])]))