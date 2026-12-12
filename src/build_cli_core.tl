(import cli_event_core as events)
(import native_tool_config_core as native_tools)
(import (vector.vector load.ResolvedCompilerOrigin core) as worker_origins)
(import package_lock_controls_core as lock_controls)
(import compiler_check_core)
(import check_cli_core)
(import lint_driver_core)
(import lint_config_core as lint_config)
(import lint_baseline_cli as lint_baseline)
(import lint_config_schema as lint_schema)
(import lint_core)
(import lint_policy_core as lint_policy)
(import (vector.vector lint_config.ConfigError core) as lint_config_errors)
(import package_profile_core as pkg_profile)
(import package_dep_core)
(import package_policy_core as pkg_policy)

;; build_cli_core.tl - Selfhost build command logic.
;;
;; Source-file builds assemble and link in-process through stdlib fs/process
;; helpers. Package builds are handled in-process by the selfhost compiler:
;; parse/discover `typelisp.pkg`, emit assembly for the manifest entry, and
;; produce the package artifact selected by manifest kind.
(import compiler_backend_program_facts as be_facts)
(import compiler_backend_state as be_state)
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import stdlib.fs)

;; lint-allow: unused-import -- used only by cfg-gated code.
(import stdlib.arena)
(import compiler_cfg_core as cfg_core)
(import stdlib.byte_buf)
(import stdlib.crypto_sha256 as sha256)
(import user_config_core as user_config)
(import stdlib.env)
(import stdlib.io)
(import stdlib.process)
(import stdlib.string)
(import stdlib.text_buf)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.hashmap)
(import stdlib.vector)
(import compiler_builtin_ids as cbi)
(import (hashmap.hashmap String i64) as build_string_i64_map)
(import (vector.vector String) as cli_svec)
(import cli_option_core as cli_option)
(import tli_cli_core as tli_cli)
(import compiler_target_cfg_core as target_cfg)
(import build_run_core)
(import compiler_archive as archive)
(import compiler_ast_types as ast)
(import compiler_load as load)
(import compiler_symbols as csym)
(import compiler_intern as ci)
(import compiler_ir_types as ir)
(import compiler_lower as lower)
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import compiler_opt_level as opt_level))
(import doc_test)
(import test_cli_core)
(import compiler_source_overlay as source_overlay)
(import package_source_core)
(import package_cache_core)
(import package_cache_transaction as cache_tx)
(import stdlib.fs_rooted as rooted)
(import package_cache_inventory as cache_inventory)
(import git_checkout_inventory_core as inventory_codec)
(import package_lock_core)
(import (vector.vector package_lock_core.PackageLockEntry core) as package_lock_entry_vec)
(import compiler_diagnostic)
(import compiler_parse_core)
(import compiler_driver_core)
(import native_link_manifest_profiles as native_profiles)
(import compiler_dependency_tlci)
(import tlci_core as tlci)
(import compiler_tlci_native_producer)
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import compiler_tli_types as tli))
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import compiler_tli_codec as tli_codec))
(import compiler_tli_extract as tli_extract)
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import compiler_typecheck_api as tc_api))
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import compiler_typecheck_core as tc_core))
(import sym_i64_env)

;; The package-build parser's result. `Source` only records that a source-file
;; argument was seen: `build` sends source files to `build-cli-config-from`,
;; and `run` rejects a source that follows run options.
(defenum BuildConfig
  (Source)
  (Package String bool cli_option.CliCompileOptions))

(defenum ResultBuildConfig
  (:must-use)
  (Ok BuildConfig)
  (Err String))

(defenum BuildCliConfig
  (Config
    String
    load.ResolvedCompilerConfig
    String
    bool
    build_run_core.SourceToolLinkInputs
    cli_option.CompilerInvocationPaths))

(defenum ResultBuildCliConfig
  (:must-use)
  (Ok BuildCliConfig)
  (Err String))

(defenum BuildPackageFailure
  (FetchedManifestFailure
    String
    (Box compiler_diagnostic.CompilerDiagnostic)
    String)
  (ManifestFailure (Box compiler_diagnostic.CompilerDiagnostic))
  (DependencyManifestFailure
    String
    (Box compiler_diagnostic.CompilerDiagnostic))
  (PackageFailure (Box compiler_diagnostic.CompilerDiagnostic))
  (OperationalFailure String))

(defenum ResultBuildPackageString
  (:must-use)
  (Ok String)
  (Err BuildPackageFailure))

(defenum ResultBuildPackageLockEntry
  (:must-use)
  (Ok package_lock_core.PackageLockEntry)
  (Err BuildPackageFailure))

(defenum ResultBuildManifest
  (:must-use)
  (Ok load.CompilerPkgManifest)
  (Err BuildPackageFailure))

(defstruct BuildPackageCompileContext
  (root-compiler bool)
  (error String))

(defenum BuildPackageSourceProvenance
  (Local)
  ;; Declared alias, locked physical checkout root, and its event redaction policy.
  (Fetched String String events.CacheRemote))

(defstruct BuildPackageGraphNode
  (manifest-path String)
  (manifest load.CompilerPkgManifest)
  (provenance BuildPackageSourceProvenance)
  ;; False for a node that only test-only aliases request. Such a node may be
  ;; built for the root's validation subphases but never enters production
  ;; catalogs or link inputs.
  (production bool))

;; How a graph node validates its test material (inline tests and doctests)
;; while `build` emits it.
(defenum BuildPackageValidation
  ;; The command root checks test material against its resolved
  ;; test-validation view and its identity under the graph guards.
  (ValidateRoot load.CompilerPkgDeps String)
  ;; An acquired library checks test material against its production view.
  ;; Its test-only declarations belong to its own validation as a command
  ;; root, so a library that declares any skips that check here.
  (ValidateAcquired))

(defstruct BuildPackageArtifactPaths
  (runtime String)
  ;; Empty for executable packages.
  (tli String)
  ;; Optional for library packages (emitted only when macros or SPMD callables exist).
  (tlci String))

(defstruct BuildPackageCommitFile
  (final-path String)
  (staged-path String)
  (backup-path String)
  (had-old bool))

(defstruct BuildPackageCommitPlan
  (files (__tl_dyn-array BuildPackageCommitFile))
  (len i64))

;; Rollback records every previous artifact it attempted to restore. Retained
;; entries are cleanup capabilities: their `.previous` path must remain owned
;; by the recovery stage until the user has restored it.
(defenum BuildPackageBackupRollback
  (Restored String String)
  (Retained String String String))

(defstruct BuildPackageRollbackDisposition
  (:must-use)
  (backups (__tl_dyn-array BuildPackageBackupRollback))
  (len i64)
  (errors String))

(defenum ResultBuildPackageCommit
  (:must-use)
  (Ok)
  (Err String BuildPackageRollbackDisposition))

(defstruct BuildPackageStagePaths
  (dir String)
  (asm String)
  (obj String)
  (artifact String)
  (fingerprint String)
  (tli String)
  (tlci String)
  ;; A library's lint stamp, or none for a runtime artifact.
  (lint String))

(defenum ResultBuildPackageStagePaths
  (:must-use)
  (Ok BuildPackageStagePaths)
  (Err String))

(defenum ResultBuildPackageFileDigest
  (:must-use)
  (Ok String)
  (Err String))

(defenum BuildPackageArtifactState
  (Clean)
  (Missing)
  (Stale String))

(defstruct BuildPackageGraphNodeVec
  (slots (__tl_dyn-array BuildPackageGraphNode))
  (len i64))

(defstruct BuildPackageGraph
  (order BuildPackageGraphNodeVec))

(defstruct BuildPackageGraphState
  (seen build_string_i64_map.Map)
  (order BuildPackageGraphNodeVec))

(defenum ResultBuildPackageGraph
  (:must-use)
  (Ok BuildPackageGraph)
  (Err BuildPackageFailure))

(defenum ResultBuildPackageGraphState
  (:must-use)
  (Ok BuildPackageGraphState)
  (Err BuildPackageFailure))

(defenum ResultBuildPackageGraphNode
  (:must-use)
  (Ok BuildPackageGraphNode)
  (Err BuildPackageFailure))

(defstruct BuildGitDependency
  (remote String)
  (pin-kind String)
  (pin-value String))

(defstruct BuildResolvedGitDependency
  (dep-root String)
  (lock-entry package_lock_core.PackageLockEntry))

(defenum ResultBuildGitDependency
  (:must-use)
  (Ok BuildGitDependency)
  (Err BuildPackageFailure))

(defenum ResultBuildResolvedGitDependency
  (:must-use)
  (Ok BuildResolvedGitDependency)
  (Err BuildPackageFailure))

(defenum ResultBuildString
  (:must-use)
  (Ok String)
  (Err String))

(defenum BuildMaybeLockEntry
  (No)
  (Some package_lock_core.PackageLockEntry))

(defstruct BuildPackageLockState
  (path String)
  (entries package_lock_entry_vec.Vec)
  (has-lock bool)
  (snapshot package_lock_core.PackageEditSnapshot))

(defenum ResultBuildPackageLockState
  (:must-use)
  (Ok BuildPackageLockState)
  (Err BuildPackageFailure))

(defstruct BuildResolvedPkgDep
  (dep load.CompilerPkgDep)
  (lock-entry BuildMaybeLockEntry))

(defenum ResultBuildResolvedPkgDep
  (:must-use)
  (Ok BuildResolvedPkgDep)
  (Err BuildPackageFailure))

(defstruct BuildResolvedPkgDeps
  (deps load.CompilerPkgDepList)
  (lock-entries package_lock_entry_vec.Vec)
  (has-remote bool))

(defenum ResultBuildResolvedPkgDeps
  (:must-use)
  (Ok BuildResolvedPkgDeps)
  (Err BuildPackageFailure))

(defstruct BuildPackageWorkerConfig
  (manifest-path String)
  (tools native_tools.SourceToolBindings)
  (inputs load.CompilerPackageManifestInputs)
  (resolved load.ResolvedCompilerConfig)
  (graph-options cli_option.CliCompileOptions)
  (manifest load.CompilerPkgManifest)
  (dependency-context package_dep_core.PackageDepContext)
  ;; The artifact package's resolved lint value: `--worker-lint` fields and
  ;; alternating `--worker-lint-rule` ids and levels, empty when it has none.
  (lint-fields cli_svec.Vec)
  (lint-rules cli_svec.Vec))

(defenum ResultBuildPackageWorkerConfig
  (:must-use)
  (Ok BuildPackageWorkerConfig)
  (Err String))

;; A package artifact's resolved compiler configuration and, when it publishes
;; one, its configured lint (#7430). Each artifact package uses its own
;; resolved lint configuration: the root's carries the root-only CLI controls,
;; a dependency's does not. The dependency builds `lint`, `check`, `test` and
;; `run` request publish none.
(defenum BuildPackageNodeConfig
  (Unlinted load.ResolvedCompilerConfig)
  (Linted lint_config.ResolvedLintConfig))

(defenum ResultBuildPackageNodeConfig
  (:must-use)
  (Ok BuildPackageNodeConfig)
  (Err String))

(defstruct BuildPackageNodeParts
  (resolved load.ResolvedCompilerConfig)
  (lint check_cli_core.SelfhostCheckLint))

;: Split `node` into the compiler configuration and the lint its check
;: publishes under the started baseline `run` (or 0).
(define (build-package-node-parts [node : BuildPackageNodeConfig] [run : i64])
  (:cold) : BuildPackageNodeParts
  (match node
    [(Unlinted resolved)
      (BuildPackageNodeParts resolved check_cli_core.SelfhostCheckLint.Disabled)]
    [(Linted config)
      (BuildPackageNodeParts
        config.compiler
        (check_cli_core.SelfhostCheckLint.Enabled config.policy run))]))

(define (build-package-node-compiler [node : (& BuildPackageNodeConfig)])
  (:cold) : (& load.ResolvedCompilerConfig)
  (match node
    [(Unlinted resolved) resolved]
    [(Linted config) (& config.compiler)]))

;: The lint configuration `typelisp lint` resolves for the package at
;: `manifest-path`, bound to the invocation directory and path remap.
(define (build-package-lint-config
  [manifest : (& load.CompilerPkgManifest)]
  [manifest-path : (& str)]
  [compiler : load.ResolvedCompilerConfig]
  [paths : (& cli_option.CompilerInvocationPaths)]
  [root : bool])
  (:cold) : BuildPackageNodeConfig
  (let
    [flags : lint_config.LintCompatibility (lint_config.lint-compatibility)]
    (Linted
      (lint_config.resolve-lint-config
        (& manifest.settings)
        compiler
        (string.copy (& manifest.name))
        (string.copy manifest-path)
        ""
        (& paths.cwd)
        (& paths.debug-path-remap)
        root
        (& flags)))))

(define (build-package-lint-level-name [level : (& lint_core.LintLevel)])
  (:cold) : String
  (match level
    [(Allow) "allow"]
    [(Warn) "warn"]
    [(Deny) "deny"]
    [(Forbid) "forbid"]))

;: A dependency artifact's configuration: its lint is its own package's,
;: without the root-only CLI controls, or none for `lint` and `check`. A
;: fetched checkout's baseline is read-only: `generate` reads the baseline it
;: holds as `check` does, or none when it holds none.
(define (build-package-dependency-node
  [artifact-lint : bool]
  [manifest : (& load.CompilerPkgManifest)]
  [manifest-path : (& str)]
  [compiler : load.ResolvedCompilerConfig]
  [options : (& cli_option.CliCompileOptions)]
  [provenance : (& BuildPackageSourceProvenance)])
  (:cold) : BuildPackageNodeConfig
  (unless artifact-lint (return (Unlinted compiler)))
  (match (build-package-lint-config
    manifest
    manifest-path
    compiler
    (& options.paths)
    false)
    [(Linted config)
      (let
        [out : lint_config.ResolvedLintConfig config]
        (match provenance
          [(Fetched _ _ _)
            (match out.baseline.mode
              [(Generate)
                (set!
                  out.baseline.mode
                  (if (build-package-file-regular? (& out.baseline.bound-path))
                    lint_schema.BaselineMode.Check
                    lint_schema.BaselineMode.Disabled))]
              [_ unit])]
          [(Local) unit])
        (Linted out))]
    [(Unlinted compiler) (Unlinted compiler)]))

;: The rule decisions of `config` that differ from the registry defaults.
(define (build-package-lint-configured-rules
  [config : (& lint_config.ResolvedLintConfig)])
  (:cold) : cli_svec.Vec
  (let
    [out : cli_svec.Vec (cli_svec.new)]
    (for [index (iterator.range 0 config.policy.decisions.len)]
      (match (array-ref config.policy.decisions.slots index).layer
        [(Builtin) unit]
        [_
          (cli_svec.push-ref!
            (&mut out)
            (string.copy
              (& (array-ref config.policy.decisions.slots index).rule-id)))
          (cli_svec.push-ref!
            (&mut out)
            (build-package-lint-level-name
              (& (array-ref config.policy.decisions.slots index).level)))]))
    out))

;: The lint inputs a library archive's stored warnings depend on: the rule
;: levels its check publishes under and its baseline's mode, path and bytes.
(define (build-package-lint-identity [node : (& BuildPackageNodeConfig)])
  (:cold) : String
  (match node
    [(Unlinted _) ""]
    [(Linted config)
      (let
        [rules : cli_svec.Vec (build-package-lint-configured-rules config)]
        [out : String "rules"]
        (for [index (iterator.range 0 (cli_svec.len (& rules)))]
          (set! out (str_cat.str-cat out " " (cli_svec.get (& rules) index ""))))
        (str_cat.str-cat
          out
          " baseline "
          (lint_schema.baseline-mode-name (& config.baseline.mode))
          " "
          (string.copy (& config.baseline.bound-path))
          " "
          (if (string.eq (& config.baseline.bound-path) "")
            ""
            (match (load.compiler-load-try-read-file-text
              (& config.baseline.bound-path))
              [(OkIoString text) (lint_baseline.source-stamp (& text))]
              [(ErrIoString _) "unreadable"]))))]))

;: The worker flags carrying `lint`, the artifact package's resolved value.
(define (build-package-worker-append-lint
  [args : process.ProcessStringList]
  [node : (& BuildPackageNodeConfig)])
  (:cold) : process.ProcessStringList
  (match node
    [(Unlinted _) args]
    [(Linted config)
      (let
        [out : process.ProcessStringList
          (build_run_core.source-tool-args-append args "--worker-lint")]
        [fields : cli_svec.Vec (cli_svec.new)]
        [rules : cli_svec.Vec (build-package-lint-configured-rules config)]
        (cli_svec.push-ref! (&mut fields) (string.copy (& config.package)))
        (cli_svec.push-ref! (&mut fields) (string.copy (& config.manifest)))
        (cli_svec.push-ref! (&mut fields) (string.copy (& config.remap.from)))
        (cli_svec.push-ref! (&mut fields) (string.copy (& config.remap.to)))
        (cli_svec.push-ref!
          (&mut fields)
          (lint_schema.baseline-mode-name (& config.baseline.mode)))
        (cli_svec.push-ref!
          (&mut fields)
          (string.copy (& config.baseline.logical)))
        (cli_svec.push-ref!
          (&mut fields)
          (string.copy (& config.baseline.bound-path)))
        (cli_svec.push-ref!
          (&mut fields)
          (string.copy (& config.baseline.remapped-path)))
        (for [index (iterator.range 0 (cli_svec.len (& fields)))]
          (set!
            out
            (build_run_core.source-tool-args-append
              out
              (& (cli_svec.get (& fields) index "")))))
        (for [index (iterator.range 0 (/ (cli_svec.len (& rules)) 2))]
          (set!
            out
            (build_run_core.source-tool-args-append out "--worker-lint-rule"))
          (set!
            out
            (build_run_core.source-tool-args-append
              out
              (& (cli_svec.get (& rules) (* index 2) ""))))
          (set!
            out
            (build_run_core.source-tool-args-append
              out
              (& (cli_svec.get (& rules) (+ (* index 2) 1) "")))))
        out)]))

(define (build-package-lint-worker-origin)
  (:cold) : lint_policy.LintPolicyOrigin
  (lint_policy.lint-policy-origin "worker" "artifact package lint"))

;: Rebuild the resolved lint value a package worker received: `fields` are
;: the `--worker-lint` values and `rules` alternate rule ids and levels.
(define (build-package-worker-node
  [compiler : load.ResolvedCompilerConfig]
  [fields : (& cli_svec.Vec)]
  [rules : (& cli_svec.Vec)])
  (:cold) : ResultBuildPackageNodeConfig
  (when (= (cli_svec.len fields) 0) (return (Ok (Unlinted compiler))))
  (let
    [count : i64 (/ (cli_svec.len rules) 2)]
    [assignments : lint_policy.LintPolicyAssignments
      (lint_policy.LintPolicyAssignments
        (__tl_make-array lint_policy.LintPolicyAssignment count)
        0)]
    [mode-name : String (cli_svec.get fields 4 "")]
    [mode : lint_schema.BaselineMode
      (cond
        [(string.eq (& mode-name) "disabled") lint_schema.BaselineMode.Disabled]
        [(string.eq (& mode-name) "check") lint_schema.BaselineMode.Check]
        [(string.eq (& mode-name) "ratchet") lint_schema.BaselineMode.Ratchet]
        [(string.eq (& mode-name) "generate") lint_schema.BaselineMode.Generate]
        [else (return (Err "build: invalid worker lint baseline mode"))])]
    (for [index (iterator.range 0 count)]
      (let
        [level-name : String (cli_svec.get rules (+ (* index 2) 1) "")]
        [level : lint_core.LintLevel
          (cond
            [(string.eq (& level-name) "allow") lint_core.LintLevel.Allow]
            [(string.eq (& level-name) "warn") lint_core.LintLevel.Warn]
            [(string.eq (& level-name) "deny") lint_core.LintLevel.Deny]
            [(string.eq (& level-name) "forbid") lint_core.LintLevel.Forbid]
            [else (return (Err "build: invalid worker lint level"))])]
        (set!
          (array-ref assignments.slots index)
          (lint_policy.LintPolicyAssignment
            (lint_policy.LintPolicySubject.Rule
              (cli_svec.get rules (* index 2) ""))
            level
            lint_policy.LintPolicyLayer.Project
            lint_policy.LintPolicyAssignmentMode.Exact
            true
            (build-package-lint-worker-origin)))
        (+= assignments.len 1)))
    (Ok
      (Linted
        (lint_config.ResolvedLintConfig
          compiler
          (cli_svec.get fields 0 "")
          (cli_svec.get fields 1 "")
          ""
          (ir.CompilerDebugPathRemap
            (cli_svec.get fields 2 "")
            (cli_svec.get fields 3 ""))
          (build-package-lint-worker-origin)
          (lint_policy.lint-policy-resolve
            (lint_policy.lint-policy-groups-empty)
            assignments)
          (lint_config.BaselineBinding
            mode
            (cli_svec.get fields 5 "")
            (cli_svec.get fields 6 "")
            (cli_svec.get fields 7 "")
            (build-package-lint-worker-origin)
            (build-package-lint-worker-origin))
          false
          (build-package-lint-worker-origin)
          (lint_config_errors.new))))))

(defstruct BuildPackageGraphWorker
  (:cleanup cleanup-build-package-graph-worker)
  (node BuildPackageGraphNode)
  (artifacts BuildPackageArtifactPaths)
  (child process.ProcessChild (:owned)))

(defenum ResultBuildPackageGraphWorker
  (:cleanup cleanup-result-build-package-graph-worker)
  (:must-use)
  (Ok BuildPackageGraphWorker (:owned))
  (Err BuildPackageFailure))

(defenum BuildPackageGraphWorkerList
  (:cleanup cleanup-build-package-graph-worker-list)
  (Empty)
  (More
    BuildPackageGraphWorker
    (:owned)
    (Box BuildPackageGraphWorkerList)
    (:cleanup cleanup-build-package-graph-worker-list-tail)))

(define (cleanup-build-package-graph-worker-list-tail
  [tail : (Box BuildPackageGraphWorkerList)])
  (:cold) : unit
  (cleanup-build-package-graph-worker-list (deref tail)))

(defstruct BuildPackageSchedulePass
  (:cleanup cleanup-build-package-schedule-pass)
  (scheduled build_string_i64_map.Map)
  (workers BuildPackageGraphWorkerList (:owned)))

(defenum ResultBuildPackageSchedulePass
  (:cleanup cleanup-result-build-package-schedule-pass)
  (:must-use)
  (Ok BuildPackageSchedulePass (:owned))
  (Err BuildPackageFailure))

(defenum ResultBuildPackageWait
  (:must-use)
  (Ok build_string_i64_map.Map)
  (Err i64))

(define build-package-commit-file-capacity : i64
  6)
(define build-status-ok : i64
  0)
(define build-status-already-exists : i64
  17)

(define (build-string-index-map-put
  [map : build_string_i64_map.Map]
  [key : String]
  [value : i64])
  (:cold) : build_string_i64_map.Map
  (let
    [out : build_string_i64_map.Map map]
    (build_string_i64_map.insert-ref! (&mut out) key value)
    out))

(define (build-string-index-map-put!
  [map : (&mut map build_string_i64_map.Map)]
  [key : String]
  [value : i64])
  (:cold) : unit
  (build_string_i64_map.insert-ref! map key value))

(define (build-invalid-manifest-message
  [diag : compiler_diagnostic.CompilerDiagnostic])
  (:cold) : String
  (str_cat.str-cat
    "invalid package manifest: "
    (load.compiler-load-render-manifest-diagnostic diag)))

(define (build-package-failure
  [kind : compiler_diagnostic.CompilerPackageKind]
  [path : String]
  [message : String])
  (:cold) : BuildPackageFailure
  (PackageFailure
    (box
      (compiler_diagnostic.compiler-diagnostic-package-at-start
        kind
        path
        message))))

(define (build-package-render-failure [failure : BuildPackageFailure])
  (:cold) : String
  (match failure
    [(FetchedManifestFailure alias diag source)
      (build_run_core.source-tool-dependency-error
        (& alias)
        (str_cat.str-cat
          "invalid package manifest: "
          (compiler_diagnostic.compiler-diagnostic-render-source
            (deref diag)
            source)))]
    [(ManifestFailure diag) (build-invalid-manifest-message (deref diag))]
    [(DependencyManifestFailure alias diag)
      (build_run_core.source-tool-dependency-error
        (& alias)
        (build-invalid-manifest-message (deref diag)))]
    [(PackageFailure diag)
      (compiler_diagnostic.compiler-diagnostic-render-tool-source
        (& (deref diag)))]
    [(OperationalFailure message) message]))

(define (build-package-print-failure [failure : BuildPackageFailure])
  (:cold) : unit
  (if (events.machine?)
    (match failure
      [(FetchedManifestFailure _ diag source)
        (compiler_diagnostic.compiler-diagnostic-emit-indexed!
          (& (deref diag))
          ""
          (& (compiler_diagnostic.compiler-diagnostic-source-index source)))]
      [(or (ManifestFailure diag) (DependencyManifestFailure _ diag)
           (PackageFailure diag))
        (compiler_driver_core.compiler-driver-emit-diagnostic! (& (deref diag)))]
      [(OperationalFailure message) (events.report-error message)])
    (io.print-error (build-package-render-failure failure))))

(define (build-backend-mode-name [mode : be_state.CompilerBackendMode])
  (:cold) : String
  (match mode
    [(Scalar) "scalar"]
    [(Sse2) "sse2"]
    [(Avx2) "avx2"]
    [(Avx512) "avx512"]))

(define (build-config-from [idx : i64] [count : i64])
  (:cold) : ResultBuildConfig
  (let
    [args : cli_option.CliArgs
      (cli_option.cli-args
        "build"
        (build_run_core.build-package-cli-options)
        idx
        count)]
    [has-source : bool false]
    [has-output : bool false]
    [manifest : String ""]
    [has-manifest : bool false]
    [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(tli_cli.tli-sysroot-option! (&mut options.paths.sysroot) (&mut args))
          unit]
        [(cli_option.cli-package-option! (&mut options) (&mut args)) unit]
        [(cli_option.cli-compile-option! (&mut options) (&mut args)) unit]
        [(string.eq args.name "-o")
          (if has-output
            (cli_option.cli-args-fail!
              (&mut args)
              "build: -o was provided more than once")
            (set! has-output true))]
        [(string.eq args.name "--manifest-path")
          (if has-manifest
            (cli_option.cli-args-fail!
              (&mut args)
              "build: --manifest-path was provided more than once")
            (begin
              (set! manifest (cli_option.cli-args-value (& args)))
              (set! has-manifest true)))]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg! (&mut args) "build: unknown flag ")]
        [has-source
          (cli_option.cli-args-fail!
            (&mut args)
            "build: accepts only one source file")]
        [else (set! has-source true)]))
    (compiler_driver_core.compiler-driver-use-error-limit!
      options.paths.max-errors)
    (cond
      [args.failed (Err args.error)]
      [(and has-source has-manifest)
        (Err "build: cannot combine a source file with --manifest-path")]
      [has-source (Ok (Source))]
      [has-output (Err "build: -o requires a source file argument")]
      [else (Ok (Package manifest has-manifest options))])))

(define (build-package-worker-link-add!
  [set : (&mut load.CompilerPkgLinkSet)]
  [args : (&mut cli_option.CliArgs)]
  [field : String]
  [value : String]) : unit
  (cond
    [(string.eq field "lib")
      (fs.string-vector-push! (&mut set.libraries) value)]
    [(string.eq field "search")
      (fs.string-vector-push! (&mut set.search-paths) value)]
    [(string.eq field "arg") (fs.string-vector-push! (&mut set.args) value)]
    [else (cli_option.cli-args-fail! args "build: invalid worker link field")]))

;; Parse the private `--package-worker` / `--package-doctest-worker` protocol.
(define (build-package-worker-origin
  [args : (& cli_option.CliArgs)]
  [index : i64]) : load.ResultResolvedCompilerOrigin
  (load.resolved-compiler-origin-from-reason
    (& (cli_option.cli-args-value-at args index))))

(define (build-package-worker-config-from [idx : i64] [count : i64])
  (:cold) : ResultBuildPackageWorkerConfig
  (let
    [args : cli_option.CliArgs
      (cli_option.cli-args
        "build"
        (str_cat.str-cat
          "--cfg <name> --stdlib-root <dir> --max-errors <n> --target <target> --opt-level <0|1|2|s> -Os
           --debug|-g|--backtrace --manifest-path <file> --backend-mode <mode>
            --locked --update-lock --resolved-dep <alias> <path> <context> <targets> --dependency-context <context>
            --package-metadata <name> <version> <kind> <entry> <digest>
            --package-link <scope> <field> <value> --worker-cache-remote <component> <public>
            --worker-tools <linker> <cc> <archiver> <cwd> <as-origin> <link-origin> <cc-origin> <ar-origin>
            --worker-tool-env <role> <name> <value> --worker-stdlib-env <root>
            --worker-invocation <cwd> <stdlib> <exe> <remap> <temp> <lazy> <unified> <image> <verify> <force-source> <temp-origin> <lazy-origin> <image-origin> <program-origin> <git> <embedded-source-manifest> <package-policy>
            --worker-source-inventory <root> <digest> --worker-lock-controls <fault> <pause> <has-release> <release> --worker-extra-tli <file> --worker-entry-boundary <dir> --worker-edit-input <manifest-size> <presence> <lock-size> --worker-manifest-input <path> <kind> <entry> <boundary> <size> --worker-config-origins <directory> <target> <backend> <opt> <debug> <profile> --worker-root-origin <origin> --worker-cfg-origin <origin> --worker-logical-root <root> --graph-cfg <name> --graph-stdlib-root <dir> --graph-debug --worker-sysroot-env <root> --worker-lint <package> <manifest> <remap-from> <remap-to> <mode> <logical> <bound> <remapped> --worker-lint-rule <rule> <level> "
          (cli_option.cli-package-options)
          (tli_cli.tli-sysroot-cli-options))
        idx
        count)]
    [manifest-path : String ""]
    [has-manifest : bool false]
    [graph-cfg-names : cli_svec.Vec (cli_svec.new)]
    [graph-roots : cli_svec.Vec (cli_svec.new)]
    [lint-fields : cli_svec.Vec (cli_svec.new)]
    [lint-rules : cli_svec.Vec (cli_svec.new)]
    [inputs : load.CompilerPackageManifestInputs
      (load.compiler-package-manifest-inputs-empty)]
    [extra-tli : cli_svec.Vec (cli_svec.new)]
    [origins : load.ResolvedCompilerOrigins
      (load.ResolvedCompilerOrigins
        ""
        Builtin
        Builtin
        Builtin
        (worker_origins.new)
        (worker_origins.new)
        Builtin
        Builtin)]
    [has-origins : bool false]
    [logical-roots : cli_svec.Vec (cli_svec.new)]
    [graph-debug : bool false]
    [resolved-deps : load.CompilerPkgDepList (load.compiler-pkg-dep-list-empty)]
    [dependency-context : package_dep_core.PackageDepContext
      (package_dep_core.PackageDepContext.NormalContext)]
    [manifest : load.CompilerPkgManifest
      (load.CompilerPkgManifest
        ""
        ""
        (CompilerPkgKindLib)
        ""
        (load.compiler-pkg-deps-empty)
        (load.compiler-pkg-link-empty)
        (load.compiler-pkg-settings-empty)
        ""
        ""
        ""
        (load.compiler-pkg-unread-lock))]
    [has-metadata : bool false]
    [has-tools : bool false]
    [has-invocation : bool false]
    [tools : native_tools.SourceToolBindings (native_tools.empty-bindings)]
    [sysroot : cli_option.TliSysrootOptions
      (cli_option.TliSysrootOptions "" false "" "" "" "")]
    [options : cli_option.CliCompileOptions
      (cli_option.cli-compile-options-with-paths
        (cli_option.CompilerInvocationPaths
          ""
          ""
          ""
          ""
          ""
          false
          ""
          true
          false
          (cli_option.TliSysrootOptions "" false "" "" "" "")
          (cli_svec.new)
          false
          (cli_svec.new)
          false
          false
          (cli_option.CompilerInvocationOrigins "" "" "" "")
          (package_cache_core.package-source-inputs-empty)
          (lock_controls.empty)
          (native_tools.empty)
          (pkg_policy.package-policy-default)
          compiler_diagnostic.compiler-error-budget-default))]
    (when
      (= count (+ idx 1))
      (build_run_core.source-tool-read-worker-header!
        (&mut args)
        (& (cli_option.cli-argv idx))))
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(tli_cli.tli-sysroot-option! (&mut sysroot) (&mut args)) unit]
        [(cli_option.cli-package-option! (&mut options) (&mut args)) unit]
        [(cli_option.cli-compile-option! (&mut options) (&mut args)) unit]
        [(build_run_core.source-tool-worker-manifest-input-option!
            (&mut inputs)
            (&mut args))
          unit]
        [(string.eq args.name "--worker-source-inventory")
          (match (package_cache_core.package-source-inputs-restore!
            (&mut options.paths.fetched-sources)
            (& (cli_option.cli-args-value-at (& args) 1))
            (& (cli_option.cli-args-value-at (& args) 2)))
            [(Ok _) unit]
            [(Err message) (cli_option.cli-args-fail! (&mut args) message)])]
        [(string.eq args.name "--worker-cache-remote")
          (let
            [component : String (cli_option.cli-args-value-at (& args) 1)]
            [public : String (cli_option.cli-args-value-at (& args) 2)]
            (events.set-cache-remote!
              (events.CacheRemote component (string.eq public "1"))))]
        [(string.eq args.name "--worker-lock-controls")
          (set!
            options.paths.lock-controls
            (lock_controls.PackageLockTestControls
              (cli_option.cli-args-value-at (& args) 1)
              (cli_option.cli-args-value-at (& args) 2)
              (if (string.eq (cli_option.cli-args-value-at (& args) 3) "1")
                (EnvSomeString (cli_option.cli-args-value-at (& args) 4))
                EnvNoString)))]
        [(string.eq args.name "--worker-extra-tli")
          (cli_svec.push-ref!
            (&mut extra-tli)
            (cli_option.cli-args-value (& args)))]
        [(string.eq args.name "--worker-config-origins")
          (set!
            origins.manifest-directory
            (cli_option.cli-args-value-at (& args) 1))
          (set! origins.target (try (build-package-worker-origin (& args) 2)))
          (set!
            origins.backend-mode
            (try (build-package-worker-origin (& args) 3)))
          (set!
            origins.opt-level
            (try (build-package-worker-origin (& args) 4)))
          (set! origins.debug (try (build-package-worker-origin (& args) 5)))
          (set! origins.profile (try (build-package-worker-origin (& args) 6)))
          (set! has-origins true)]
        [(string.eq args.name "--worker-root-origin")
          (worker_origins.push-ref!
            (&mut origins.stdlib-roots)
            (try (build-package-worker-origin (& args) 1)))]
        [(string.eq args.name "--worker-cfg-origin")
          (worker_origins.push-ref!
            (&mut origins.cfgs)
            (try (build-package-worker-origin (& args) 1)))]
        [(string.eq args.name "--worker-logical-root")
          (cli_svec.push-ref!
            (&mut logical-roots)
            (cli_option.cli-args-value (& args)))]
        [(string.eq args.name "--graph-cfg")
          (cli_svec.push-ref!
            (&mut graph-cfg-names)
            (cli_option.cli-args-value (& args)))]
        [(string.eq args.name "--graph-stdlib-root")
          (cli_svec.push-ref!
            (&mut graph-roots)
            (cli_option.cli-args-value (& args)))]
        [(string.eq args.name "--graph-debug") (set! graph-debug true)]
        [(string.eq args.name "--worker-lint")
          (for [index (iterator.range 1 9)]
            (cli_svec.push-ref!
              (&mut lint-fields)
              (cli_option.cli-args-value-at (& args) index)))]
        [(string.eq args.name "--worker-lint-rule")
          (cli_svec.push-ref!
            (&mut lint-rules)
            (cli_option.cli-args-value-at (& args) 1))
          (cli_svec.push-ref!
            (&mut lint-rules)
            (cli_option.cli-args-value-at (& args) 2))]
        [(string.eq args.name "--worker-sysroot-env")
          (set! sysroot.environment-root (cli_option.cli-args-value (& args)))]
        [(string.eq args.name "--manifest-path")
          (set! manifest-path (cli_option.cli-args-value (& args)))
          (set! has-manifest true)]
        [(string.eq args.name "--resolved-dep")
          (set!
            resolved-deps
            (load.compiler-pkg-dep-list-push
              (& resolved-deps)
              (load.CompilerPkgDep
                (cli_option.cli-args-value-at (& args) 1)
                (cli_option.cli-args-value-at (& args) 2)
                (match (package_dep_core.package-dep-activation-from-names
                  (& (cli_option.cli-args-value-at (& args) 3))
                  (& (cli_option.cli-args-value-at (& args) 4)))
                  [(Ok activation) activation]
                  [(Err message)
                    (return
                      (Err
                        (str_cat.str-cat
                          "build: invalid worker dependency: "
                          message)))]))))]
        [(string.eq args.name "--dependency-context")
          (match (package_dep_core.package-dep-context-parse
            (& (cli_option.cli-args-value (& args))))
            [(Ok context) (set! dependency-context context)]
            [(Err message)
              (return
                (Err (str_cat.str-cat "build: invalid worker option: " message)))])]
        [(string.eq args.name "--worker-edit-input")
          (set!
            manifest.source-text
            (try
              (build_run_core.source-tool-read-worker-manifest
                (& (cli_option.cli-args-value-at (& args) 1)))))
          (let
            [presence : String (cli_option.cli-args-value-at (& args) 2)]
            (unless
              (or
                (string.eq (& presence) "present")
                (string.eq (& presence) "absent"))
              (return (Err "build: invalid worker lock presence")))
            (set!
              manifest.lock-input
              (Ok
                (package_lock_core.PackageLockSnapshot
                  ""
                  (try
                    (build_run_core.source-tool-read-worker-manifest
                      (& (cli_option.cli-args-value-at (& args) 3))))
                  (string.eq (& presence) "present")))))]
        [(string.eq args.name "--worker-entry-boundary")
          (set!
            manifest.entry-boundary
            (cli_option.cli-args-value-at (& args) 1))]
        [(string.eq args.name "--package-metadata")
          (set! manifest.name (cli_option.cli-args-value-at (& args) 1))
          (set! manifest.version (cli_option.cli-args-value-at (& args) 2))
          (let
            [kind : String (cli_option.cli-args-value-at (& args) 3)]
            (cond
              [(string.eq kind "bin") (set! manifest.kind CompilerPkgKindBin)]
              [(string.eq kind "lib") (set! manifest.kind CompilerPkgKindLib)]
              [else
                (cli_option.cli-args-fail!
                  (&mut args)
                  "build: invalid worker package kind")]))
          (set! manifest.entry (cli_option.cli-args-value-at (& args) 4))
          (set!
            manifest.source-digest
            (cli_option.cli-args-value-at (& args) 5))
          (set! has-metadata true)]
        [(string.eq args.name "--worker-invocation")
          (set! options.paths.cwd (cli_option.cli-args-value-at (& args) 1))
          (set!
            options.paths.stdlib-fallback
            (cli_option.cli-args-value-at (& args) 2))
          (set!
            options.paths.executable
            (cli_option.cli-args-value-at (& args) 3))
          (set!
            options.paths.debug-path-remap
            (cli_option.cli-args-value-at (& args) 4))
          (set!
            options.paths.temp-root
            (cli_option.cli-args-value-at (& args) 5))
          (set!
            options.paths.lazy-imports
            (string.eq (cli_option.cli-args-value-at (& args) 6) "1"))
          (set!
            options.paths.unified-worker
            (string.eq (cli_option.cli-args-value-at (& args) 7) "1"))
          (set! sysroot.image-path (cli_option.cli-args-value-at (& args) 8))
          (set!
            options.paths.verify-dependency-tlci
            (string.eq (cli_option.cli-args-value-at (& args) 9) "1"))
          (set!
            options.paths.force-dependency-source
            (string.eq (cli_option.cli-args-value-at (& args) 10) "1"))
          (set!
            options.paths.origins
            (cli_option.CompilerInvocationOrigins
              (cli_option.cli-args-value-at (& args) 11)
              (cli_option.cli-args-value-at (& args) 12)
              (cli_option.cli-args-value-at (& args) 13)
              (cli_option.cli-args-value-at (& args) 14)))
          (set!
            options.paths.native-tools.git
            (cli_option.cli-args-value-at (& args) 15))
          (set!
            options.paths.embedded-stdlib-source-manifest
            (cli_option.cli-args-value-at (& args) 16))
          (match (pkg_policy.package-policy-parse
            (& (cli_option.cli-args-value-at (& args) 17)))
            [(Ok policy) (set! options.paths.package-policy policy)]
            [(Err message) (cli_option.cli-args-fail! (&mut args) message)])
          (set! has-invocation true)]
        [(string.eq args.name "--worker-tools")
          (set!
            tools
            (native_tools.SourceToolBindings
              (process.command
                (cli_option.cli-args-value-at (& args) 1)
                (process.args-empty))
              (process.command
                (cli_option.cli-args-value-at (& args) 2)
                (process.args-empty))
              (process.command
                (cli_option.cli-args-value-at (& args) 3)
                (process.args-empty))
              (cli_option.cli-args-value-at (& args) 4)
              (process.env-empty)
              (native_tools.SourceToolOrigins
                (cli_option.cli-args-value-at (& args) 5)
                (cli_option.cli-args-value-at (& args) 6)
                (cli_option.cli-args-value-at (& args) 7)
                (cli_option.cli-args-value-at (& args) 8))))
          (set! has-tools true)]
        [(string.eq args.name "--worker-tool-env")
          (set!
            tools
            (try
              (build_run_core.source-tool-worker-add-env
                tools
                (& (cli_option.cli-args-value-at (& args) 1))
                (cli_option.cli-args-value-at (& args) 2)
                (cli_option.cli-args-value-at (& args) 3))))]
        [(string.eq args.name "--worker-stdlib-env")
          (set!
            sysroot.environment-stdlib-root
            (cli_option.cli-args-value (& args)))]
        [(string.eq args.name "--package-link")
          (let
            [scope : String (cli_option.cli-args-value-at (& args) 1)]
            [field : String (cli_option.cli-args-value-at (& args) 2)]
            [value : String (cli_option.cli-args-value-at (& args) 3)]
            (cond
              [(string.eq scope "all")
                (build-package-worker-link-add!
                  (&mut manifest.link.all)
                  (&mut args)
                  field
                  value)]
              [(string.eq scope "linux")
                (build-package-worker-link-add!
                  (&mut manifest.link.linux)
                  (&mut args)
                  field
                  value)]
              [(string.eq scope "windows")
                (build-package-worker-link-add!
                  (&mut manifest.link.windows)
                  (&mut args)
                  field
                  value)]
              [else
                (cli_option.cli-args-fail!
                  (&mut args)
                  "build: invalid worker link scope")]))]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg!
            (&mut args)
            "build: unknown package worker flag ")]
        [else
          (cli_option.cli-args-fail-arg!
            (&mut args)
            "build: unexpected package worker argument ")]))
    (cli_option.cli-option-validate-target-cfg! (&mut args) (& options) true)
    (compiler_driver_core.compiler-driver-use-error-limit!
      options.paths.max-errors)
    (cond
      [args.failed (Err args.error)]
      [(not has-manifest)
        (Err "build: --package-worker requires --manifest-path")]
      [(not has-metadata)
        (Err "build: package worker requires --package-metadata")]
      [else
        (unless
          has-invocation
          (set! options.paths (cli_option.compiler-invocation-paths))
          (set!
            sysroot.environment-root
            (string.copy (& options.paths.sysroot.environment-root)))
          (set!
            sysroot.environment-stdlib-root
            (string.copy (& options.paths.sysroot.environment-stdlib-root)))
          (set!
            sysroot.image-path
            (string.copy (& options.paths.sysroot.image-path))))
        (set! sysroot.directory (string.copy (& options.paths.cwd)))
        (when
          has-tools
          (match options.target
            [(Linux) (set! options.paths.native-tools.linux tools)]
            [(Windows) (set! options.paths.native-tools.windows tools)]))
        (set! options.paths.sysroot sysroot)
        (set! options.paths.extra-tli-paths extra-tli)
        (set! manifest.deps (load.compiler-pkg-deps-from-list resolved-deps))
        (let
          [opt-level : i64 (cli_option.cli-package-opt-level (& options))]
          [graph-options : cli_option.CliCompileOptions
            (cli_option.clone-cli-compile-options (& options))]
          (set! graph-options.cfgs graph-cfg-names)
          (cli_option.cli-option-validate-target-cfg!
            (&mut args)
            (& graph-options)
            true)
          (when args.failed (return (Err args.error)))
          (set!
            graph-options.paths.stdlib-root-spellings
            (cli_svec.clone-vec (& graph-roots)))
          (set! graph-options.stdlib-roots graph-roots)
          (set! graph-options.debug graph-debug)
          (if has-origins
            (when
              (or
                (!=
                  (worker_origins.len (& origins.stdlib-roots))
                  (cli_svec.len (& logical-roots)))
                (!=
                  (cli_svec.len (& logical-roots))
                  (cli_svec.len (& options.stdlib-roots)))
                (!=
                  (worker_origins.len (& origins.cfgs))
                  (cli_svec.len (& options.cfgs))))
              (return
                (Err
                  "build: worker configuration origin counts do not match its values")))
            (let
              [source : load.ResolvedCompilerConfig
                (load.compiler-resolve-source-config (& options))]
              (set! origins source.origins)
              (set! logical-roots source.values.stdlib-roots)))
          (Ok
            (BuildPackageWorkerConfig
              manifest-path
              (native_tools.bindings
                (& options.paths.native-tools)
                (target_cfg.clone-compiler-target-cfg (& options.target)))
              inputs
              (load.ResolvedCompilerConfig
                (load.ResolvedCompilerValues
                  options.target
                  (cli_option.cli-compile-options-backend-mode
                    options.backend-mode
                    options.has-backend-mode
                    opt-level)
                  opt-level
                  logical-roots
                  options.cfgs
                  options.debug
                  options.profile)
                options.stdlib-roots
                origins)
              graph-options
              manifest
              dependency-context
              lint-fields
              lint-rules)))])))

(define (build-load-manifest [manifest-path : String])
  (:cold) : ResultBuildManifest
  (build-admit-manifest manifest-path true))

(define (build-admit-manifest [manifest-path : String] [coordinate : bool])
  (:cold) : ResultBuildManifest
  (let
    [input
      (load.compiler-load-admit-manifest-input (& manifest-path) "" coordinate)]
    (match input.value
      [(Admitted manifest) (Ok manifest)]
      [(Rejected _ diag _ _) (Err (ManifestFailure diag))])))

(define (build-package-output-dir-profile
  [manifest-dir : String]
  [_name : (& name str)]
  [profile : pkg_profile.PackageProfile])
  (:cold) : String
  (load.compiler-load-join-root-path
    (load.compiler-load-join-root-path manifest-dir "target")
    (pkg_profile.package-profile-name profile)))

(define (build-package-asm-path-profile
  [manifest-dir : (& str)]
  [name : (& str)]
  [profile : pkg_profile.PackageProfile])
  (:cold) : String
  (load.compiler-load-join-root-path
    (build-package-output-dir-profile (string.copy manifest-dir) "" profile)
    (str_cat.str-cat-scoped name ".s")))

(define (build-package-obj-path-profile
  [manifest-dir : (& str)]
  [name : (& str)]
  [profile : pkg_profile.PackageProfile]
  [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (load.compiler-load-join-root-path
    (build-package-output-dir-profile (string.copy manifest-dir) "" profile)
    (string.concat3-borrowed
      name
      "."
      (& (build_run_core.source-tool-object-extension target)))))

(define (build-package-bin-path-profile
  [manifest-dir : String]
  [name : String]
  [profile : pkg_profile.PackageProfile]
  [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (load.compiler-load-join-root-path
    (build-package-output-dir-profile manifest-dir "" profile)
    (str_cat.str-cat
      name
      (build_run_core.source-tool-executable-extension target))))

(define (build-package-lib-path-profile
  [manifest-dir : String]
  [name : String]
  [profile : pkg_profile.PackageProfile]
  [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (tli_cli.tli-package-archive-path
    profile
    (& manifest-dir)
    (& name)
    (build_run_core.source-tool-backend-target-cfg target)))

(define (build-package-tli-path-profile
  [manifest-dir : (& str)]
  [name : (& str)]
  [profile : pkg_profile.PackageProfile])
  (:cold) : String
  (load.compiler-load-join-root-path
    (build-package-output-dir-profile (string.copy manifest-dir) "" profile)
    (str_cat.str-cat-scoped name ".tli")))

(define (build-package-tlci-path-profile
  [manifest-dir : String]
  [name : String]
  [profile : pkg_profile.PackageProfile])
  (:cold) : String
  (load.compiler-load-join-root-path
    (build-package-output-dir-profile manifest-dir "" profile)
    (str_cat.str-cat name ".tlci")))

(define (build-package-artifact-path-profile
  [manifest-dir : (& str)]
  [name : (& str)]
  [kind : load.CompilerPkgKind]
  [profile : pkg_profile.PackageProfile]
  [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (match kind
    [(CompilerPkgKindBin)
      (build-package-bin-path-profile
        (string.copy manifest-dir)
        (string.copy name)
        profile
        target)]
    [(CompilerPkgKindLib)
      (build-package-lib-path-profile
        (string.copy manifest-dir)
        (string.copy name)
        profile
        target)]))

(define (build-package-artifact-paths
  [manifest-dir : (& str)]
  [name : (& str)]
  [kind : load.CompilerPkgKind]
  [profile : pkg_profile.PackageProfile]
  [target : be_state.CompilerBackendTarget])
  (:cold) : BuildPackageArtifactPaths
  (BuildPackageArtifactPaths
    (build-package-artifact-path-profile manifest-dir name kind profile target)
    (if (build-package-kind-lib? kind)
      (build-package-tli-path-profile manifest-dir name profile)
      "")
    (if (build-package-kind-lib? kind)
      (build-package-tlci-path-profile
        (string.copy manifest-dir)
        (string.copy name)
        profile)
      "")))

(define (build-package-runtime-artifact-path
  [artifacts : (& BuildPackageArtifactPaths)])
  (:cold) : String
  (string.copy (& artifacts.runtime)))

(define (build-package-host-tlci-artifact-path
  [artifacts : BuildPackageArtifactPaths])
  (:cold) : String
  artifacts.tlci)

(define (build-package-artifact-state-dirty?
  [state : (& BuildPackageArtifactState)])
  (:cold) : bool
  (match state
    [(Clean) false]
    [_ true]))

(define (build-package-artifact-state-render
  [state : BuildPackageArtifactState])
  (:cold) : String
  (match state
    [(Clean) "clean"]
    [(Missing) "missing"]
    [(Stale reason) reason]))

(define (build-package-artifact-file-state [path : (& str)])
  (:cold) : BuildPackageArtifactState
  (match (fs.try-file-metadata path)
    [(OkFsMetadata metadata)
      (if (fs.file-kind-regular? (fs.metadata-kind metadata))
        (Clean)
        (Stale "not a regular file"))]
    [(ErrFsMetadata _) (Missing)]))

(define (build-package-artifact-status-failure
  [package-name : String]
  [role-name : String]
  [path : String]
  [state : BuildPackageArtifactState])
  (:cold) : BuildPackageFailure
  (let
    [kind : compiler_diagnostic.CompilerPackageKind
      (match (& state)
        [(Stale _) CacheIntegrity]
        [_ CacheAdmission])]
    (build-package-failure
      kind
      (string.copy (& path))
      (str_cat.str-cat
        "build: package dependency `"
        package-name
        "` did not produce "
        role-name
        " artifact "
        path
        ": "
        (build-package-artifact-state-render state)))))

(define (build-package-kind-lib? [kind : load.CompilerPkgKind])
  (:cold) : bool
  (match kind
    [(CompilerPkgKindLib) true]
    [_ false]))

(define (build-package-kind-entry? [kind : load.CompilerPkgKind])
  (:cold) : bool
  (match kind
    [(CompilerPkgKindBin) true]
    [(CompilerPkgKindLib) false]))

(define (build-package-dep-root
  [manifest-dir : (& str)]
  [dep : (& load.CompilerPkgDep)])
  (:cold) : String
  (load.compiler-load-normalize-path
    (load.compiler-load-dependency-root
      (string.copy manifest-dir)
      (string.copy (& dep.path)))))

(define (build-package-dep-manifest-path
  [manifest-dir : (& str)]
  [dep : (& load.CompilerPkgDep)])
  (:cold) : String
  (load.compiler-load-normalize-path
    (load.compiler-load-join-root-path
      (build-package-dep-root manifest-dir dep)
      "typelisp.pkg")))

(define (build-package-cache-remote [path : (& str)] [checkout : (& str)])
  (:cold) : events.CacheRemote
  (unless (events.machine?) (return (events.CacheRemote "" false)))
  (let
    [owner-start : i64 (string.string-length "https://github.com/")]
    [hash : i64 (string.index-of-byte path 0 (cast '#' : u8))]
    (unless (> hash owner-start) (return (events.CacheRemote "" false)))
    (let
      [remote : String (string.substring path 0 hash)]
      [slash : i64 (build-string-index-from (& remote) '/' owner-start hash)]
      [public? : bool
        (and
          (> slash owner-start)
          (load.compiler-load-github-component-valid?
            (string.substring-view (& remote) owner-start (- slash owner-start)))
          (load.compiler-load-github-component-valid?
            (string.substring-view (& remote) (+ slash 1) (- hash (+ slash 1)))))]
      ;; Classify the original URL and carry the v2 checkout's path component.
      (events.CacheRemote (fs.basename checkout) public?))))

(define (build-package-dep-provenance
  [manifest-dir : (& str)]
  [declared : load.CompilerPkgDep]
  [resolved : (& load.CompilerPkgDep)])
  (:cold) : BuildPackageSourceProvenance
  (if (load.compiler-load-github-dependency-path? (& declared.path))
    (let
      [checkout : String (build-package-dep-root manifest-dir resolved)]
      [remote : events.CacheRemote
        (build-package-cache-remote (& declared.path) (& checkout))]
      (Fetched declared.alias checkout remote))
    (Local)))

(define (build-package-checkout-result
  [root : (& str)]
  [result : package_source_core.ResultPackageSourceConfinedPath])
  (:cold) : ResultBuildPackageString
  (match result
    [(Ok path) (Ok path)]
    [(Err message)
      (Err (build-package-failure CacheIntegrity (string.copy root) message))]))

(define (build-package-validate-fetched-checkout-before-manifest
  [provenance : (& BuildPackageSourceProvenance)])
  (:cold) : ResultBuildPackageString
  (match provenance
    [(Local) (Ok "")]
    [(Fetched alias checkout-root _)
      (let
        [_
          (try
            (build-package-checkout-result
              (& checkout-root)
              (package_source_core.package-source-confined-existing-file
                (string.copy alias)
                "manifest"
                "typelisp.pkg"
                (string.copy (& checkout-root)))))]
        [guard (package_lock_core.package-edit-guard-name (& checkout-root))]
        [locks (fs.dirname (& guard))]
        [tool-dir (fs.dirname (& locks))]
        ;; A checkout cannot enroll a reader in edit recovery. Its derived
        ;; target/ may contain arbitrary nodes. Check each guard ancestor
        ;; before probing a child, including Windows reparse points.
        (for [member
          (array
            (tuple
              (package_lock_core.package-edit-area (& checkout-root))
              false)
            (tuple (fs.dirname (& tool-dir)) true)
            (tuple tool-dir true)
            (tuple locks true)
            (tuple (string.copy (& guard)) false)
            (tuple (package_lock_core.package-edit-claim (& guard)) false))]
          (let
            [path (tuple-ref member 0)]
            [directory (tuple-ref member 1)]
            (match (fs.try-file-kind-no-follow (& path))
              [(OkFsFileKind kind)
                (unless
                  (and directory (fs.file-kind-directory? kind))
                  (return
                    (Err
                      (build-package-failure
                        CacheIntegrity
                        (string.copy (& checkout-root))
                        (if directory
                          "build: fetched package edit guard path is not a physical directory"
                          "build: fetched checkout contains package edit state")))))]
              [(ErrFsFileKind error)
                (match (& error)
                  [(IoNotFound _) (when directory (return (Ok "")))]
                  [_
                    (return
                      (Err
                        (build-package-failure
                          CacheIntegrity
                          (string.copy (& checkout-root))
                          (io.error-message error))))])])))
        (Ok ""))]))

(define (build-package-fetched-search-paths
  [root : (& str)]
  [name : (& str)]
  [field : (& str)]
  [paths : (& fs.FsStringVector)])
  (:cold) : ResultBuildPackageString
  (for [index (iterator.range 0 (fs.string-vector-len paths))]
    (let
      [path : String (fs.string-vector-get paths index "")]
      [normalized : String (fs.path-normalize (& path))]
      (unless
        (cache_inventory.package-inventory-native-search-path? (& normalized))
        (return
          (Err
            (build-package-failure
              CacheIntegrity
              (string.copy root)
              (str_cat.str-cat-scoped
                "build: fetched package `"
                (string.copy name)
                "` field `"
                (string.copy field)
                "` path `"
                (string.copy (& path))
                "` is outside the committed checkout inventory")))))
      (let
        [_
          (try
            (build-package-checkout-result
              root
              (package_source_core.package-source-confined-existing-path
                (string.copy name)
                (string.copy field)
                (string.copy (& path))
                (string.copy root)
                (Directory))))]
        (unless
          (package_source_core.package-source-fetched-directory-spelling?
            root
            (& normalized))
          (return
            (Err
              (build-package-failure
                CacheIntegrity
                (string.copy root)
                (package_source_core.package-source-fetched-boundary-message
                  name
                  (string.copy field)
                  path
                  root))))))))
  (Ok ""))

(define (build-package-native-library-name? [name : (& str)])
  (:cold) : bool
  (let
    [size : i64 (string.string-length name)]
    (when (= size 0) (return false))
    (for [i (iterator.range 0 size)]
      (let
        [c : char (string.string-ref name i)]
        (unless
          (or
            (and (load.compiler-load-package-name-char? c) (!= c '-'))
            (and (> i 0) (or (= c '-') (= c '.') (= c '+'))))
          (return false))))
    true))

;; Raw linker arguments cannot be confined to a fetched checkout (#11198).
(define (build-package-fetched-raw-args-message
  [name : (& str)]
  [field : String])
  (:cold) : String
  (str_cat.str-cat-scoped
    "build: fetched dependency `"
    (string.copy name)
    "` declares raw linker arguments in "
    field
    "; only the root package and local path dependencies may pass raw linker arguments"))

(define (build-package-fetched-link-set
  [root : (& str)]
  [name : (& str)]
  [prefix : (& str)]
  [set : (& load.CompilerPkgLinkSet)])
  (:cold) : ResultBuildPackageString
  (when
    (> (fs.string-vector-len (& set.args)) 0)
    (return
      (Err
        (build-package-failure
          DependencyPolicy
          (fs.path-join root "typelisp.pkg")
          (build-package-fetched-raw-args-message
            name
            (str_cat.str-cat-scoped
              "`(link ("
              (string.copy prefix)
              "args ...))`"))))))
  (for [i (iterator.range 0 (fs.string-vector-len (& set.libraries)))]
    (let
      [library : String (fs.string-vector-get (& set.libraries) i "")]
      (unless
        (build-package-native-library-name? (& library))
        (return
          (Err
            (build-package-failure
              CacheIntegrity
              (string.copy root)
              (str_cat.str-cat-scoped
                "build: fetched package `"
                (string.copy name)
                "` field `"
                (string.copy prefix)
                "libraries` requires a plain native library name, got `"
                library
                "`")))))))
  (build-package-fetched-search-paths
    root
    name
    (& (str_cat.str-cat-scoped prefix "search-paths"))
    (& set.search-paths)))

(define (build-package-validate-fetched-native-link
  [root : (& str)]
  [manifest : (& load.CompilerPkgManifest)])
  (:cold) : ResultBuildPackageString
  (let
    [_
      (try
        (build-package-fetched-link-set
          root
          (& manifest.name)
          ""
          (& manifest.link.all)))]
    [_
      (try
        (build-package-fetched-link-set
          root
          (& manifest.name)
          "linux-"
          (& manifest.link.linux)))]
    (build-package-fetched-link-set
      root
      (& manifest.name)
      "windows-"
      (& manifest.link.windows))))

;; Use the same bytes for the Git object check, the parse and any error
;; excerpt. The graph carries the parsed manifest into worker metadata.
(define (build-package-read-fetched-manifest
  [path : (& str)]
  [id : (& str)]
  [alias : (& str)])
  (:cold) : ResultBuildManifest
  (when
    (> (string.string-length id) 0)
    (match (load.compiler-load-checked-disk-source
      (OkIoString (string.copy id))
      path)
      [(OkIoString source)
        (match (load.compiler-load-parse-acquired-manifest path (& source))
          [(Ok manifest) (return (Ok manifest))]
          [(Err diag)
            (return
              (Err (FetchedManifestFailure (string.copy alias) diag source)))])]
      [(ErrIoString _) unit]))
  (Err
    (build-package-failure
      CacheIntegrity
      (string.copy path)
      (str_cat.str-cat
        "build: cannot authenticate fetched manifest "
        (string.copy path)))))

;; Extern link metadata from a fetched dependency's sources follows the same
;; policy as its manifest `(link ...)`: no raw arguments, plain library names
;; and search paths confined to the checkout inventory.
;; The checkout's package name, read and authenticated once per checkout.
(define (build-package-fetched-checkout-name
  [index : (& package_cache_core.PackageSourceIndex)]
  [names : (&mut cli_svec.Vec)]
  [slot : i64])
  (:cold) : ResultBuildPackageString
  (let
    [cached : String (cli_svec.get names slot "")]
    (when (> (string.string-length (& cached)) 0) (return (Ok cached)))
    (match (build-package-read-fetched-manifest
      (& (fs.path-join (& index.root) "typelisp.pkg"))
      (&
        (match (package_cache_core.package-source-index-member
          index
          "typelisp.pkg")
          [(Tracked id) id]
          [_ ""]))
      (& index.root))
      [(Ok manifest)
        (cli_svec.set-ref! names slot (string.copy (& manifest.name)))
        (Ok manifest.name)]
      [(Err failure) (Err failure)])))

(define (build-package-fetched-extern-links
  [root : (& str)]
  [name : (& str)]
  [decl-path : (& str)]
  [symbol : String]
  [items : (& ast.AstExternLinkInputList)])
  (:cold) : ResultBuildPackageString
  (for [i (iterator.range 0 (ast.ast-extern-link-input-list-len items))]
    (match (ast.ast-extern-link-input-list-get
      items
      i
      (ast.ast-extern-link-input-fallback))
      [(Arg _)
        (return
          (Err
            (build-package-failure
              DependencyPolicy
              (string.copy decl-path)
              (build-package-fetched-raw-args-message
                name
                (str_cat.str-cat-scoped
                  "extern `"
                  (string.copy (& symbol))
                  "` `(:link-arg ...)`")))))]
      [(Lib library)
        (unless
          (build-package-native-library-name? (& library))
          (return
            (Err
              (build-package-failure
                CacheIntegrity
                (string.copy decl-path)
                (str_cat.str-cat-scoped
                  "build: fetched package `"
                  (string.copy name)
                  "` extern `"
                  (string.copy (& symbol))
                  "` `:link-lib` requires a plain native library name, got `"
                  library
                  "`")))))]
      [(Search path)
        (let
          [paths : fs.FsStringVector (fs.string-vector-new)]
          (fs.string-vector-push! (&mut paths) path)
          (let
            [_
              (try
                (build-package-fetched-search-paths
                  root
                  name
                  ":link-search"
                  (& paths)))]
            unit))]))
  (Ok ""))

(define (build-package-validate-fetched-extern-links
  [invocation : (& cli_option.CompilerInvocationPaths)]
  [decls : (& ast.AstDeclList)]
  [paths : (& ast.AstDeclPathList)])
  (:cold) : ResultBuildPackageString
  (when (= invocation.fetched-sources.indexes.len 0) (return (Ok "")))
  (let
    [names : cli_svec.Vec (cli_svec.new)]
    (for [_ (iterator.range 0 invocation.fetched-sources.indexes.len)]
      (cli_svec.push-ref! (&mut names) ""))
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (match (ast.ast-decl-unwrapped
        (ast.ast-decl-list-ref-borrowed decls index))
        [(Extern _ _ _ metadata _)
          (match (& (deref metadata))
            [(Metadata _ _ items _ _)
              (when
                (> (ast.ast-extern-link-input-list-len items) 0)
                (let
                  [path : String (ast.ast-decl-path-list-get paths index "")]
                  [checkout : i64
                    (load.compiler-load-fetched-source-index
                      invocation
                      (&
                        (source_overlay.compiler-source-canonical-path
                          (& invocation.cwd)
                          (& path))))]
                  (when
                    (>= checkout 0)
                    (let
                      [root : String
                        (string.copy
                          (&
                            (array-ref
                              invocation.fetched-sources.indexes.slots
                              checkout).root))]
                      [name : String
                        (try
                          (build-package-fetched-checkout-name
                            (&
                              (array-ref
                                invocation.fetched-sources.indexes.slots
                                checkout))
                            (&mut names)
                            checkout))]
                      [_
                        (try
                          (build-package-fetched-extern-links
                            (& root)
                            (& name)
                            (& path)
                            (ast.ast-extern-metadata-symbol
                              (& (deref metadata)))
                            items))]
                      unit))))])]
        [_ unit])))
  (Ok ""))

(define (build-package-validate-fetched-manifest
  [alias : (& str)]
  [root : (& str)]
  [inventory : (& inventory_codec.GitCheckoutInventory)])
  (:cold) : ResultBuildPackageString
  (match (build-package-read-fetched-manifest
    (& (fs.path-join root "typelisp.pkg"))
    (& (inventory_codec.git-inventory-file-id inventory "typelisp.pkg"))
    alias)
    [(Ok manifest)
      (when
        (string.eq
          (inventory_codec.git-inventory-file-id inventory (& manifest.entry))
          "")
        (return
          (Err
            (build-package-failure
              CacheIntegrity
              (string.copy root)
              (str_cat.str-cat-scoped
                "build: fetched package `"
                manifest.name
                "` field `entry` path `"
                manifest.entry
                "` does not name a committed file in the checkout inventory")))))
      (build-package-validate-fetched-native-link root (& manifest))]
    [(Err failure) (Err failure)]))

(define (build-package-validate-fetched-checkout
  [provenance : (& BuildPackageSourceProvenance)]
  [manifest : (& load.CompilerPkgManifest)])
  (:cold) : ResultBuildPackageString
  (match provenance
    [(Local) (Ok "")]
    [(Fetched _ checkout-root _)
      (let
        [_
          (try
            (build-package-checkout-result
              (& checkout-root)
              (package_source_core.package-source-confined-existing-file
                (string.copy (& manifest.name))
                "entry"
                (string.copy (& manifest.entry))
                (string.copy (& checkout-root)))))]
        (let
          [_
            (try
              (build-package-checkout-result
                (& checkout-root)
                (package_source_core.package-source-fetched-checkout-audit
                  (string.copy (& manifest.name))
                  (string.copy (& checkout-root)))))]
          (Ok "")))]))

(define (build-package-validate-graph-node-checkout
  [node : (& BuildPackageGraphNode)])
  (:cold) : ResultBuildPackageString
  (build-package-validate-fetched-checkout
    (& node.provenance)
    (& node.manifest)))

(define (build-string-index-from
  [s : (& s str)]
  [needle : char]
  [i : i64]
  [n : i64])
  (:cold) : i64
  (let
    [pos : i64 (string.index-of-byte s i (cast needle : u8))]
    (if (and (>= pos 0) (< pos n))
      pos
      -1)))

(defmacro (build-git-dep-error [alias : Expr] [message : Expr]) : Expr
  `(str_cat.str-cat
    "build: GitHub dependency `"
    (string.substring ,alias 0 (string.string-length ,alias))
    "` "
    ,message))

(define (build-parse-git-dependency
  [manifest-dir : (& str)]
  [alias : String]
  [path : String])
  (:cold) : ResultBuildGitDependency
  (match (package_dep_core.package-dep-source-from-location (& path))
    [(Ok (PackageDepGit git))
      (if (load.compiler-load-github-pin-kind-valid?
        (string.copy (& git.pin-kind)))
        (Ok (BuildGitDependency git.remote git.pin-kind git.pin-value))
        (Err
          (build-package-failure
            DependencyGraph
            (string.copy manifest-dir)
            (build-git-dep-error alias "has invalid pin kind"))))]
    [(Ok (PackageDepPath _))
      (Err
        (build-package-failure
          DependencyGraph
          (string.copy manifest-dir)
          (build-git-dep-error alias "has invalid normalized path")))]
    [(Err message)
      (Err
        (build-package-failure
          DependencyGraph
          (string.copy manifest-dir)
          (build-git-dep-error alias message)))]))

(define (build-git-dep-pin-kind
  [alias : String]
  [dep : (& dep BuildGitDependency)])
  (:cold) : package_cache_core.ResultPackageCachePinKind
  (let
    [kind : String (string.copy (& dep.pin-kind))]
    (cond
      [(string.eq kind "rev") (Ok (Rev))]
      [(string.eq kind "tag") (Ok (Tag))]
      [(string.eq kind "branch") (Ok (Branch))]
      [else (Err (build-git-dep-error alias "has invalid pin kind"))])))

(define (build-package-lock-path [manifest-dir : String])
  (:cold) : String
  (load.compiler-load-join-root-path
    manifest-dir
    (package_lock_core.package-lock-file-name)))

(define (build-load-package-lock
  [controls : (& lock_controls.PackageLockTestControls)]
  [manifest-path : (& str)]
  [manifest-text : (& str)]
  [input : (& package_lock_core.ResultPackageLockSnapshot)]
  [replace? : bool])
  (:cold) : ResultBuildPackageLockState
  (let
    [path : String
      (build-package-lock-path
        (load.compiler-load-dirname (string.copy manifest-path)))]
    [_
      (match (package_lock_core.package-lock-transaction-maybe-pause
        controls
        "after-admission")
        [(Ok _) unit]
        [(Err message)
          (return
            (Err
              (build-package-failure
                LockPublication
                (string.copy (& path))
                message)))])]
    [snapshot : package_lock_core.PackageEditSnapshot
      (match input
        [(Err message)
          (return
            (Err
              (build-package-failure
                LockPublication
                (string.copy (& path))
                (str_cat.str-cat "build: " (string.copy message)))))]
        [(Ok file)
          (package_lock_core.PackageEditSnapshot
            (package_lock_core.PackageLockSnapshot
              (string.copy manifest-path)
              (string.copy manifest-text)
              true)
            (package_lock_core.PackageLockSnapshot
              (string.copy (& path))
              (string.copy (& file.source))
              file.existed))])]
    ;; `--update-lock` regenerates every row from the manifest, so it never
    ;; reads the existing rows; that is also how an older version migrates.
    (if (and snapshot.lock.existed (not replace?))
      (match (package_lock_core.package-lock-parse (& snapshot.lock.source))
        [(Err message)
          (Err
            (build-package-failure
              LockFormat
              (string.copy (& path))
              (str_cat.str-cat
                "build: invalid package lock '"
                path
                "': "
                (if (events.machine?)
                  "invalid lock syntax or fields"
                  message))))]
        [(Ok lock) (Ok (BuildPackageLockState path lock.entries true snapshot))])
      (Ok
        (BuildPackageLockState
          path
          (package_lock_entry_vec.new)
          snapshot.lock.existed
          snapshot)))))

(define (build-write-package-lock
  [controls : (& lock_controls.PackageLockTestControls)]
  [state : BuildPackageLockState]
  [entries : package_lock_entry_vec.Vec])
  (:cold) : ResultBuildPackageString
  (let
    [lock : package_lock_core.PackageLockFile
      (package_lock_core.PackageLockFile
        (package_lock_core.package-lock-version-shared-view)
        entries)]
    [text : String (package_lock_core.package-lock-emit (& lock))]
    [path : String state.path]
    (match (package_lock_core.package-lock-transaction-commit
      controls
      state.snapshot
      text)
      [(Ok _) (Ok path)]
      [(Err message)
        (package_lock_core.package-lock-event! path "" "failed")
        (Err
          (build-package-failure
            LockPublication
            (string.copy (& path))
            (str_cat.str-cat "build: " message)))])))

(define (build-package-lock-entry-matches?
  [entry : (& package_lock_core.PackageLockEntry)]
  [alias : (& str)]
  [dep : (& dep BuildGitDependency)])
  (:cold) : bool
  (match (build-git-dep-pin-kind (string.copy alias) dep)
    [(Err _) false]
    [(Ok kind)
      (and
        (string.eq (& entry.alias) alias)
        (string.eq (& entry.url) (& dep.remote))
        (package_cache_core.package-cache-pin-kind-eq?
          (package_lock_core.package-lock-pin-kind-copy (& entry.pin-kind))
          kind)
        (string.eq (& entry.pin-value) (& dep.pin-value)))]))

(define (build-package-lock-matching-entry
  [entries : (& package_lock_entry_vec.Vec)]
  [alias : (& str)]
  [dep : (& dep BuildGitDependency)])
  (:cold) : BuildMaybeLockEntry
  (match (package_lock_core.package-lock-entry-list-lookup entries alias)
    [(No) (No)]
    [(Some entry)
      (if (build-package-lock-entry-matches? (& entry) alias dep)
        (Some entry)
        (No))]))

(define (build-package-require-lock-entry
  [manifest-dir : (& str)]
  [entries : (& package_lock_entry_vec.Vec)]
  [alias : (& str)]
  [dep : (& BuildGitDependency)])
  (:cold) : ResultBuildPackageLockEntry
  (let
    [message : String
      (match (package_lock_core.package-lock-entry-list-lookup entries alias)
        [(No) (build-package-lock-missing-message (string.copy alias))]
        [(Some entry)
          (when
            (and
              (build-package-lock-entry-matches? (& entry) alias dep)
              (or
                (not (build-git-dep-rev? dep))
                (string.eq (& entry.commit) (& dep.pin-value))))
            (return (Ok entry)))
          (build-package-lock-stale-message (string.copy alias))])]
    (Err
      (build-package-failure
        LockMismatch
        (build-package-lock-path (string.copy manifest-dir))
        message))))

(define (build-package-lock-missing-message [alias : String])
  (:cold) : String
  (str_cat.str-cat
    "build: --locked requires typelisp.lock entry for remote dependency `"
    alias
    "`; run with --update-lock to refresh typelisp.lock"))

(define (build-package-lock-stale-message [alias : String])
  (:cold) : String
  (str_cat.str-cat
    "build: package lock entry for remote dependency `"
    alias
    "` is stale; run with --update-lock to refresh typelisp.lock"))

(define (build-package-lock-entry
  [manifest-dir : (& str)]
  [alias : (& str)]
  [dep : (& dep BuildGitDependency)]
  [activation : package_dep_core.PackageDepActivation]
  [commit : String])
  (:cold) : ResultBuildPackageLockEntry
  (let
    [kind
      (match (build-git-dep-pin-kind (string.copy alias) dep)
        [(Ok kind) kind]
        [(Err message)
          (return
            (Err
              (build-package-failure
                LockFormat
                (build-package-lock-path (string.copy manifest-dir))
                message)))])]
    (Ok
      (package_lock_core.PackageLockEntry
        (string.copy alias)
        (string.copy (& dep.remote))
        kind
        (string.copy (& dep.pin-value))
        activation
        commit))))

(define (build-git-dependency-at-commit
  [dep : (& dep BuildGitDependency)]
  [commit : String])
  (:cold) : BuildGitDependency
  (BuildGitDependency (string.copy (& dep.remote)) "rev" commit))

(define (build-git-checkout-ref [dep : (& dep BuildGitDependency)])
  (:cold) : String
  (cond
    [(string.eq (& dep.pin-kind) "branch")
      (string.concat3-borrowed "refs/remotes/origin/" (& dep.pin-value) "")]
    [(string.eq (& dep.pin-kind) "tag")
      (string.concat3-borrowed "refs/tags/" (& dep.pin-value) "")]
    [else (string.copy (& dep.pin-value))]))

(define (build-process-output-detail [output : process.ProcessOutput])
  (:cold) : String
  (let
    [stderr : String (process.output-stderr output)]
    [stdout : String (process.output-stdout output)]
    (if (> (string.string-length stderr) 0)
      (str_cat.str-cat ": " stderr)
      (if (> (string.string-length stdout) 0)
        (str_cat.str-cat ": " stdout)
        ""))))

(define (build-git-event!
  [operation : (& str)]
  [alias : (& str)]
  [status : i64]) : unit
  (when
    (events.enabled?)
    (with-scratch
      (let
        [out : events.EventRecord (events.begin-record "git-invocation")]
        (events.string-field (&mut out) "operation" operation)
        (events.nullable-string-field (&mut out) "dependency" alias)
        (events.field (&mut out) "exit_code")
        (events.append
          (&mut out)
          (if (< status 0)
            "null"
            (string.int->string status)))
        (events.finish-record! out)))))

(define (build-run-captured
  [context : String]
  [captured : process.ResultProcessOutput]
  [git-operation : (& str)]
  [alias : (& str)]
  [report-invocation? : bool])
  (:cold) : ResultBuildString
  (match captured
    [(OkProcessOutput output)
      (let
        [status : i64 (process.output-status output)]
        (when report-invocation? (build-git-event! git-operation alias status))
        (if (process.success? output)
          (Ok (process.output-stdout output))
          (Err
            (str_cat.str-cat
              context
              " failed with status "
              (string.int->string status)
              (if (events.machine?)
                ""
                (build-process-output-detail output))))))]
    [(ErrProcessOutput error)
      (when report-invocation? (build-git-event! git-operation alias -1))
      (Err
        (if (events.machine?)
          (str_cat.str-cat context ": Git process error")
          (str_cat.str-cat context ": " (process.error-message error))))]))

;; --git-dir/--work-tree override GIT_DIR/GIT_WORK_TREE, including Windows
;; case variants. These other repository-routing variables have no equivalent
;; CLI override. Refuse them before any dependency Git child can touch a repo.
(define (build-run-git-dependency
  [alias : (& str)]
  [operation : (& str)]
  [report-invocation? : bool]
  [command : process.ProcessCommand])
  (:cold) : ResultBuildPackageString
  (let
    [context : String
      (build-git-dep-error
        alias
        (str_cat.str-cat "git " (string.copy operation)))]
    [redirect : String
      (cond
        [(env.var-exists? "GIT_COMMON_DIR") "GIT_COMMON_DIR"]
        [(env.var-exists? "GIT_INDEX_FILE") "GIT_INDEX_FILE"]
        [(env.var-exists? "GIT_OBJECT_DIRECTORY") "GIT_OBJECT_DIRECTORY"]
        [(env.var-exists? "GIT_ALTERNATE_OBJECT_DIRECTORIES")
          "GIT_ALTERNATE_OBJECT_DIRECTORIES"]
        [(env.var-exists? "GIT_SHALLOW_FILE") "GIT_SHALLOW_FILE"]
        [(env.var-exists? "GIT_GRAFT_FILE") "GIT_GRAFT_FILE"]
        [(env.var-exists? "GIT_REPLACE_REF_BASE") "GIT_REPLACE_REF_BASE"]
        [(env.var-exists? "GIT_NAMESPACE") "GIT_NAMESPACE"]
        [else ""])]
    (if (> (string.string-length redirect) 0)
      (Err
        (OperationalFailure
          (str_cat.str-cat
            context
            " refused inherited "
            redirect
            "; unset it to keep dependency Git metadata local")))
      (match (build-run-captured
        context
        ;; Cleanup requires every stage directory to be owner-controlled.
        ;; Git mkdir honors the child umask for checkout and metadata paths.
        (cfg
          linux
          (if (or
            (string.eq operation "clone")
            (string.eq operation "checkout"))
            (process.output-mask-shared-writes command)
            (process.output command))
          (process.output command))
        operation
        alias
        report-invocation?)
        [(Ok output) (Ok output)]
        [(Err message) (Err (OperationalFailure message))]))))

(define (build-trim-command-output [output : String])
  (:cold) : String
  (string.trim (& output)))

(define (build-resolve-git-head [alias : String] [root : String])
  (:cold) : ResultBuildPackageString
  (let
    [output
      (try
        (build-run-git-dependency
          (& alias)
          "rev-parse"
          true
          (build_run_core.source-tool-git-local-rev-parse-command
            (string.copy (& root))
            "HEAD")))]
    [commit : String (build-trim-command-output output)]
    (if (package_cache_core.package-cache-canonical-commit? (& commit))
      (Ok commit)
      (Err
        (build-package-failure
          CacheIntegrity
          root
          (build-git-dep-error
            alias
            (str_cat.str-cat
              "git rev-parse HEAD reported non-canonical commit"
              (if (events.machine?)
                ""
                (str_cat.str-cat " `" commit "`"))
              "; expected a full lowercase hexadecimal object ID (40 or 64 digits)")))))))

(define (build-git-dep-rev? [dep : (& dep BuildGitDependency)])
  (:cold) : bool
  (string.eq (& dep.pin-kind) "rev"))

(define (build-package-cache-relative-root)
  (:cold) : String
  (string.concat3-borrowed
    "target/typelisp/cache/packages/"
    (& package_cache_core.package-cache-version)
    ""))

(define (build-configured-package-cache-root [manifest-dir : (& str)]) : String
  (let
    [configured : String (user_config.user-config-cache-dir)]
    (if (string.eq (& configured) "")
      ""
      (let
        [absolute : String
          (cli_option.compiler-invocation-path
            manifest-dir
            (& (load.compiler-load-invocation-cwd)))]
        ;; Checkout build artifacts have package-local identities.
        (match (sha256.digest (byte_buf.str-as-bytes (& absolute)))
          [(Sha256FinalizeOk digest)
            (fs.path-join
              (& (fs.path-join (& configured) (& (sha256.to-hex (& digest)))))
              (& package_cache_core.package-cache-version))]
          [_ (io.panic "could not hash package cache namespace")])))))

(define (build-effective-package-cache-root
  [manifest-dir : (& str)]
  [configured : (& str)])
  (:cold) : String
  (if (string.eq configured "")
    (package_cache_core.package-cache-default-root manifest-dir)
    (string.copy configured)))

(define (build-ensure-directory-tree? [path : (& str)]) : bool
  (if (build-mkdir-ok? path)
    true
    (let
      [parent : String (fs.path-normalize (& (fs.dirname path)))]
      (and
        (not (string.eq path (& parent)))
        (build-ensure-directory-tree? (& parent))
        (build-mkdir-ok? path)))))

(define (build-ensure-package-cache-root [root : (& str)] [alias : (& str)])
  (:cold) : ResultBuildPackageString
  (if (build-ensure-directory-tree? root)
    (Ok (string.copy root))
    (Err
      (build-package-failure
        CacheAdmission
        (string.copy root)
        (build-git-dep-error
          (string.copy alias)
          "could not create package cache directory")))))

(define (build-git-cache-event!
  [alias : (& str)]
  [cache : (& str)]
  [outcome : (& str)]) : unit
  (when
    (events.enabled?)
    (with-scratch
      (let
        [out : events.EventRecord (events.begin-record "git-cache")]
        (events.string-field (&mut out) "dependency" alias)
        (events.string-field (&mut out) "cache" cache)
        (events.string-field (&mut out) "outcome" outcome)
        (events.finish-record! out)))))

(defstruct BuildPackageCheckoutProof
  (raw String)
  (listing String))

(defenum ResultBuildPackageCheckoutProof
  (:must-use)
  (Ok BuildPackageCheckoutProof)
  (Err BuildPackageFailure))

(defstruct BuildPackageCacheFetch
  (policy pkg_policy.PackagePolicy)
  (cancel (-> cache_tx.Checkpoint bool))
  (populate
    (->
      String
      (& dependency BuildGitDependency)
      String
      (-> cache_tx.Checkpoint bool)
      ResultBuildPackageString))
  (read-proof
    (->
      String
      String
      (& key package_cache_core.PackageCacheKey)
      (-> cache_tx.Checkpoint bool)
      ResultBuildPackageCheckoutProof)))

(defenum ResultBuildPackageCheckpoint
  (:must-use)
  (Ok unit)
  (Err BuildPackageFailure))

(define (build-package-cache-checkpoint
  [cancel : (-> cache_tx.Checkpoint bool)]
  [phase : cache_tx.Checkpoint]
  [alias : (& str)]
  [path : (& str)]) : ResultBuildPackageCheckpoint
  (if (cancel phase)
    (Err
      (build-package-cache-problem alias path (cache_tx.cancel-message phase)))
    (Ok unit)))

(define (build-package-cache-checkout
  [alias : String]
  [dep : (& dependency BuildGitDependency)]
  [stage : String]
  [cancel : (-> cache_tx.Checkpoint bool)])
  (:cold) : ResultBuildPackageString
  (let
    [_
      (try
        (build-run-git-dependency
          (& alias)
          "clone"
          true
          (build_run_core.source-tool-git-clone-command
            (string.copy (& dep.remote))
            (string.copy (& stage)))))]
    [_
      (try
        (build-package-cache-checkpoint
          cancel
          cache_tx.Checkout
          (& alias)
          (& stage)))]
    [_
      (try
        (build-run-git-dependency
          (& alias)
          "checkout"
          true
          (build_run_core.source-tool-git-checkout-command
            (string.copy (& stage))
            (build-git-checkout-ref dep))))]
    [_
      (try
        (build-package-cache-checkpoint
          cancel
          cache_tx.ReadRevision
          (& alias)
          (& stage)))]
    (build-resolve-git-head alias stage)))

(define (build-package-cache-read-proof
  [alias : String]
  [stage : String]
  [key : (& key package_cache_core.PackageCacheKey)]
  [cancel : (-> cache_tx.Checkpoint bool)])
  (:cold) : ResultBuildPackageCheckoutProof
  ;; Proof acquisition is part of cache admission. Keep its internal object
  ;; reads within the existing checkout event sequence.
  (let
    [raw
      (try
        (build-run-git-dependency
          (& alias)
          "cat-file commit"
          false
          (build_run_core.source-tool-git-object-command
            (& stage)
            (process.args-cons
              "cat-file"
              (process.args-cons
                "commit"
                (process.args-single (string.copy (& key.commit))))))))]
    [_
      (try
        (build-package-cache-checkpoint
          cancel
          cache_tx.ReadProof
          (& alias)
          (& stage)))]
    [listing
      (try
        (build-run-git-dependency
          (& alias)
          "ls-tree"
          false
          (build_run_core.source-tool-git-inventory-command
            (& stage)
            (& key.commit))))]
    (Ok (BuildPackageCheckoutProof raw listing))))

(define (build-package-cache-fetch-git [policy : (& pkg_policy.PackagePolicy)]) : BuildPackageCacheFetch
  (BuildPackageCacheFetch
    (pkg_policy.clone-package-policy policy)
    cache_tx.never-cancelled
    build-package-cache-checkout
    build-package-cache-read-proof))

(define (build-package-cache-create-proof
  [alias : (& alias str)]
  [stage : (& stage str)]
  [key : (& key package_cache_core.PackageCacheKey)]
  [fetch : (& BuildPackageCacheFetch)])
  (:cold) : ResultBuildPackageString
  (let
    [cancel : (-> cache_tx.Checkpoint bool) fetch.cancel]
    [_
      (try
        (build-package-cache-checkpoint cancel cache_tx.ReadProof alias stage))]
    [read-proof fetch.read-proof]
    [data : BuildPackageCheckoutProof
      (try (read-proof (string.copy alias) (string.copy stage) key cancel))]
    [_
      (try
        (build-package-cache-checkpoint
          cancel
          cache_tx.ValidateInventory
          alias
          stage))]
    [inventory
      (match (cache_inventory.package-inventory-from-git
        (& key.commit)
        (& data.raw)
        (& data.listing))
        [(Ok value) value]
        [(Err reason)
          (return
            (Err
              (build-package-failure
                CacheIntegrity
                (string.copy stage)
                (build-git-dep-error alias reason))))])]
    [encoded
      (match (inventory_codec.git-inventory-encode (& inventory))
        [(Ok value) value]
        [(Err reason)
          (return
            (Err
              (build-package-failure
                CacheIntegrity
                (string.copy stage)
                (build-git-dep-error alias reason))))])]
    (match (cache_inventory.package-inventory-verify
      stage
      (& key.commit)
      (& data.raw)
      (& inventory))
      [(Err failure)
        (return
          (Err
            (build-package-failure
              (if failure.unavailable
                CacheAdmission
                CacheIntegrity)
              (string.copy stage)
              (build-git-dep-error
                alias
                (cache_inventory.verification-message
                  (& failure)
                  (& failure.path))))))]
      [(Ok _) unit])
    (unless
      (package_cache_core.package-cache-manifest-regular? stage)
      (return
        (Err
          (build-package-failure
            CacheAdmission
            (string.copy stage)
            (build-git-dep-error
              alias
              "fetched package is missing typelisp.pkg")))))
    (let
      [_
        (try
          (build-package-validate-fetched-manifest alias stage (& inventory)))]
      (match (package_cache_core.package-cache-write-complete-marker
        stage
        key
        (& data.raw)
        (& encoded)
        (lambda ([phase : package_cache_core.CompletionWrite]) : bool
          (match phase
            [(Metadata) (cancel cache_tx.Metadata)]
            [(Marker) (cancel cache_tx.Marker)])))
        [(OkIoUnit) (Ok (string.copy stage))]
        [(ErrIoUnit error)
          (Err
            (build-package-failure
              CacheAdmission
              (string.copy stage)
              (build-git-dep-error
                (string.copy alias)
                (str_cat.str-cat
                  "write cache proof"
                  ": "
                  (io.error-message error)))))]))))

(define (build-package-cache-problem
  [alias : (& str)]
  [path : (& str)]
  [message : String]) : BuildPackageFailure
  (build-package-failure
    CacheAdmission
    (string.copy path)
    (build-git-dep-error alias message)))

(define (build-package-cache-finish
  [path : (& str)]
  [result : ResultBuildPackageString]
  [cleanup : String]) : ResultBuildPackageString
  (if (string.eq (& cleanup) "")
    result
    (match result
      [(Err (PackageFailure diag))
        (Err
          (PackageFailure
            (box
              (compiler_diagnostic.compiler-diagnostic-with-message
                (& (deref diag))
                (cache_tx.join-errors
                  (compiler_diagnostic.compiler-diagnostic-message-ref
                    (& (deref diag)))
                  (& cleanup))))))]
      [(Err failure)
        (Err
          (OperationalFailure
            (cache_tx.join-errors
              (& (build-package-render-failure failure))
              (& cleanup))))]
      [(Ok _)
        (Err
          (build-package-failure
            CacheAdmission
            (string.copy path)
            (str_cat.str-cat-scoped "build: " cleanup)))])))

(define (build-package-cache-parent-error [dir : (& rooted.Directory)]) : String
  (let
    [status : rooted.Status (rooted.directory-status dir)]
    (if (rooted.ok? status.operation)
      (cache_tx.status-error
        "check cache parent ownership"
        (rooted.Status (rooted.directory-control dir) rooted.Closed))
      (cache_tx.status-error "open cache parent" status))))

(define (build-package-cache-record-proof
  [sources : (&mut package_cache_core.PackageSourceInputs)]
  [entry : (& str)]
  [proof : (& package_cache_core.PackageVerifiedInventory)]) : unit
  (package_cache_core.package-source-inputs-add!
    sources
    (& (load.compiler-load-canonical-path entry))
    (& proof.digest)
    (& proof.records)))

(define (build-package-cache-inventory-admission
  [entry : (& str)]
  [key : (& package_cache_core.PackageCacheKey)]) : cache_tx.Admission
  (match (package_cache_core.package-cache-verify-entry entry key)
    [(Err failure)
      (let
        [message
          (cache_inventory.verification-message (& failure) (& failure.path))]
        (if failure.unavailable
          (Unavailable message)
          (Invalid message)))]
    [(Ok proof) (Admitted proof)]))

(define (build-package-cache-admission-error
  [entry : (& str)]
  [key : (& package_cache_core.PackageCacheKey)]) : cache_tx.Admission
  (match (build-package-cache-inventory-admission entry key)
    [(Invalid reason) (Invalid reason)]
    [(Unavailable reason) (Unavailable reason)]
    [(Admitted proof)
      (match (build-package-validate-fetched-manifest
        ""
        entry
        (& proof.records))
        [(Err failure) (Unavailable (build-package-render-failure failure))]
        [(Ok _) (Admitted proof)])]))

(define (build-package-cache-complete-stage
  [sources : (&mut package_cache_core.PackageSourceInputs)]
  [alias : (& alias str)]
  [dep : (& dependency BuildGitDependency)]
  [expected : (& str)]
  [fetch : (& BuildPackageCacheFetch)]
  [destination-path : (& str)]
  [destination : (& rooted.Directory)]
  [staging : (& rooted.Directory)]
  [stage : (&mut cache_tx.Stage)]) : ResultBuildPackageString
  (let
    [path : String (string.copy (cache_tx.stage-path stage))]
    [cancel : (-> cache_tx.Checkpoint bool) fetch.cancel]
    [populate fetch.populate]
    [_
      (try
        (build-package-cache-checkpoint cancel cache_tx.Populate alias (& path)))]
    [commit : String
      (try (populate (string.copy alias) dep (string.copy (& path)) cancel))]
    [_
      (try
        (build-package-cache-checkpoint
          cancel
          cache_tx.ValidateCheckout
          alias
          (& path)))]
    (unless
      (or (string.eq expected "") (string.eq expected (& commit)))
      (return
        (Err
          (build-package-failure
            CacheIntegrity
            (string.copy (& path))
            (build-git-dep-error
              alias
              (if (events.machine?)
                "checkout commit does not match the requested revision"
                (string.concat5-borrowed
                  "checkout commit mismatch: expected `"
                  expected
                  "`, observed `"
                  (& commit)
                  "`")))))))
    (let
      [key : package_cache_core.PackageCacheKey
        (package_cache_core.PackageCacheKey
          (string.copy (& dep.remote))
          (string.copy (& commit)))]
      [component : String
        (package_cache_core.package-cache-entry-component (& key))]
      [entry : String (fs.path-join destination-path (& component))]
      (when
        (string.eq expected "")
        (try
          (build-package-cache-checkpoint
            cancel
            cache_tx.ValidateWinner
            alias
            (& entry)))
        (match (cache_tx.lookup
          destination
          (& component)
          (& entry)
          (& key)
          build-package-cache-inventory-admission)
          [(CompleteHit proof)
            (let
              [_
                (try
                  (build-package-validate-fetched-manifest
                    alias
                    (& entry)
                    (& proof.records)))]
              (try
                (build-package-cache-checkpoint
                  cancel
                  cache_tx.ReuseWinner
                  alias
                  (& entry)))
              (build-package-cache-record-proof sources (& entry) (& proof))
              (build-git-cache-event! alias "versioned" "hit")
              (return (Ok commit)))]
          [(Miss _) (build-git-cache-event! alias "versioned" "miss")]
          [(PartialOrCorrupt _ _)
            (build-git-cache-event! alias "versioned" "corrupt")]
          [(Unavailable message)
            (return (Err (build-package-cache-problem alias (& entry) message)))]))
      (let
        [_
          (try (build-package-cache-create-proof alias (& path) (& key) fetch))]
        (match (cache_tx.publish!
          stage
          staging
          destination
          destination-path
          (& component)
          (& key)
          cancel
          build-package-cache-admission-error)
          [(Ok published)
            (match published.outcome
              [(Published)
                (build-git-cache-event! alias "versioned" "published")]
              [(ReusedWinner) (build-git-cache-event! alias "versioned" "hit")])
            (build-package-cache-record-proof
              sources
              (& entry)
              (& published.proof))
            (Ok commit)]
          [(Err message)
            (Err (build-package-cache-problem alias (& entry) message))])))))

(define (build-package-cache-run-stage
  [sources : (&mut package_cache_core.PackageSourceInputs)]
  [alias : (& str)]
  [dep : (& BuildGitDependency)]
  [expected : (& str)]
  [fetch : (& BuildPackageCacheFetch)]
  [destination-path : (& str)]
  [destination : (& rooted.Directory)]
  [staging-path : (& str)]
  [staging : (& rooted.Directory)]) : ResultBuildPackageString
  (match (cache_tx.begin staging staging-path fetch.cancel)
    [(Err message)
      (Err (build-package-cache-problem alias staging-path message))]
    [(Ok attempt)
      (with
        ([stage attempt cache_tx.drop-stage])
        (let
          [result : ResultBuildPackageString
            (build-package-cache-complete-stage
              sources
              alias
              dep
              expected
              fetch
              destination-path
              destination
              staging
              (&mut stage))]
          [cleanup : String (cache_tx.finish! (&mut stage) staging)]
          (build-package-cache-finish
            (cache_tx.stage-path (& stage))
            result
            cleanup)))]))

(define (build-package-cache-populate
  [sources : (&mut package_cache_core.PackageSourceInputs)]
  [alias : (& str)]
  [dep : (& BuildGitDependency)]
  [expected : (& str)]
  [fetch : (& BuildPackageCacheFetch)]
  [root-path : (& str)]
  [root : (& rooted.Directory)]
  [destination-path : (& str)]
  [destination : (& rooted.Directory)]) : ResultBuildPackageString
  (let
    [path : String (package_cache_core.package-cache-staging-root root-path)]
    [_
      (try
        (build-package-cache-checkpoint
          fetch.cancel
          cache_tx.StagingParent
          alias
          (& path)))]
    (with
      ([staging
          (cache_tx.open-parent
            root
            (& package_cache_core.package-cache-staging-component))
          rooted.drop-directory])
      (let
        [error : String (build-package-cache-parent-error (& staging))]
        [result : ResultBuildPackageString
          (if (string.eq (& error) "")
            (build-package-cache-run-stage
              sources
              alias
              dep
              expected
              fetch
              destination-path
              destination
              (& path)
              (& staging))
            (Err (build-package-cache-problem alias (& path) error)))]
        (build-package-cache-finish
          (& path)
          result
          (cache_tx.status-error
            "cache parent"
            (rooted.Status rooted.Ok (rooted.close-directory! (&mut staging)))))))))

;; `--offline` cannot resolve a tag or branch pin without a matching lock row.
(define (build-package-offline-pin-failure
  [path : String]
  [alias : (& str)]
  [dep : (& BuildGitDependency)])
  (:cold) : BuildPackageFailure
  (build-package-failure
    DependencyPolicy
    path
    (str_cat.str-cat-scoped
      "build: dependency `"
      (string.copy alias)
      "` pins "
      (string.copy (& dep.pin-kind))
      " `"
      (string.copy (& dep.pin-value))
      "`; --offline cannot resolve it without a matching typelisp.lock row")))

;; `--offline` and `--frozen` neither fetch nor repair a cache entry. The
;; failure names the alias, exact commit, and entry path; the remote URL, which
;; may carry credentials, is left out.
(define (build-package-offline-source-failure
  [kind : compiler_diagnostic.CompilerPackageKind]
  [entry : (& str)]
  [alias : (& str)]
  [commit : (& str)]
  [problem : String]
  [policy : (& pkg_policy.PackagePolicy)])
  (:cold) : BuildPackageFailure
  (build-package-failure
    kind
    (string.copy entry)
    (str_cat.str-cat-scoped
      "build: dependency `"
      (string.copy alias)
      "` at commit "
      (string.copy commit)
      ": package cache entry "
      problem
      "; "
      (if (pkg_policy.package-policy-frozen? policy)
        "--frozen"
        "--offline")
      " cannot fetch or repair it; run `typelisp fetch` online first")))

(define (build-package-cache-path-kind [path : (& str)]) : fs.FsFileKind
  (match (fs.try-file-kind-no-follow path)
    [(OkFsFileKind kind) kind]
    [(ErrFsFileKind _) (FsFileOther)]))

;; `--frozen` changes nothing in the source cache: no root, parent, guard, or
;; lease is created. The entry, its guard, and its lease must already exist;
;; locking existing files writes no bytes. Lookup still verifies the entry.
(define (build-package-cache-frozen-check
  [alias : (& str)]
  [root-path : (& str)]
  [dep : (& BuildGitDependency)]
  [expected : (& str)]
  [policy : (& pkg_policy.PackagePolicy)])
  (:cold) : ResultBuildPackageString
  (let
    [entry : String
      (fs.path-join
        (& (package_cache_core.package-cache-git-dir root-path))
        (&
          (package_cache_core.package-cache-entry-component
            (&
              (package_cache_core.PackageCacheKey
                (string.copy (& dep.remote))
                (string.copy expected))))))]
    [present : bool
      (and
        (not (string.eq expected ""))
        (fs.file-kind-directory? (build-package-cache-path-kind (& entry)))
        (fs.file-kind-regular?
          (build-package-cache-path-kind
            (& (str_cat.str-cat-scoped (string.copy (& entry)) ".lock"))))
        (fs.file-kind-regular?
          (build-package-cache-path-kind
            (& (package_cache_core.package-cache-lease-path (& entry))))))]
    (if present
      (Ok "")
      (Err
        (build-package-offline-source-failure
          CacheAdmission
          (& entry)
          alias
          expected
          "is missing"
          policy)))))

(define (build-package-cache-resolve
  [sources : (&mut package_cache_core.PackageSourceInputs)]
  [alias : (& str)]
  [dep : (& BuildGitDependency)]
  [expected : (& str)]
  [fetch : (& BuildPackageCacheFetch)]
  [root-path : (& str)]
  [root : (& rooted.Directory)]
  [destination-path : (& str)]
  [destination : (& rooted.Directory)]) : ResultBuildPackageString
  (if (string.eq expected "")
    (if (pkg_policy.package-policy-offline? (& fetch.policy))
      (Err
        (build-package-offline-pin-failure (string.copy root-path) alias dep))
      (build-package-cache-populate
        sources
        alias
        dep
        expected
        fetch
        root-path
        root
        destination-path
        destination))
    (let
      [key : package_cache_core.PackageCacheKey
        (package_cache_core.PackageCacheKey
          (string.copy (& dep.remote))
          (string.copy expected))]
      [component : String
        (package_cache_core.package-cache-entry-component (& key))]
      [entry : String (fs.path-join destination-path (& component))]
      [_
        (try
          (build-package-cache-checkpoint
            fetch.cancel
            cache_tx.ValidateWinner
            alias
            (& entry)))]
      (match (cache_tx.lookup
        destination
        (& component)
        (& entry)
        (& key)
        build-package-cache-inventory-admission)
        [(CompleteHit proof)
          (let
            [_
              (try
                (build-package-validate-fetched-manifest
                  alias
                  (& entry)
                  (& proof.records)))]
            (try
              (build-package-cache-checkpoint
                fetch.cancel
                cache_tx.ReuseWinner
                alias
                (& entry)))
            (build-package-cache-record-proof sources (& entry) (& proof))
            (build-git-cache-event! alias "versioned" "hit")
            (Ok (string.copy expected)))]
        [(Miss _)
          (build-git-cache-event! alias "versioned" "miss")
          (when
            (pkg_policy.package-policy-offline? (& fetch.policy))
            (return
              (Err
                (build-package-offline-source-failure
                  CacheAdmission
                  (& entry)
                  alias
                  expected
                  "is missing"
                  (& fetch.policy)))))
          (build-package-cache-populate
            sources
            alias
            dep
            expected
            fetch
            root-path
            root
            destination-path
            destination)]
        [(Unavailable message)
          (Err (build-package-cache-problem alias (& entry) message))]
        [(PartialOrCorrupt _ reason)
          (build-git-cache-event! alias "versioned" "corrupt")
          (when
            (pkg_policy.package-policy-offline? (& fetch.policy))
            (return
              (Err
                (build-package-offline-source-failure
                  CacheIntegrity
                  (& entry)
                  alias
                  expected
                  (str_cat.str-cat-scoped "is corrupt (" reason ")")
                  (& fetch.policy)))))
          (match (build-package-cache-populate
            sources
            alias
            dep
            expected
            fetch
            root-path
            root
            destination-path
            destination)
            [(Ok commit) (Ok commit)]
            [(Err failure)
              (Err
                (build-package-failure
                  CacheIntegrity
                  entry
                  (str_cat.str-cat-scoped
                    "build: corrupt package cache entry: "
                    reason
                    "\n"
                    (build-package-render-failure failure))))])]))))

(define (build-package-cache-under-root
  [sources : (&mut package_cache_core.PackageSourceInputs)]
  [alias : (& str)]
  [dep : (& BuildGitDependency)]
  [expected : (& str)]
  [fetch : (& BuildPackageCacheFetch)]
  [root-path : (& str)]
  [root : (& rooted.Directory)]) : ResultBuildPackageString
  (let
    [path : String (package_cache_core.package-cache-git-dir root-path)]
    [_
      (try
        (build-package-cache-checkpoint
          fetch.cancel
          cache_tx.DestinationParent
          alias
          (& path)))]
    (with
      ([destination
          (cache_tx.open-parent
            root
            (& package_cache_core.package-cache-git-component))
          rooted.drop-directory])
      (let
        [error : String (build-package-cache-parent-error (& destination))]
        [result : ResultBuildPackageString
          (if (string.eq (& error) "")
            (build-package-cache-resolve
              sources
              alias
              dep
              expected
              fetch
              root-path
              root
              (& path)
              (& destination))
            (Err (build-package-cache-problem alias (& path) error)))]
        (build-package-cache-finish
          (& path)
          result
          (cache_tx.status-error
            "cache parent"
            (rooted.Status
              rooted.Ok
              (rooted.close-directory! (&mut destination)))))))))

;; Git for Windows 2.56 cannot run `git -C <stage>` once the stage's full path
;; reaches 247 UTF-16 units: its long-path form of that working directory is
;; not a usable current directory, and measured checkouts fail from 247 on. A
;; stage is `_staging\dep-<pid>-<attempt>`, with at most ten pid and two
;; attempt digits.
(define build-package-cache-git-stage-limit : i64
  247)

;; Reject a cache root whose largest stage Git cannot check out into before
;; the build creates any cache directory. A complete pinned entry needs no Git.
(define (build-package-cache-git-root-check
  [_alias : (& str)]
  [_root : (& str)]
  [_dep : (& BuildGitDependency)]
  [_expected : (& str)])
  (:cold) : ResultBuildPackageString
  (cfg
    windows
    (let
      [stage : String
        (fs.path-join
          (& (package_cache_core.package-cache-staging-root _root))
          "dep-4294967295-64")]
      [units : i64 (- (fs.windows-full-path-units (& stage)) 1)]
      (when (< units build-package-cache-git-stage-limit) (return (Ok "")))
      (unless
        (string.eq _expected "")
        (let
          [key : package_cache_core.PackageCacheKey
            (package_cache_core.PackageCacheKey
              (string.copy (& _dep.remote))
              (string.copy _expected))]
          [entry : String
            (package_cache_core.package-cache-entry-path _root (& key))]
          (match (fs.try-file-kind-no-follow
            (&
              (package_cache_core.package-cache-complete-marker-path (& entry))))
            [(OkFsFileKind _) (return (Ok ""))]
            [_ unit])))
      (Err
        (build-package-failure
          CacheAdmission
          (string.copy _root)
          (build-git-dep-error
            _alias
            (str_cat.str-cat-scoped
              "package cache root is too long for a Git checkout on Windows: staging directory `"
              (string.copy (& stage))
              "` is "
              (string.int->string units)
              " UTF-16 units and Git for Windows needs fewer than 247; move the project to a shorter path or set a shorter `cache-dir` in the user configuration")))))
    (Ok "")))

(defstruct BuildCachedGitCheckout
  (path String)
  (commit String))

(defenum ResultBuildCachedGitCheckout
  (:must-use)
  (Ok BuildCachedGitCheckout)
  (Err BuildPackageFailure))

(define (build-fetch-github-dependency-cached
  [sources : (&mut package_cache_core.PackageSourceInputs)]
  [manifest-dir : (& str)]
  [alias : (& str)]
  [dep : (& BuildGitDependency)]
  [expected : (& str)]
  [fetch : (& BuildPackageCacheFetch)])
  (:cold) : ResultBuildCachedGitCheckout
  (let
    [configured : String (build-configured-package-cache-root manifest-dir)]
    [path : String
      (build-effective-package-cache-root manifest-dir (& configured))]
    [cancel : (-> cache_tx.Checkpoint bool) fetch.cancel]
    [_ (try (build-package-cache-git-root-check alias (& path) dep expected))]
    [_
      (try (build-package-cache-checkpoint cancel cache_tx.Root alias (& path)))]
    [_
      (if (pkg_policy.package-policy-frozen? (& fetch.policy))
        (try
          (build-package-cache-frozen-check
            alias
            (& path)
            dep
            expected
            (& fetch.policy)))
        (try (build-ensure-package-cache-root (& path) alias)))]
    (with
      ([root
          (rooted.open-root
            (& path)
            (lambda () : bool
              (cancel cache_tx.Root)))
          rooted.drop-directory])
      (let
        [error : String (build-package-cache-parent-error (& root))]
        [result : ResultBuildPackageString
          (if (string.eq (& error) "")
            (build-package-cache-under-root
              sources
              alias
              dep
              expected
              fetch
              (& path)
              (& root))
            (Err (build-package-cache-problem alias (& path) error)))]
        [commit : String
          (try
            (build-package-cache-finish
              (& path)
              result
              (cache_tx.status-error
                "cache parent"
                (rooted.Status rooted.Ok (rooted.close-directory! (&mut root))))))]
        [relative-root : String
          (if (string.eq (& configured) "")
            (build-package-cache-relative-root)
            configured)]
        [key : package_cache_core.PackageCacheKey
          (package_cache_core.PackageCacheKey
            (string.copy (& dep.remote))
            (string.copy (& commit)))]
        (Ok
          (BuildCachedGitCheckout
            (load.compiler-load-normalize-path
              (package_cache_core.package-cache-entry-path
                (& relative-root)
                (& key)))
            commit))))))

(define (build-resolve-github-dependency-from-lock
  [sources : (&mut package_cache_core.PackageSourceInputs)]
  [manifest-dir : (& str)]
  [alias : (& str)]
  [dep : BuildGitDependency]
  [activation : (& package_dep_core.PackageDepActivation)]
  [entry : package_lock_core.PackageLockEntry]
  [policy : (& pkg_policy.PackagePolicy)])
  (:cold) : ResultBuildResolvedGitDependency
  (let
    [row : package_lock_core.PackageLockEntry entry]
    [locked-dep : BuildGitDependency
      (build-git-dependency-at-commit (& dep) (string.copy (& row.commit)))]
    [checkout : BuildCachedGitCheckout
      (try
        (build-fetch-github-dependency-cached
          sources
          manifest-dir
          alias
          (& locked-dep)
          (& row.commit)
          (& (build-package-cache-fetch-git policy))))]
    (package_lock_core.package-lock-event!
      (& (build-package-lock-path (string.copy manifest-dir)))
      alias
      "replayed")
    (set!
      row.activation
      (package_dep_core.clone-package-dep-activation activation))
    (Ok (BuildResolvedGitDependency checkout.path row))))

(define (build-resolve-github-dependency-without-lock
  [sources : (&mut package_cache_core.PackageSourceInputs)]
  [manifest-dir : (& str)]
  [alias : (& str)]
  [dep : BuildGitDependency]
  [activation : (& package_dep_core.PackageDepActivation)]
  [policy : (& pkg_policy.PackagePolicy)])
  (:cold) : ResultBuildResolvedGitDependency
  (let
    [expected : String
      (if (build-git-dep-rev? (& dep))
        (string.copy (& dep.pin-value))
        "")]
    [checkout : BuildCachedGitCheckout
      (try
        (build-fetch-github-dependency-cached
          sources
          manifest-dir
          alias
          (& dep)
          (& expected)
          (& (build-package-cache-fetch-git policy))))]
    [entry
      (try
        (build-package-lock-entry
          manifest-dir
          alias
          (& dep)
          (package_dep_core.clone-package-dep-activation activation)
          checkout.commit))]
    (Ok (BuildResolvedGitDependency checkout.path entry))))

(define (build-resolve-github-dependency
  [sources : (&mut package_cache_core.PackageSourceInputs)]
  [manifest-dir : (& str)]
  [alias : (& str)]
  [dep : BuildGitDependency]
  [activation : (& package_dep_core.PackageDepActivation)]
  [lock-entries : (& package_lock_entry_vec.Vec)]
  [policy : (& pkg_policy.PackagePolicy)])
  (:cold) : ResultBuildResolvedGitDependency
  (if (pkg_policy.package-policy-update? policy)
    (build-resolve-github-dependency-without-lock
      sources
      manifest-dir
      alias
      dep
      activation
      policy)
    (if (pkg_policy.package-policy-locked? policy)
      (let
        [entry
          (try
            (build-package-require-lock-entry
              manifest-dir
              lock-entries
              alias
              (& dep)))]
        (build-resolve-github-dependency-from-lock
          sources
          manifest-dir
          alias
          dep
          activation
          entry
          policy))
      (match (build-package-lock-matching-entry lock-entries alias (& dep))
        [(Some entry)
          (build-resolve-github-dependency-from-lock
            sources
            manifest-dir
            alias
            dep
            activation
            entry
            policy)]
        [(No)
          (build-resolve-github-dependency-without-lock
            sources
            manifest-dir
            alias
            dep
            activation
            policy)]))))

(define (build-package-resolve-dep-with-lock
  [sources : (&mut package_cache_core.PackageSourceInputs)]
  [manifest-dir : (& str)]
  [lock-entries : (& package_lock_entry_vec.Vec)]
  [policy : (& pkg_policy.PackagePolicy)]
  [dep : load.CompilerPkgDep])
  (:cold) : ResultBuildResolvedPkgDep
  (let
    [activation : package_dep_core.PackageDepActivation
      (package_dep_core.clone-package-dep-activation (& dep.activation))]
    [path : String dep.path]
    [alias : String dep.alias]
    [path-for-kind : String (string.copy (& path))]
    (if (load.compiler-load-github-dependency-path? (& path-for-kind))
      (let
        [parse-alias : String
          (string.substring alias 0 (string.string-length alias))]
        [parse-path : String (string.copy (& path))]
        [git-dep
          (try (build-parse-git-dependency manifest-dir parse-alias parse-path))]
        [resolved
          (try
            (build-resolve-github-dependency
              sources
              manifest-dir
              (& alias)
              git-dep
              (& activation)
              lock-entries
              policy))]
        (Ok
          (BuildResolvedPkgDep
            (load.CompilerPkgDep
              alias
              resolved.dep-root
              (package_dep_core.clone-package-dep-activation (& activation)))
            (Some resolved.lock-entry))))
      (Ok
        (BuildResolvedPkgDep (load.CompilerPkgDep alias path activation) (No))))))

(define (build-package-lock-entry-list-add
  [entries : package_lock_entry_vec.Vec]
  [maybe-entry : BuildMaybeLockEntry])
  (:cold) : package_lock_core.ResultPackageLockEntryList
  (match maybe-entry
    [(No) (Ok entries)]
    [(Some entry)
      (package_lock_core.package-lock-entry-list-insert entries entry)]))

(define (build-package-dep-active?
  [dep : (& load.CompilerPkgDep)]
  [context : package_dep_core.PackageDepContext]
  [target : target_cfg.CompilerTargetCfg])
  (:cold) : bool
  (package_dep_core.package-dep-active?
    (& dep.activation)
    context
    (& (target_cfg.compiler-target-name target))))

;; `--locked` compares the full declared remote contract with the lock before
;; any source, cache, or Git work. Every declared remote dependency, active or
;; not, in either context and for every target, needs a row with its exact
;; alias, URL, pin, and activation; any other row is surplus. It reads only the
;; manifest declarations and the parsed rows, so it needs no cache root.
(define (build-package-locked-preflight
  [manifest-dir : (& str)]
  [state : (& BuildPackageLockState)]
  [deps : (& load.CompilerPkgDepList)])
  (:cold) : ResultBuildPackageString
  (let
    [matched : i64 0]
    (for [index (iterator.range 0 (load.compiler-pkg-dep-list-count deps))]
      (let
        [dep : load.CompilerPkgDep (load.compiler-pkg-dep-list-at deps index)]
        (when
          (load.compiler-load-github-dependency-path? (& dep.path))
          (let
            [git-dep
              (try
                (build-parse-git-dependency
                  manifest-dir
                  (string.copy (& dep.alias))
                  (string.copy (& dep.path))))]
            [entry
              (try
                (build-package-require-lock-entry
                  manifest-dir
                  (& state.entries)
                  (& dep.alias)
                  (& git-dep)))]
            (unless
              (package_dep_core.package-dep-activation-eq?
                (& entry.activation)
                (& dep.activation))
              (return
                (Err
                  (build-package-failure
                    LockMismatch
                    (string.copy (& state.path))
                    (build-package-lock-stale-message
                      (string.copy (& dep.alias)))))))
            (+= matched 1)))))
    ;; Manifest and lock parsing both enforce unique aliases. Once each remote
    ;; matched, any remaining lock row is surplus (including a local alias).
    (if (= matched (package_lock_entry_vec.len (& state.entries)))
      (Ok "")
      (Err
        (build-package-failure
          LockMismatch
          (string.copy (& state.path))
          "build: package lock is stale; run with --update-lock to refresh typelisp.lock")))))

;; Resolve a tag or branch pin to its commit with `git ls-remote` only: no
;; repository, checkout, cache entry, or source input is created.
(define (build-resolve-git-pin-remote
  [alias : (& str)]
  [dep : (& BuildGitDependency)])
  (:cold) : ResultBuildPackageString
  (let
    [tag? : bool (string.eq (& dep.pin-kind) "tag")]
    [ref : String
      (string.concat3-borrowed
        (if tag?
          "refs/tags/"
          "refs/heads/")
        (& dep.pin-value)
        "")]
    [output
      (try
        (build-run-git-dependency
          alias
          "ls-remote"
          true
          (build_run_core.source-tool-git-ls-remote-command
            (string.copy (& dep.remote))
            (if tag?
              (process.args-cons
                (string.copy (& ref))
                (process.args-single
                  (str_cat.str-cat (string.copy (& ref)) "^{}")))
              (process.args-single (string.copy (& ref)))))))]
    (match (package_lock_core.package-lock-ls-remote-commit (& output) (& ref))
      [(Ok commit) (Ok commit)]
      [(Err message)
        (Err (OperationalFailure (build-git-dep-error alias message)))])))

;; Record a lock row for every declared remote dependency this command does not
;; activate, so the lock stays complete for every context and target. A `rev`
;; pin is its own commit; a tag or branch keeps its matching row, or (when
;; missing, stale, or refreshing) resolves through `git ls-remote`. Inactive
;; dependencies are never fetched, checked out, or admitted to the cache.
(define (build-package-resolve-inactive-lock-rows
  [manifest-dir : (& str)]
  [state : (& BuildPackageLockState)]
  [policy : (& pkg_policy.PackagePolicy)]
  [deps : (& load.CompilerPkgDepList)]
  [context : package_dep_core.PackageDepContext]
  [target : target_cfg.CompilerTargetCfg]
  [resolved : BuildResolvedPkgDeps])
  (:cold) : ResultBuildResolvedPkgDeps
  (let
    [out : BuildResolvedPkgDeps resolved]
    (for [index (iterator.range 0 (load.compiler-pkg-dep-list-count deps))]
      (let
        [dep : load.CompilerPkgDep (load.compiler-pkg-dep-list-at deps index)]
        (when
          (and
            (load.compiler-load-github-dependency-path? (& dep.path))
            (not
              (build-package-dep-active?
                (& dep)
                (package_dep_core.clone-package-dep-context (& context))
                (target_cfg.clone-compiler-target-cfg (& target)))))
          (let
            [git-dep
              (try
                (build-parse-git-dependency
                  manifest-dir
                  (string.copy (& dep.alias))
                  (string.copy (& dep.path))))]
            [commit : String
              (if (build-git-dep-rev? (& git-dep))
                (string.copy (& git-dep.pin-value))
                (match (if (pkg_policy.package-policy-update? policy)
                  (No)
                  (build-package-lock-matching-entry
                    (& state.entries)
                    (& dep.alias)
                    (& git-dep)))
                  [(Some entry) entry.commit]
                  [(No)
                    (when
                      (pkg_policy.package-policy-offline? policy)
                      (return
                        (Err
                          (build-package-offline-pin-failure
                            (string.copy (& state.path))
                            (& dep.alias)
                            (& git-dep)))))
                    (try
                      (build-resolve-git-pin-remote (& dep.alias) (& git-dep)))]))]
            [entry
              (try
                (build-package-lock-entry
                  manifest-dir
                  (& dep.alias)
                  (& git-dep)
                  (package_dep_core.clone-package-dep-activation
                    (& dep.activation))
                  commit))]
            (match (package_lock_core.package-lock-entry-list-insert
              out.lock-entries
              entry)
              [(Ok entries)
                (set! out.lock-entries entries)
                (set! out.has-remote true)]
              [(Err message)
                (return
                  (Err
                    (build-package-failure
                      DependencyGraph
                      (string.copy (& state.path))
                      message)))])))))
    (Ok out)))

(define (build-package-maybe-write-lock
  [controls : (& lock_controls.PackageLockTestControls)]
  [policy : (& pkg_policy.PackagePolicy)]
  [lock-state : BuildPackageLockState]
  [resolved : (& BuildResolvedPkgDeps)])
  (:cold) : ResultBuildPackageString
  (if (and
    (not (pkg_policy.package-policy-locked? policy))
    (or resolved.has-remote lock-state.has-lock))
    (build-write-package-lock
      controls
      lock-state
      (owned_view.compiler-owned-reference-shared-view
        (& resolved.lock-entries)))
    (Ok "")))

(define (build-package-resolve-deps-with-lock
  [sources : (&mut package_cache_core.PackageSourceInputs)]
  [manifest-dir : String]
  [lock-entries : (& package_lock_entry_vec.Vec)]
  [policy : (& pkg_policy.PackagePolicy)]
  [deps : load.CompilerPkgDepList]
  [index : i64])
  (:cold) : ResultBuildResolvedPkgDeps
  (if (>= index (load.compiler-pkg-dep-list-count deps))
    (Ok
      (BuildResolvedPkgDeps
        (load.compiler-pkg-dep-list-empty)
        (package_lock_entry_vec.new)
        false))
    (let
      [resolved-dep
        (try
          (build-package-resolve-dep-with-lock
            sources
            (& manifest-dir)
            lock-entries
            policy
            (load.compiler-pkg-dep-list-at deps index)))]
      [resolved-rest
        (try
          (build-package-resolve-deps-with-lock
            sources
            (string.copy (& manifest-dir))
            lock-entries
            policy
            deps
            (+ index 1)))]
      [next-lock-entries
        (match (build-package-lock-entry-list-add
          resolved-rest.lock-entries
          (owned_view.compiler-owned-shared-view resolved-dep.lock-entry))
          [(Ok entries) entries]
          [(Err message)
            (return
              (Err
                (build-package-failure
                  DependencyGraph
                  (build-package-lock-path manifest-dir)
                  message)))])]
      (Ok
        (BuildResolvedPkgDeps
          (load.compiler-pkg-dep-list-cons
            resolved-dep.dep
            (& resolved-rest.deps))
          next-lock-entries
          (or
            resolved-rest.has-remote
            (match resolved-dep.lock-entry
              [(No) false]
              [(Some _) true])))))))

;; Whether a manifest declares any test-only dependency, for any target.
(define (build-package-declares-test-only? [deps : (& load.CompilerPkgDeps)])
  (:cold) : bool
  (for [index
    (iterator.range 0 (load.compiler-pkg-dep-list-count (& deps.ordered)))]
    (let
      [dep : load.CompilerPkgDep
        (load.compiler-pkg-dep-list-at (& deps.ordered) index)]
      (when dep.activation.test-only (return true))))
  false)

(define (build-package-manifest-with-deps
  [manifest : load.CompilerPkgManifest]
  [deps : load.CompilerPkgDeps])
  (:cold) : load.CompilerPkgManifest
  (let
    [out : load.CompilerPkgManifest manifest]
    (set! out.deps deps)
    out))

;; Select the root's active direct dependencies for one context and requested
;; target before any path, lock, cache, or Git work, then resolve only those.
;; `--locked` first checks the whole declared remote contract without I/O; the
;; maintained lock also records inactive declarations without fetching them.
;; The returned manifest carries the resolved active view in manifest order.
(define (build-package-resolve-manifest-deps
  [paths : (&mut cli_option.CompilerInvocationPaths)]
  [manifest-path : String]
  [manifest : (& load.CompilerPkgManifest)]
  [context : package_dep_core.PackageDepContext]
  [target : target_cfg.CompilerTargetCfg])
  (:cold) : ResultBuildManifest
  ;; The rebuilt manifest takes the caller's field views.
  (let
    [manifest : load.CompilerPkgManifest
      (owned_view.compiler-owned-reference-shared-view manifest)]
    [active : load.CompilerPkgDeps
      (build_run_core.source-tool-package-deps-view
        (& manifest.deps)
        (package_dep_core.clone-package-dep-context (& context))
        (target_cfg.clone-compiler-target-cfg (& target)))]
    ;; Libraries have no normal dependency resolution. Validate again here so a
    ;; future acquired/binary manifest format cannot bypass source-manifest
    ;; validation and trigger a nested fetch.
    (match (load.compiler-pkg-manifest-first-library-dependency manifest)
      [(Dependency dep)
        (return
          (Err
            (build-package-failure
              DependencyPolicy
              manifest-path
              (str_cat.str-cat
                "build: "
                (load.compiler-pkg-library-dependency-message
                  (string.copy (& manifest.name))
                  dep.alias)))))]
      [(NoDependency) unit])
    (let
      [policy : pkg_policy.PackagePolicy
        (pkg_policy.clone-package-policy (& paths.package-policy))]
      [manifest-dir : String
        (load.compiler-load-dirname (string.copy (& manifest-path)))]
      [lock-state
        (try
          (build-load-package-lock
            (& paths.lock-controls)
            (& manifest-path)
            (& manifest.source-text)
            (& manifest.lock-input)
            (pkg_policy.package-policy-update? (& policy))))]
      [_
        (if (pkg_policy.package-policy-locked? (& policy))
          (try
            (build-package-locked-preflight
              (& manifest-dir)
              (& lock-state)
              (& manifest.deps.ordered)))
          "")]
      [resolved
        (try
          (build-package-resolve-inactive-lock-rows
            (& manifest-dir)
            (& lock-state)
            (& policy)
            (& manifest.deps.ordered)
            (package_dep_core.clone-package-dep-context (& context))
            (target_cfg.clone-compiler-target-cfg (& target))
            (try
              (build-package-resolve-deps-with-lock
                (&mut paths.fetched-sources)
                (string.copy (& manifest-dir))
                (& lock-state.entries)
                (& policy)
                (load.compiler-pkg-deps-list active)
                0))))]
      [_
        (try
          (build-package-maybe-write-lock
            (& paths.lock-controls)
            (& policy)
            lock-state
            (& resolved)))]
      (Ok
        (build-package-manifest-with-deps
          manifest
          (load.compiler-pkg-deps-from-list resolved.deps))))))

(define (build-package-normalize-manifest-path [manifest-path : String])
  (:cold) : String
  (load.compiler-load-normalize-path manifest-path))

(define (build-package-graph-node-vec-len [v : (& v BuildPackageGraphNodeVec)])
  (:cold) : i64
  v.len)

(define (build-package-graph-node-vec-capacity
  [v : (& v BuildPackageGraphNodeVec)])
  (:cold) : i64
  (array-length v.slots))

(define (build-package-graph-node-vec-with-capacity [capacity : i64])
  (:cold) : BuildPackageGraphNodeVec
  (let
    [cap : i64
      (if (< capacity 1)
        1
        capacity)]
    (BuildPackageGraphNodeVec (__tl_make-array BuildPackageGraphNode cap) 0)))

(define (build-package-graph-node-vec-at
  [v : (& v BuildPackageGraphNodeVec)]
  [index : i64])
  (:cold) : BuildPackageGraphNode
  (let
    [v : BuildPackageGraphNodeVec
      (owned_view.compiler-owned-reference-shared-view v)]
    (owned_view.compiler-owned-element-view v.slots index)))

(define (build-package-graph-node-vec-copy-range!
  [dst : (&mut dst (__tl_dyn-array BuildPackageGraphNode))]
  [src : (__tl_dyn-array BuildPackageGraphNode)]
  [count : i64])
  (:cold) : unit
  (for [index (iterator.range 0 count)]
    (set!
      (array-ref dst index)
      (owned_view.compiler-owned-element-view src index))))

(define (build-package-graph-node-vec-grow [v : BuildPackageGraphNodeVec])
  (:cold) : BuildPackageGraphNodeVec
  (let
    [count : i64 (build-package-graph-node-vec-len v)]
    [bigger : (__tl_dyn-array BuildPackageGraphNode)
      (__tl_make-array
        BuildPackageGraphNode
        (* (build-package-graph-node-vec-capacity v) 2))]
    (build-package-graph-node-vec-copy-range! (&mut bigger) v.slots count)
    (BuildPackageGraphNodeVec bigger count)))

(define (build-package-graph-node-vec-push
  [v : BuildPackageGraphNodeVec]
  [node : (& BuildPackageGraphNode)])
  (:cold) : BuildPackageGraphNodeVec
  (if (<
    (build-package-graph-node-vec-len v)
    (build-package-graph-node-vec-capacity v))
    (let
      [slots : (__tl_dyn-array BuildPackageGraphNode)
        (owned_view.compiler-owned-shared-view v.slots)]
      (set!
        (array-ref slots (build-package-graph-node-vec-len v))
        (owned_view.compiler-owned-reference-shared-view node))
      (BuildPackageGraphNodeVec
        slots
        (+ (build-package-graph-node-vec-len v) 1)))
    (build-package-graph-node-vec-push
      (build-package-graph-node-vec-grow v)
      node)))

(define (build-package-graph-state-mark
  [state : BuildPackageGraphState]
  [manifest-path : String]
  [mark : i64])
  (:cold) : BuildPackageGraphState
  (BuildPackageGraphState
    (build-string-index-map-put state.seen manifest-path mark)
    state.order))

(define (build-package-graph-state-add-order
  [state : BuildPackageGraphState]
  [node : BuildPackageGraphNode])
  (:cold) : BuildPackageGraphState
  (set! state.order (build-package-graph-node-vec-push state.order (& node)))
  state)

(define (build-package-read-graph-manifest
  [paths : (& cli_option.CompilerInvocationPaths)]
  [provenance : (& BuildPackageSourceProvenance)]
  [path : (& str)]
  [alias : (& str)])
  (:cold) : ResultBuildManifest
  (let
    [id : String
      (match (load.compiler-load-fetched-source paths path)
        [(Tracked blob) blob]
        [(OutsideCheckout)
          (match provenance
            [(Local) (return (build-load-manifest (string.copy path)))]
            [(Fetched _ _ _) ""])]
        [(Untracked) ""])]
    (build-package-read-fetched-manifest path (& id) alias)))

(define (build-package-load-dep-node
  [paths : (& cli_option.CompilerInvocationPaths)]
  [manifest-dir : (& str)]
  [declared-dep : load.CompilerPkgDep]
  [resolved-dep : load.CompilerPkgDep])
  (:cold) : ResultBuildPackageGraphNode
  (let
    [production : bool (not declared-dep.activation.test-only)]
    [provenance : BuildPackageSourceProvenance
      (build-package-dep-provenance manifest-dir declared-dep (& resolved-dep))]
    [dep-manifest-path : String
      (build-package-dep-manifest-path manifest-dir (& resolved-dep))]
    [_
      (try
        (build-package-validate-fetched-checkout-before-manifest (& provenance)))]
    (match (build-package-read-graph-manifest
      paths
      (& provenance)
      (& dep-manifest-path)
      (& resolved-dep.alias))
      [(Err failure)
        (match failure
          [(ManifestFailure diag)
            (Err (DependencyManifestFailure resolved-dep.alias diag))]
          [_ (Err failure)])]
      [(Ok dep-manifest)
        (build-package-admitted-dep-node
          dep-manifest-path
          dep-manifest
          (& resolved-dep.alias)
          provenance
          production)])))

;; The graph node of a dependency manifest that was read: its fetched checkout
;; must pass the audit and it must be a static library. Do not resolve or read
;; the acquired library's lock; its dependency-free invariant is checked when
;; the node enters the graph (build-package-graph-add-node).
(define (build-package-admitted-dep-node
  [dep-manifest-path : String]
  [dep-manifest : load.CompilerPkgManifest]
  [alias : (& str)]
  [provenance : BuildPackageSourceProvenance]
  [production : bool])
  (:cold) : ResultBuildPackageGraphNode
  (let
    [_
      (try
        (build-package-validate-fetched-checkout
          (& provenance)
          (& dep-manifest)))]
    (if (not (build-package-kind-lib? dep-manifest.kind))
      (Err
        (build-package-failure
          DependencyGraph
          (string.copy (& dep-manifest-path))
          (str_cat.str-cat
            "build: dependency `"
            (string.copy alias)
            "` at "
            dep-manifest-path
            " must be a staticlib package")))
      (Ok
        (BuildPackageGraphNode
          dep-manifest-path
          dep-manifest
          provenance
          production)))))

(define (build-package-acquired-library-dependency-message
  [node : (& node BuildPackageGraphNode)]
  [dep : load.CompilerPkgDep])
  (:cold) : String
  (str_cat.str-cat
    "build: acquired manifest at "
    (string.copy node.manifest-path)
    ": "
    (load.compiler-pkg-library-dependency-message
      (string.copy node.manifest.name)
      dep.alias)))

(define (build-package-graph-add-node
  [node : BuildPackageGraphNode]
  [state : BuildPackageGraphState])
  (:cold) : ResultBuildPackageGraphState
  ;; This second policy boundary is deliberately independent of source
  ;; parsing. Any future acquired manifest representation must still fail
  ;; before it can create a deeper graph edge.
  (match (load.compiler-pkg-manifest-first-library-dependency (& node.manifest))
    [(Dependency dep)
      (Err
        (build-package-failure
          DependencyPolicy
          (string.copy node.manifest-path)
          (build-package-acquired-library-dependency-message (& node) dep)))]
    [(NoDependency)
      (let
        [manifest-path : String (string.copy node.manifest-path)]
        (match (build_string_i64_map.get
          (& state.seen)
          (owned_view.compiler-owned-shared-view manifest-path))
          [(LookupFound _) (Ok state)]
          [(LookupMissing)
            (Ok
              (build-package-graph-state-add-order
                (build-package-graph-state-mark state manifest-path 1)
                node))]))]))

(define (build-package-graph-add-deps
  [paths : (& cli_option.CompilerInvocationPaths)]
  [manifest-dir : String]
  [declared-deps : (& load.CompilerPkgDepList)]
  [resolved-deps : (& load.CompilerPkgDepList)]
  [index : i64]
  [production-pass : bool]
  [state : BuildPackageGraphState])
  (:cold) : ResultBuildPackageGraphState
  (if (>= index (load.compiler-pkg-dep-list-count resolved-deps))
    (Ok state)
    (let
      [declared : load.CompilerPkgDep
        (load.compiler-pkg-dep-list-at declared-deps index)]
      [next-state
        (if (= production-pass declared.activation.test-only)
          state
          (try
            (build-package-graph-add-node
              (try
                (build-package-load-dep-node
                  paths
                  (& manifest-dir)
                  declared
                  (load.compiler-pkg-dep-list-at resolved-deps index)))
              state)))]
      (build-package-graph-add-deps
        paths
        manifest-dir
        declared-deps
        resolved-deps
        (+ index 1)
        production-pass
        next-state))))

;; An empty graph whose root manifest already counts as seen.
(define (build-package-graph-initial-state [root-path : String])
  (:cold) : BuildPackageGraphState
  (BuildPackageGraphState
    (build-string-index-map-put
      (build_string_i64_map.with-capacity 32)
      root-path
      1)
    (build-package-graph-node-vec-with-capacity 4)))

(define (build-package-dependency-graph
  [paths : (& cli_option.CompilerInvocationPaths)]
  [manifest-path : String]
  [declared-deps : (& load.CompilerPkgDeps)]
  [resolved-deps : (& load.CompilerPkgDeps)])
  (:cold) : ResultBuildPackageGraph
  (let
    [root-path : String (build-package-normalize-manifest-path manifest-path)]
    [root-dir : String (load.compiler-load-dirname root-path)]
    [initial : BuildPackageGraphState
      (build-package-graph-initial-state root-path)]
    ;; Normal aliases enter first, so a package that a normal and a test-only
    ;; alias both request is one production node built once.
    [production
      (try
        (build-package-graph-add-deps
          paths
          (string.copy (& root-dir))
          (& declared-deps.ordered)
          (& resolved-deps.ordered)
          0
          true
          initial))]
    [state
      (try
        (build-package-graph-add-deps
          paths
          root-dir
          (& declared-deps.ordered)
          (& resolved-deps.ordered)
          0
          false
          production))]
    (Ok (BuildPackageGraph state.order))))

(define (build-mkdir-ok? [path : (& path str)])
  (:cold) : bool
  (let
    [status : i64 (fs.mkdir-status path)]
    (or (= status build-status-ok) (= status build-status-already-exists))))

(define (build-mkdir-ok-owned? [path : String])
  (:cold) : bool
  (let
    [status : i64 (fs.mkdir-status-owned path)]
    (or (= status build-status-ok) (= status build-status-already-exists))))

(define (build-package-root-compiler?
  [manifest-dir : (& str)]
  [manifest : (& manifest load.CompilerPkgManifest)])
  (:cold) : bool
  ;; Keep the compiler-only cfg out of ordinary packages. The source marker
  ;; also prevents an unrelated package named `typelisp` from opting in.
  (and
    (string.eq manifest.name "typelisp")
    (string.eq manifest.entry "src/main.tl")
    (io.file-exists?
      (load.compiler-load-join-root-path
        (string.copy manifest-dir)
        "src/compiler_build_identity.tl"))))

(define (build-package-refresh-root-compiler-identity [manifest-dir : (& str)])
  (:cold) : ResultBuildString
  ;; Always resolve and overwrite the generated input. Reading a pre-existing
  ;; bootstrap stamp here could silently give package-built compilers a stale
  ;; producer identity.
  (let
    [repo-root : String
      (if (= (string.string-length manifest-dir) 0)
        "."
        (string.copy manifest-dir))]
    [target-dir : String
      (load.compiler-load-join-root-path (string.copy manifest-dir) "target")]
    [identity-dir : String
      (load.compiler-load-join-root-path
        (string.copy target-dir)
        "build-stage0")]
    [identity-path : String
      (load.compiler-load-join-root-path
        (string.copy identity-dir)
        "git-hash.txt")]
    [output
      (try
        (build-run-captured
          "build: cannot resolve root compiler source identity"
          (process.output
            (build_run_core.source-tool-git-rev-parse-command
              (string.copy repo-root)
              "HEAD"))
          "rev-parse"
          ""
          true))]
    [identity : String (build-trim-command-output output)]
    [tree-output
      (try
        (build-run-captured
          "build: cannot resolve root compiler source tree"
          (process.output
            (build_run_core.source-tool-git-rev-parse-command
              repo-root
              "HEAD^{tree}"))
          "rev-parse"
          ""
          true))]
    [tree : String (build-trim-command-output tree-output)]
    (cond
      [(not
          (and
            (tlci.tlci-producer-identity-valid? identity)
            (tlci.tlci-producer-identity-valid? tree)))
        (Err
          "build: root compiler source identity is not a full Git object name")]
      [(not (build-mkdir-ok-owned? (string.copy target-dir)))
        (Err
          (str_cat.str-cat
            "build: failed to create root compiler identity directory "
            target-dir))]
      [(not (build-mkdir-ok-owned? (string.copy identity-dir)))
        (Err
          (str_cat.str-cat
            "build: failed to create root compiler identity directory "
            identity-dir))]
      [else
        (let
          [_
            (try
              (build_run_core.source-tool-write-file
                identity-path
                (string.copy identity)
                "build: failed to write root compiler identity"))]
          [_
            (try
              (build_run_core.source-tool-write-file
                (load.compiler-load-join-root-path identity-dir "tree-hash.txt")
                tree
                "build: failed to write root compiler tree identity"))]
          (Ok identity))])))

(define (build-package-compile-context
  [manifest-dir : (& str)]
  [manifest : (& manifest load.CompilerPkgManifest)])
  (:cold) : BuildPackageCompileContext
  (if (build-package-root-compiler? manifest-dir manifest)
    (match (build-package-refresh-root-compiler-identity manifest-dir)
      [(Err message) (BuildPackageCompileContext true message)]
      [(Ok _) (BuildPackageCompileContext true "")])
    (BuildPackageCompileContext false "")))

(define (build-package-compile-cfgs
  [target : be_state.CompilerBackendTarget]
  [root-compiler : bool]
  [cfg-names : (& cfg-names cli_svec.Vec)]
  [debug? : bool])
  (:cold) : sym_i64_env.SymI64Env
  (let
    [cfgs : sym_i64_env.SymI64Env
      (compiler_driver_core.compiler-driver-target-cfgs-with-debug
        target
        (target_cfg.compiler-target-user-cfgs cfg-names)
        debug?)]
    (if root-compiler
      (compiler_parse_core.compiler-cfg-enable
        (compiler_parse_core.compiler-cfg-enable cfgs "compiler-build-identity")
        "compiler-surface-producer")
      cfgs)))

;; Package lowering names declarations by owned `<package>/...` paths and the
;; entry `main` by none. Report the declaring file as `check` does.
(define (build-package-diagnostic-physical-path
  [source : (& test_cli_core.TlTestDiagnosticSource)]
  [path : String])
  (:cold) : String
  ;; An empty label path names the primary file; keep it empty.
  (if (string.eq (& path) "")
    path
    (compiler_driver_core.compiler-driver-diagnostic-physical-path
      path
      (& source.paths))))

(define (build-package-diagnostic-physical
  [entry-path : String]
  [source : (& test_cli_core.TlTestDiagnosticSource)]
  [diag : compiler_diagnostic.CompilerDiagnostic])
  (:cold) : compiler_diagnostic.CompilerDiagnostic
  (let
    [fallback : compiler_diagnostic.CompilerDiagnostic
      (compiler_diagnostic.compiler-diagnostic-with-fallback-path
        diag
        entry-path)]
    [located : compiler_diagnostic.CompilerDiagnostic
      (compiler_diagnostic.compiler-diagnostic-with-path
        (& fallback)
        (&
          (build-package-diagnostic-physical-path
            source
            (compiler_diagnostic.compiler-diagnostic-path (& fallback)))))]
    [labels : compiler_diagnostic.CompilerDiagnosticLabelList
      (compiler_diagnostic.compiler-diagnostic-secondary-spans (& located))]
    [count : i64
      (compiler_diagnostic.compiler-diagnostic-label-list-count (& labels))]
    [mapped : compiler_diagnostic.CompilerDiagnosticLabelList
      (compiler_diagnostic.compiler-diagnostic-label-list-empty)]
    ;; Prepend from the last label to keep the established order.
    (for [index (iterator.range 0 count)]
      (let
        [entry : compiler_diagnostic.CompilerDiagnosticLabel
          (compiler_diagnostic.compiler-diagnostic-label-list-get
            (& labels)
            (- count (+ index 1)))]
        (set!
          mapped
          (compiler_diagnostic.compiler-diagnostic-label-list-prepend
            (compiler_diagnostic.CompilerDiagnosticLabel
              (compiler_diagnostic.CompilerDiagnosticSpan
                (build-package-diagnostic-physical-path
                  source
                  (compiler_diagnostic.compiler-diagnostic-span-path
                    (& entry.span)))
                entry.span.start-line
                entry.span.start-col
                entry.span.end-line
                entry.span.end-col)
              entry.label
              entry.macro-name)
            mapped))))
    (compiler_diagnostic.CompilerDiagnostic
      (compiler_diagnostic.compiler-diagnostic-message (& located))
      (compiler_diagnostic.compiler-diagnostic-level (& located))
      (compiler_diagnostic.compiler-diagnostic-code (& located))
      (compiler_diagnostic.compiler-diagnostic-category (& located))
      (compiler_diagnostic.compiler-diagnostic-primary-span (& located))
      (compiler_diagnostic.compiler-diagnostic-help (& located))
      mapped
      (compiler_diagnostic.compiler-diagnostic-notes (& located))
      (compiler_diagnostic.compiler-diagnostic-fixes (& located)))))

(define (build-package-link-assembly
  [tools : (& native_tools.SourceToolBindings)]
  [debug? : bool]
  [kind : load.CompilerPkgKind]
  [name : (& str)]
  [target : be_state.CompilerBackendTarget]
  [asm-path : (& str)]
  [obj-path : (& str)]
  [artifact-path : (& str)]
  [link-inputs : build_run_core.SourceToolLinkInputs]
  [pdb-name : String]
  [external-fallback : (&mut bool)]
  [cancel : (& build_run_core.SourceToolCancel)])
  (:cold) : build_run_core.SourceToolCommandStatus
  (match kind
    [(CompilerPkgKindBin)
      (build_run_core.source-tool-assemble-and-link
        tools
        target
        (string.copy asm-path)
        (string.copy obj-path)
        (string.copy artifact-path)
        link-inputs
        debug?
        pdb-name
        external-fallback
        cancel)]
    [(CompilerPkgKindLib)
      (build_run_core.source-tool-assemble-and-archive
        target
        (build_run_core.source-tool-archive-member-name
          (&
            (str_cat.str-cat
              "package_"
              (tli_extract.tli-partition-sanitize-module-filename name)))
          target)
        (string.copy asm-path)
        (string.copy obj-path)
        (string.copy artifact-path))]))

(define (build-package-pdb-path [artifact-path : (& str)])
  (:cold) : String
  (build_run_core.source-tool-pdb-path artifact-path))

;; The staged image links as `r.exe`; its RSDS record names the published PDB.
(define (build-package-pdb-name [artifact-path : (& str)])
  (:cold) : String
  (fs.basename (& (build-package-pdb-path artifact-path))))

(define (build-package-graph-node-artifact-paths
  [node : (& BuildPackageGraphNode)]
  [profile : pkg_profile.PackageProfile]
  [target : be_state.CompilerBackendTarget])
  (:cold) : BuildPackageArtifactPaths
  (let
    [manifest-path : String (string.copy (& node.manifest-path))]
    [manifest : load.CompilerPkgManifest
      (owned_view.compiler-owned-reference-shared-view (& node.manifest))]
    [manifest-dir : String (load.compiler-load-dirname manifest-path)]
    (build-package-artifact-paths
      (& manifest-dir)
      (& manifest.name)
      manifest.kind
      profile
      target)))

(define (build-package-validate-graph-checkouts-from
  [nodes : (& BuildPackageGraphNodeVec)])
  (:cold) : ResultBuildPackageString
  (for [index (iterator.range 0 (build-package-graph-node-vec-len nodes))]
    (let
      [_
        (try
          (build-package-validate-graph-node-checkout
            (& (build-package-graph-node-vec-at nodes index))))]
      unit))
  (Ok ""))

;; The dependency section of a binary's link (#6982): every direct
;; dependency's static archive, and the native requirements its `(link ...)`
;; section declares for `target`, anchored at that dependency's manifest.
;; Libraries, search paths and archives merge once; raw arguments stay with
;; each package (source-tool-link-inputs-merge-with).
(defenum ResultBuildPackageLinkInputs
  (:must-use)
  (Ok build_run_core.SourceToolLinkInputs)
  (Err BuildPackageFailure))

(define (build-package-graph-link-inputs
  [force-source? : bool]
  [production-only? : bool]
  [nodes : (& BuildPackageGraphNodeVec)]
  [profile : pkg_profile.PackageProfile]
  [target : be_state.CompilerBackendTarget])
  (:cold) : ResultBuildPackageLinkInputs
  (let
    [index : i64 (- (build-package-graph-node-vec-len nodes) 1)]
    [out : build_run_core.SourceToolLinkInputs
      (build_run_core.source-tool-link-inputs-empty)]
    (while (>= index 0)
      (let
        [node : BuildPackageGraphNode
          (build-package-graph-node-vec-at nodes index)]
        [owner : String
          (build_run_core.build-package-link-owner
            (& node.manifest.name)
            (& node.manifest-path))]
        [archive : String
          (build-package-runtime-artifact-path
            (&
              (build-package-graph-node-artifact-paths (& node) profile target)))]
        ;; Validation-only nodes never reach the production link.
        (when
          (or node.production (not production-only?))
          (match (& node.provenance)
            [(Local) unit]
            [(Fetched _ checkout-root _)
              (match (build-package-validate-fetched-native-link
                checkout-root
                (& node.manifest))
                [(Err failure) (return (Err failure))]
                [(Ok _) unit])])
          (set!
            out
            (let
              [manifest-inputs : build_run_core.SourceToolLinkInputs
                (build_run_core.build-package-manifest-link-inputs
                  (& node.manifest.link)
                  (&
                    (load.compiler-load-dirname
                      (owned_view.compiler-owned-shared-view node.manifest-path)))
                  (& owner)
                  target)]
              [node-inputs : build_run_core.SourceToolLinkInputs
                (if force-source?
                  manifest-inputs
                  (build_run_core.source-tool-link-inputs-merge-with
                    (&
                      (build_run_core.source-tool-link-inputs-add-origin
                        (build_run_core.source-tool-link-inputs-from-archives
                          (process.args-single
                            (owned_view.compiler-owned-shared-view archive)))
                        "archive"
                        archive
                        (& owner)))
                    (& manifest-inputs)
                    true))]
              (build_run_core.source-tool-link-inputs-merge-with
                (& out)
                (& node-inputs)
                false))))
        (-= index 1)))
    (Ok out)))

;; A binary's whole native link plan: the root manifest's `(link ...)` inputs,
;; then its `extern` link metadata, then the dependency section. The dependency
;; section keeps each package's raw arguments.
(define (build-package-effective-link-inputs
  [manifest-inputs : (& build_run_core.SourceToolLinkInputs)]
  [metadata-inputs : (& build_run_core.SourceToolLinkInputs)]
  [dep-inputs : (& build_run_core.SourceToolLinkInputs)])
  (:cold) : build_run_core.SourceToolLinkInputs
  (build_run_core.clone-source-tool-link-inputs
    (&
      (build_run_core.source-tool-link-inputs-merge-with
        (&
          (build_run_core.source-tool-link-inputs-merge-with
            (& (build_run_core.clone-source-tool-link-inputs manifest-inputs))
            metadata-inputs
            true))
        (& (build_run_core.clone-source-tool-link-inputs dep-inputs))
        false))))

(define (build-package-catalog-dep-root
  [manifest-dir : (& str)]
  [dep : load.CompilerPkgDep])
  (:cold) : String
  (load.compiler-load-canonical-path
    (&
      (if (load.compiler-load-absolute-path? dep.path)
        dep.path
        (load.compiler-load-join-root-path
          (string.copy manifest-dir)
          (owned_view.compiler-owned-shared-view dep.path))))))

(define (build-package-catalog-deps-contain-root?
  [deps : (& deps load.CompilerPkgDepList)]
  [count : i64]
  [manifest-dir : (& str)]
  [root : (& root str)])
  (:cold) : bool
  (let
    [found : bool false]
    (for [index (iterator.range 0 count)]
      (if (string.eq
        (build-package-catalog-dep-root
          manifest-dir
          (load.compiler-pkg-dep-list-at deps index))
        root)
        (set! found true)
        unit))
    found))

(define (build-package-graph-catalog-deps
  [nodes : (& BuildPackageGraphNodeVec)]
  [manifest-dir : String]
  [direct-deps : load.CompilerPkgDepList])
  (:cold) : load.CompilerPkgDepList
  (let
    [count : i64 (build-package-graph-node-vec-len nodes)]
    [direct-count : i64 (load.compiler-pkg-dep-list-count (& direct-deps))]
    [deps : load.CompilerPkgDepList direct-deps]
    (for [index (iterator.range 0 count)]
      (let
        [node : BuildPackageGraphNode
          (build-package-graph-node-vec-at nodes index)]
        [root : String
          (load.compiler-load-canonical-path
            (& (load.compiler-load-dirname node.manifest-path)))]
        ;; Graph construction already canonicalizes and deduplicates node
        ;; roots. Only direct manifest requests need comparison here so
        ;; their aliases and duplicate request telemetry stay intact.
        ;; Validation-only nodes never enter a production catalog.
        (if (or
          (not node.production)
          (build-package-catalog-deps-contain-root?
            deps
            direct-count
            (& manifest-dir)
            root))
          unit
          (set!
            deps
            (load.compiler-pkg-dep-list-push
              (& deps)
              (load.CompilerPkgDep
                node.manifest.name
                root
                (package_dep_core.package-dep-activation-default)))))))
    deps))

(define (build-package-tlci-owner-stdlib-path?
  [owner : (& str)]
  [path : (& path str)])
  (:cold) : bool
  (if (= (string.string-length owner) 0)
    false
    (let
      [prefix : String (str_cat.str-cat-scoped owner "/stdlib/")]
      [prefix-len : i64 (string.string-length prefix)]
      (and
        (>= (string.string-length path) prefix-len)
        (string.eq (string.substring path 0 prefix-len) prefix)))))

(define (build-package-tlci-stdlib-path?
  [owner : (& str)]
  [path : (& path str)])
  (:cold) : bool
  (or
    (load.compiler-load-stdlib-import? path)
    (build-package-tlci-owner-stdlib-path? owner path)))

(define (build-package-tlci-metadata
  [manifest : (& manifest load.CompilerPkgManifest)]
  [callables : tlci.TlciSpmdCallables])
  (:cold) : tlci.TlciMetadata
  (if (= (tlci.tlci-spmd-callables-len callables) 0)
    (tlci.tlci-make-metadata
      "v1"
      (string.copy (& manifest.name))
      (string.copy (& manifest.version)))
    (tlci.tlci-make-metadata-v2
      (string.copy (& manifest.name))
      (string.copy (& manifest.version))
      callables)))

(defstruct BuildPackageTlciCallableCollector
  (items tlci.TlciSpmdCallables)
  (error String))

;; Ordered insert that drops an exact duplicate. Rebuild the consumed input
;; into one right-sized dense sequence at the located slot.
(define (build-package-tlci-specialization-insert
  [item : tlci.TlciSpmdSpecialization]
  [items : tlci.TlciSpmdSpecializations])
  (:cold) : tlci.TlciSpmdSpecializations
  (let
    [count : i64 (tlci.tlci-spmd-specializations-len items)]
    [position : i64 count]
    [scan : i64 0]
    [duplicate : bool false]
    (while (< scan count)
      (let
        [order : i64
          (tlci.tlci-spmd-specialization-compare
            item
            (& (tlci.tlci-spmd-specializations-ref items scan)))]
        (cond
          [(= order 0)
            (set! duplicate true)
            (set! scan count)]
          [(< order 0)
            (set! position scan)
            (set! scan count)]
          [else (+= scan 1)])))
    (if duplicate
      items
      (let
        [dst : tlci.TlciSpmdSpecializations
          (tlci.tlci-spmd-specializations-with-capacity (+ count 1))]
        [cursor : i64 0]
        (while (< cursor position)
          (tlci.tlci-spmd-specializations-push!
            (&mut dst)
            (& (tlci.tlci-spmd-specializations-ref items cursor)))
          (+= cursor 1))
        (tlci.tlci-spmd-specializations-push! (&mut dst) (& item))
        (while (< cursor count)
          (tlci.tlci-spmd-specializations-push!
            (&mut dst)
            (& (tlci.tlci-spmd-specializations-ref items cursor)))
          (+= cursor 1))
        dst))))

(define (build-package-tlci-callable-insert
  [item : tlci.TlciSpmdCallable]
  [items : tlci.TlciSpmdCallables])
  (:cold) : tlci.TlciSpmdCallables
  (let
    [count : i64 (tlci.tlci-spmd-callables-len items)]
    [position : i64 count]
    [scan : i64 0]
    [dst : tlci.TlciSpmdCallables
      (tlci.tlci-spmd-callables-with-capacity (+ count 1))]
    [cursor : i64 0]
    (while (< scan count)
      (if (<
        (tlci.tlci-spmd-callable-compare
          item
          (& (tlci.tlci-spmd-callables-ref items scan)))
        0)
        (begin
          (set! position scan)
          (set! scan count))
        (+= scan 1)))
    (while (< cursor position)
      (tlci.tlci-spmd-callables-push!
        (&mut dst)
        (& (tlci.tlci-spmd-callables-ref items cursor)))
      (+= cursor 1))
    (tlci.tlci-spmd-callables-push! (&mut dst) (& item))
    (while (< cursor count)
      (tlci.tlci-spmd-callables-push!
        (&mut dst)
        (& (tlci.tlci-spmd-callables-ref items cursor)))
      (+= cursor 1))
    dst))

;; :spmd-callable private ABI v1 defines scalar and avx512 package helpers;
;; sse2 packages emit and advertise the scalar helper while vectorizing other
;; loops with SSE2.
(define (build-package-tlci-backend [mode : be_state.CompilerBackendMode])
  (:cold) : ir.CompilerIrSpmdBackend
  (match mode
    [(Scalar) Scalar]
    [(Sse2) Scalar]
    [(Avx2) Avx2]
    [(Avx512) Avx512]))

(define (build-package-tlci-specializations-at
  [package-name : (& str)]
  [canonical-name : String]
  [signature : String]
  [ret : (& ast.AstType)]
  [items : (& items ast.AstSpmdSpecializationList)]
  [index : i64]
  [limit : i64]
  [spmd-backend : ir.CompilerIrSpmdBackend]
  [out : tlci.TlciSpmdSpecializations])
  (:cold) : tlci.TlciSpmdSpecializations
  (if (or
    (>= index limit)
    (>= index (ast.ast-spmd-specialization-list-len items)))
    out
    (let
      [fallback : ast.AstSpmdSpecialization
        (ast.AstSpmdSpecialization
          2
          (box (ast.ast-spmd-param-class-list-new))
          Unit
          -1)]
      [specialization : ast.AstSpmdSpecialization
        (ast.ast-spmd-specialization-list-get items index fallback)]
      [classes : ast.AstSpmdParamClassList
        (owned_view.compiler-owned-box-shared-view specialization.args)]
      [args : String (lower.lower-spmd-ast-param-classes-code classes)]
      [result : String
        (lower.lower-spmd-ast-result-class-code specialization.result)]
      [lanes : i64
        (match spmd-backend
          [(Scalar) 1]
          [_ specialization.lanes])]
      [index-param : i64 specialization.index-param]
      [logical-symbol : String
        (lower.lower-spmd-package-symbol
          (string.copy package-name)
          (owned_view.compiler-owned-shared-view canonical-name)
          (owned_view.compiler-owned-shared-view signature)
          (owned_view.compiler-owned-reference-shared-view ret)
          spmd-backend
          lanes
          (owned_view.compiler-owned-shared-view args)
          (owned_view.compiler-owned-shared-view result)
          index-param)]
      [logical-symbol-id : i64
        (ci.intern-generated-canonical-name logical-symbol)]
      [item : tlci.TlciSpmdSpecialization
        (tlci.tlci-make-spmd-specialization
          "spmd-call-v1"
          (lower.lower-spmd-package-backend-name spmd-backend)
          lanes
          args
          result
          index-param
          (be_state.compiler-backend-user-symbol-id logical-symbol-id))]
      (build-package-tlci-specializations-at
        package-name
        canonical-name
        signature
        ret
        items
        (+ index 1)
        limit
        spmd-backend
        (build-package-tlci-specialization-insert item out)))))

(define (build-package-tlci-callable
  [package-name : (& str)]
  [module : String]
  [name : i64]
  [params : (& ast.AstParamList)]
  [ret : (& ast.AstType)]
  [specializations : ast.AstSpmdSpecializationList]
  [mode : be_state.CompilerBackendMode])
  (:cold) : tlci.TlciSpmdCallable
  (let
    [canonical-name : String
      (csym.compiler-symbol-module-key
        (if (= (string.string-length module) 0)
          (string.copy package-name)
          module)
        (ci.intern-str name))]
    [signature : String (lower.lower-spmd-source-signature params ret)]
    [spmd-backend : ir.CompilerIrSpmdBackend (build-package-tlci-backend mode)]
    [count : i64 (ast.ast-spmd-specialization-list-len (& specializations))]
    (tlci.tlci-make-spmd-callable
      (owned_view.compiler-owned-shared-view canonical-name)
      (owned_view.compiler-owned-shared-view signature)
      (build-package-tlci-specializations-at
        package-name
        canonical-name
        signature
        ret
        (& specializations)
        0
        count
        spmd-backend
        (tlci.tlci-spmd-specializations-empty)))))

(define (build-package-tlci-effective-module
  [module : (& str)]
  [package-name : (& str)]
  [manifest-dir : (& str)]
  [stdlib-roots : (& cli_svec.Vec)]
  [decl-path : (& str)])
  (:cold) : String
  (if (> (string.string-length module) 0)
    (string.copy module)
    (let
      [owned : String
        (load.compiler-load-package-owned-path
          (string.copy package-name)
          manifest-dir
          stdlib-roots
          (string.copy decl-path))]
      [canonical : String
        (load.compiler-load-canonical-module-id-from-path (& owned))]
      (if (> (string.string-length (& canonical)) 0)
        canonical
        (string.copy package-name)))))

(define (build-package-tlci-collect-decl-callable
  [decl : (& ast.AstDecl)]
  [owned-path : String]
  [module : (& str)]
  [package-name : (& str)]
  [manifest-dir : (& str)]
  [stdlib-roots : (& cli_svec.Vec)]
  [mode : be_state.CompilerBackendMode]
  [collector : BuildPackageTlciCallableCollector])
  (:cold) : BuildPackageTlciCallableCollector
  (match decl
    [(DefFn decl-meta name params ret _ metadata)
      (if (= (string.string-length owned-path) 0)
        collector
        (match (ast.ast-fn-metadata-spmd-callable (& metadata))
          [(No) collector]
          [(Callable specializations)
            (if (match mode
              [(Avx2) true]
              [_ false])
              (begin
                (set!
                  collector.error
                  "build: :spmd-callable is not supported with --backend-mode avx2")
                collector)
              (let
                [eff-mod : String
                  (build-package-tlci-effective-module
                    module
                    package-name
                    manifest-dir
                    stdlib-roots
                    (& owned-path))]
                (set!
                  collector.items
                  (build-package-tlci-callable-insert
                    (build-package-tlci-callable
                      package-name
                      eff-mod
                      name
                      (& params)
                      (& ret)
                      specializations
                      mode)
                    collector.items))
                collector))]))]
    [(Unsafe inner-box)
      (build-package-tlci-collect-decl-callable
        inner-box
        owned-path
        module
        package-name
        manifest-dir
        stdlib-roots
        mode
        collector)]
    [_ collector]))

(define (build-package-tlci-push-macro-name!
  [out : (&mut out cli_svec.Vec)]
  [name : (& str)])
  (:cold) : bool
  (let
    [index : i64 0]
    [present : bool false]
    (while (and (not present) (< index (cli_svec.len out)))
      (if (string.eq (cli_svec.get out index "") name)
        (set! present true)
        (+= index 1)))
    (if present
      false
      (begin
        (cli_svec.push-ref! out (string.copy name))
        true))))

(defstruct BuildPackageTlciMacroCollector
  (names (__tl_dyn-array String))
  (captures compiler_tlci_native_producer.TlciNativeMacroCaptures))

(define (build-package-tlci-sort-macro-catalog!
  [catalog : (&mut catalog (__tl_dyn-array String))])
  (:cold) : unit
  (let
    [count : i64 (array-length catalog)]
    (for [index (iterator.range 1 count)]
      (let
        [value : String (string.copy (array-ref catalog index))]
        [slot : i64 index]
        (while (if (> slot 0)
          (package_source_core.package-source-string-less?
            (string.copy value)
            (string.copy (array-ref catalog (- slot 1))))
          false)
          (set!
            (array-ref catalog slot)
            (string.copy (array-ref catalog (- slot 1))))
          (-= slot 1))
        (set! (array-ref catalog slot) value)))))

(define (build-package-tlci-finish-macro-collector
  [names : (&mut names cli_svec.Vec)]
  [captures : compiler_tlci_native_producer.TlciNativeMacroCaptures])
  (:cold) : BuildPackageTlciMacroCollector
  (let
    [count : i64 (cli_svec.len names)]
    [catalog (__tl_make-array String count)]
    (for [index (iterator.range 0 count)]
      (set! (array-ref catalog index) (cli_svec.get names index "")))
    (build-package-tlci-sort-macro-catalog! (&mut catalog))
    (BuildPackageTlciMacroCollector catalog captures)))

(define (build-package-tlci-collect-decl-macro!
  [context : (& context compiler_tlci_native_producer.TlciNativeSourceContext)]
  [decl : ast.AstDecl]
  [owned-path : String]
  [module : (& str)]
  [package-name : (& str)]
  [manifest-dir : (& str)]
  [stdlib-roots : (& cli_svec.Vec)]
  [owned-sources : (& owned-sources build_string_i64_map.Map)]
  [out : (&mut out cli_svec.Vec)]
  [captures
    : (&mut captures compiler_tlci_native_producer.TlciNativeMacroCaptures)])
  (:cold) : unit
  (match decl
    [(DefMacro decl-meta name params ret body)
      (if (= (string.string-length owned-path) 0)
        unit
        (let
          [eff-mod : String
            (build-package-tlci-effective-module
              module
              package-name
              manifest-dir
              stdlib-roots
              (& owned-path))]
          [identity : String
            (csym.compiler-symbol-module-key
              eff-mod
              (ci.intern-compat-state-str context.intern-state name))]
          (when
            (build-package-tlci-push-macro-name! out (& identity))
            (compiler_tlci_native_producer.tlci-native-macro-captures-push!
              captures
              (compiler_tlci_native_producer.TlciNativeMacroCapture
                identity
                params
                (compiler_tlci_native_producer.embedded-native-macro-result-kind
                  context
                  ret)
                body)))))]
    [(Unsafe inner-box)
      (build-package-tlci-collect-decl-macro!
        context
        (deref inner-box)
        owned-path
        module
        package-name
        manifest-dir
        stdlib-roots
        owned-sources
        out
        captures)]
    [(ModuleBody nested-module body-box)
      (build-package-tlci-collect-macros-into!
        context
        (& (deref body-box))
        (ast.ast-decl-path-list-new)
        owned-path
        (ci.intern-compat-state-str context.intern-state nested-module)
        package-name
        manifest-dir
        stdlib-roots
        owned-sources
        out
        captures)]
    [_ unit]))

(define (build-package-tlci-source-map [sources : (& sources cli_svec.Vec)])
  (:cold) : build_string_i64_map.Map
  (let
    [out : build_string_i64_map.Map
      (build_string_i64_map.with-capacity (+ (* (cli_svec.len sources) 2) 4))]
    (for [index (iterator.range 0 (cli_svec.len sources))]
      (build_string_i64_map.insert-ref!
        (&mut out)
        (load.compiler-load-canonical-path (& (cli_svec.get sources index "")))
        1))
    out))

(define (build-package-tlci-source-owned?
  [owned-sources : (& owned-sources build_string_i64_map.Map)]
  [path : (& path str)])
  (:cold) : bool
  (match (build_string_i64_map.get
    owned-sources
    (load.compiler-load-canonical-path path))
    [(LookupFound _) true]
    [(LookupMissing) false]))

(define (build-package-tlci-collect-macros-into!
  [context : (& context compiler_tlci_native_producer.TlciNativeSourceContext)]
  [decls : (& ast.AstDeclList)]
  [paths : ast.AstDeclPathList]
  [fallback-path : String]
  [initial-module : String]
  [package-name : (& str)]
  [manifest-dir : (& str)]
  [stdlib-roots : (& cli_svec.Vec)]
  [owned-sources : (& owned-sources build_string_i64_map.Map)]
  [out : (&mut out cli_svec.Vec)]
  [captures
    : (&mut captures compiler_tlci_native_producer.TlciNativeMacroCaptures)])
  (:cold) : unit
  (let
    [decl-cursor : ast.AstDeclList
      (owned_view.compiler-owned-reference-shared-view decls)]
    [path-cursor : ast.AstDeclPathList paths]
    [module : String initial-module]
    [done : bool false]
    (while (not done)
      (match (ast.ast-decl-list-step decl-cursor)
        [(Nil) (set! done true)]
        [(Cons decl rest)
          (let
            [decl-path : String
              (match (ast.ast-decl-path-list-step path-cursor)
                [(Nil) (owned_view.compiler-owned-shared-view fallback-path)]
                [(Cons path _) path])]
            [owned-path : String
              (if (build-package-tlci-source-owned? owned-sources decl-path)
                decl-path
                "")]
            (match (owned_view.compiler-owned-shared-view decl)
              [(Module name)
                (set!
                  module
                  (ci.intern-compat-state-str context.intern-state name))]
              [_
                (build-package-tlci-collect-decl-macro!
                  context
                  decl
                  owned-path
                  (& module)
                  package-name
                  manifest-dir
                  stdlib-roots
                  owned-sources
                  out
                  captures)])
            (set! decl-cursor rest)
            (match (ast.ast-decl-path-list-step path-cursor)
              [(Nil) unit]
              [(Cons _ path-rest) (set! path-cursor path-rest)]))]))))

(define (build-package-tlci-macro-collector
  [context : (& context compiler_tlci_native_producer.TlciNativeSourceContext)]
  [manifest-dir : (& str)]
  [sources : (& cli_svec.Vec)]
  [manifest : (& manifest load.CompilerPkgManifest)]
  [stdlib-roots : (& cli_svec.Vec)]
  [decls : (& ast.AstDeclList)]
  [paths : ast.AstDeclPathList])
  (:cold) : BuildPackageTlciMacroCollector
  (let
    [out : cli_svec.Vec (cli_svec.new)]
    [captures : compiler_tlci_native_producer.TlciNativeMacroCaptures
      (compiler_tlci_native_producer.tlci-native-macro-captures-new)]
    [owned-sources : build_string_i64_map.Map
      (build-package-tlci-source-map sources)]
    (build-package-tlci-collect-macros-into!
      context
      decls
      paths
      ""
      ""
      (& manifest.name)
      manifest-dir
      stdlib-roots
      owned-sources
      (&mut out)
      (&mut captures))
    (build-package-tlci-finish-macro-collector (&mut out) captures)))

(define (build-package-tlci-collect-callables-into!
  [decls : (& ast.AstDeclList)]
  [paths : (& ast.AstDeclPathList)]
  [fallback-path : String]
  [initial-module : String]
  [package-name : (& str)]
  [manifest-dir : (& str)]
  [stdlib-roots : (& cli_svec.Vec)]
  [mode : be_state.CompilerBackendMode]
  [owned-sources : (& owned-sources build_string_i64_map.Map)]
  [collector : BuildPackageTlciCallableCollector])
  (:cold) : BuildPackageTlciCallableCollector
  (let
    [decl-cursor : ast.AstDeclList
      (owned_view.compiler-owned-reference-shared-view decls)]
    [path-cursor : ast.AstDeclPathList
      (owned_view.compiler-owned-reference-shared-view paths)]
    [module : String initial-module]
    [done : bool false]
    [current : BuildPackageTlciCallableCollector collector]
    (while (and (not done) (= (string.string-length current.error) 0))
      (match (ast.ast-decl-list-step decl-cursor)
        [(Nil) (set! done true)]
        [(Cons decl rest)
          (let
            [decl-path : String
              (match (ast.ast-decl-path-list-step path-cursor)
                [(Nil) (owned_view.compiler-owned-shared-view fallback-path)]
                [(Cons path _) path])]
            [owned-path : String
              (if (build-package-tlci-source-owned? owned-sources decl-path)
                decl-path
                "")]
            (match (owned_view.compiler-owned-shared-view decl)
              [(Module name) (set! module (ci.intern-str name))]
              [(ModuleBody nested-module body-box)
                (set!
                  current
                  (build-package-tlci-collect-callables-into!
                    (& (ast.ast-decl-list-box-shared-view body-box))
                    (& (ast.ast-decl-path-list-new))
                    owned-path
                    (ci.intern-str nested-module)
                    package-name
                    manifest-dir
                    stdlib-roots
                    mode
                    owned-sources
                    current))]
              [_
                (set!
                  current
                  (build-package-tlci-collect-decl-callable
                    (& decl)
                    owned-path
                    (& module)
                    package-name
                    manifest-dir
                    stdlib-roots
                    mode
                    current))])
            (set! decl-cursor rest)
            (match (ast.ast-decl-path-list-step path-cursor)
              [(Nil) unit]
              [(Cons _ path-rest) (set! path-cursor path-rest)]))]))
    current))

(define (build-package-tlci-callable-collector
  [manifest-dir : (& str)]
  [sources : (& cli_svec.Vec)]
  [manifest : (& manifest load.CompilerPkgManifest)]
  [stdlib-roots : (& cli_svec.Vec)]
  [mode : be_state.CompilerBackendMode]
  [decls : (& ast.AstDeclList)]
  [paths : (& ast.AstDeclPathList)])
  (:cold) : BuildPackageTlciCallableCollector
  (let
    [owned-sources : build_string_i64_map.Map
      (build-package-tlci-source-map sources)]
    (build-package-tlci-collect-callables-into!
      decls
      paths
      ""
      ""
      (& manifest.name)
      manifest-dir
      stdlib-roots
      mode
      owned-sources
      (BuildPackageTlciCallableCollector (tlci.tlci-spmd-callables-empty) ""))))

(define (build-package-tlci-image
  [metadata : tlci.TlciMetadata]
  [producer-identity : String]
  [rodata : (__tl_dyn-array u8)])
  (:cold) : tlci.TlciImage
  (tlci.TlciImage
    (tlci.tlci-build-host-platform)
    tlci.tlci-callback-abi-version
    producer-identity
    metadata
    rodata
    (tlci.tlci-empty-bytes)
    (tlci.tlci-empty-bytes)
    (tlci.tlci-empty-bytes)
    (tlci.tlci-empty-bytes)
    (tlci.tlci-empty-bytes)))

(defenum ResultBuildPackageTlciText
  (:must-use)
  (Ok String)
  (Err String))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-tlci-source-digest
    [manifest-path : (& str)]
    [manifest-dir : (& str)]
    [sources : (& cli_svec.Vec)]
    [producer-identity : (& str)]) : package_source_core.ResultPackageSourceDigest
    (if (not (tlci.tlci-producer-identity-valid? producer-identity))
      (Err "build: exact producer compiler identity is unavailable")
      (match (package_source_core.package-source-files-digest
        manifest-path
        manifest-dir
        sources)
        [(Err failure)
          (Err
            (str_cat.str-cat
              "build: failed to compute package source digest: "
              (package_source_core.package-source-render-digest-failure failure)))]
        [(Ok digest) (Ok digest)]))))

;; Only canonical text and owned catalog strings cross runtime lowering. Native
;; captures themselves contain AST pool indices and must remain inside capture.
(defenum ResultBuildPackageTlciExports
  (:must-use)
  (Ok String (__tl_dyn-array String) String bool)
  (Err String))

(define (clone-result-build-package-tlci-exports
  [value : (& value ResultBuildPackageTlciExports)])
  (:cold) : ResultBuildPackageTlciExports
  (match value
    [(Ok metadata names native-source has-spmd)
      (let
        [count : i64 (array-length names)]
        [dst : (__tl_dyn-array String) (__tl_make-array String count)]
        (for [index (iterator.range 0 count)]
          (set! (array-ref dst index) (string.copy (& (array-ref names index)))))
        (Ok (string.copy metadata) dst (string.copy native-source) has-spmd))]
    [(Err message) (Err (string.copy message))]))

(define (build-package-tlci-capture-exports
  [context : (& context compiler_tlci_native_producer.TlciNativeSourceContext)]
  [manifest : (& manifest load.CompilerPkgManifest)]
  [stdlib-roots : (& cli_svec.Vec)]
  [mode : be_state.CompilerBackendMode]
  [decls : (& ast.AstDeclList)]
  [paths : ast.AstDeclPathList]
  [manifest-dir : (& str)]
  [sources : (& cli_svec.Vec)])
  (:cold) : ResultBuildPackageTlciExports
  ;; The clone-out copies the native report strings before this arena ends.
  (with-scratch
    (unsafe
      (build-package-tlci-collect-exports
        context
        manifest
        stdlib-roots
        mode
        decls
        paths
        manifest-dir
        sources))))

(define (build-package-tlci-collect-exports
  [context : (& context compiler_tlci_native_producer.TlciNativeSourceContext)]
  [manifest : (& manifest load.CompilerPkgManifest)]
  [stdlib-roots : (& cli_svec.Vec)]
  [mode : be_state.CompilerBackendMode]
  [decls : (& ast.AstDeclList)]
  [paths : ast.AstDeclPathList]
  [manifest-dir : (& str)]
  [sources : (& cli_svec.Vec)])
  (:cold) : ResultBuildPackageTlciExports
  (let
    [collector : BuildPackageTlciCallableCollector
      (build-package-tlci-callable-collector
        manifest-dir
        sources
        manifest
        stdlib-roots
        mode
        decls
        (& paths))]
    [macro-collector : BuildPackageTlciMacroCollector
      (build-package-tlci-macro-collector
        context
        manifest-dir
        sources
        manifest
        stdlib-roots
        decls
        paths)]
    [names : (__tl_dyn-array String) macro-collector.names]
    [has-spmd : bool (> (tlci.tlci-spmd-callables-len (& collector.items)) 0)]
    (if (> (string.string-length collector.error) 0)
      (Err collector.error)
      (Ok
        (tlci.tlci-metadata-emit
          (& (build-package-tlci-metadata manifest collector.items)))
        (owned_view.compiler-owned-shared-view names)
        (if (= (array-length names) 0)
          ""
          (compiler_tlci_native_producer.embedded-native-source
            context
            names
            (& macro-collector.captures)))
        has-spmd))))

(defenum BuildPackageTlciEmitted
  (NoTlci)
  (SomeTlci String (Array u8 32))
  (Err String))

(define (build-package-bytes-sha256 [bytes : (& (__tl_dyn-array u8))])
  (:cold) : (Array u8 32)
  (let
    [st : sha256.Sha256State (sha256.new)]
    [n : i64 (array-length (deref bytes))]
    (when
      (> n 0)
      (unsafe
        (let
          [_ : sha256.Sha256UpdateResult
            (sha256.update-from-pointer!
              (&mut st)
              (ptr-cast (__tl_array-data (deref bytes)) : (Ptr u8))
              n)]
          unit)))
    (match (sha256.finalize! (&mut st))
      [(Sha256FinalizeOk digest) (sha256.digest-bytes (& digest))]
      [_ (make-array u8 32)])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-tlci-emit-optional
    [exports : ResultBuildPackageTlciExports]
    [producer-identity : String]
    [source-digest : i64])
    (:cold) : BuildPackageTlciEmitted
    (match exports
      [(Err message) (BuildPackageTlciEmitted.Err message)]
      [(Ok metadata-text names native-source has-spmd)
        (if (and (= (array-length names) 0) (not has-spmd))
          (BuildPackageTlciEmitted.NoTlci)
          (let
            [sections : (__tl_dyn-array tlci.TlciAuxSection)
              (__tl_make-array
                (tlci.tlci-package-source-binding-section source-digest))]
            (match (tlci.tlci-aux-pack-rodata
              (& (tlci.tlci-empty-bytes))
              sections)
              [(Err message)
                (BuildPackageTlciEmitted.Err
                  (str_cat.str-cat
                    "build: failed to pack package source binding: "
                    message))]
              [(Ok rodata)
                (if (= (array-length names) 0)
                  (match (tlci.tlci-metadata-parse (& metadata-text))
                    [(Err message)
                      (BuildPackageTlciEmitted.Err
                        (str_cat.str-cat
                          "build: captured package metadata rejected: "
                          message))]
                    [(Ok metadata)
                      (match (tlci.tlci-emit-image
                        (&
                          (build-package-tlci-image
                            metadata
                            producer-identity
                            rodata)))
                        [(Err message)
                          (BuildPackageTlciEmitted.Err
                            (str_cat.str-cat
                              "build: failed to emit package tlci: "
                              message))]
                        [(Ok bytes)
                          (let
                            [digest : (Array u8 32)
                              (build-package-bytes-sha256 (& bytes))]
                            (BuildPackageTlciEmitted.SomeTlci
                              (tlci.tlci-bytes->string
                                bytes
                                0
                                (array-length bytes))
                              digest))])])
                  (match (compiler_tlci_native_producer.embedded-native-emit-package-source
                    metadata-text
                    producer-identity
                    (cfg windows true false)
                    rodata
                    names
                    native-source)
                    [(Err message)
                      (BuildPackageTlciEmitted.Err
                        (str_cat.str-cat
                          "build: failed to emit package tlci: "
                          message))]
                    [(Ok bytes)
                      (let
                        [digest : (Array u8 32)
                          (build-package-bytes-sha256 (& bytes))]
                        (BuildPackageTlciEmitted.SomeTlci
                          (tlci.tlci-bytes->string bytes 0 (array-length bytes))
                          digest))]))])))])))

(define (build-package-runtime-fingerprint-path [artifact-path : (& str)])
  (:cold) : String
  (str_cat.str-cat-scoped artifact-path ".runtime-inputs"))

(define build-package-runtime-header : String
  "typelisp-package-runtime-inputs-v3\n")

;; A library root's graph contains exactly the active test dependencies.
;; Bind every alias, even when several share a node, and the fingerprints
;; just verified or published under the graph guards. They cover resolved
;; sources, TLI/TLCI, profile, target and force-source. An incomplete source
;; ledger has no input header and cannot support replay. Empty evidence
;; still permits a full preflight.
(define (build-package-validation-id
  [deps : (& load.CompilerPkgDeps)]
  [nodes : (& BuildPackageGraphNodeVec)]
  [profile : pkg_profile.PackageProfile]
  [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (let
    [state (sha256.new)]
    (when
      (= (load.compiler-pkg-dep-list-count (& deps.ordered)) 0)
      (return "validated"))
    ;; Self aliases have a binding but no separate node. The stamp also
    ;; authenticates the root inputs below.
    (for [i
      (iterator.range 0 (load.compiler-pkg-dep-list-count (& deps.ordered)))]
      (let
        [dep (load.compiler-pkg-dep-list-at (& deps.ordered) i)]
        [binding
          (str_cat.str-cat
            (build-package-transcript-field "alias" dep.alias)
            (build-package-transcript-field "path" dep.path))]
        (match (sha256.update! (&mut state) (byte_buf.str-as-bytes (& binding)))
          [(Sha256UpdateOk) unit]
          [_ (return "")])))
    (for [i (iterator.range 0 (build-package-graph-node-vec-len nodes))]
      (with-scratch
        (let
          [node (& (array-ref nodes.slots i))]
          [paths (build-package-graph-node-artifact-paths node profile target)]
          [path (build-package-runtime-fingerprint-path (& paths.runtime))]
          (match (load.compiler-load-try-read-disk-text (& path))
            [(ErrIoString _) (return "")]
            [(OkIoString text)
              (unless
                (string.is-string-prefix-at
                  (& text)
                  (& build-package-runtime-header)
                  0)
                (return ""))
              (let
                [input (build-package-transcript-field "inputs" text)]
                (match (sha256.update!
                  (&mut state)
                  (byte_buf.str-as-bytes (& input)))
                  [(Sha256UpdateOk) unit]
                  [_ (return "")]))]))))
    (match (sha256.finalize! (&mut state))
      [(Sha256FinalizeOk digest) (sha256.to-hex (& digest))]
      [(Sha256FinalizeErr _) ""])))

;; Authenticate preflight reads together with the root and resolved graph.
(define (build-package-validation-key [identity : (& str)] [reads : (& str)])
  (:cold) : String
  (when (string.eq identity "") (return ""))
  (let
    [inputs (str_cat.str-cat-scoped identity reads)]
    (match (sha256.digest (byte_buf.str-as-bytes (& inputs)))
      [(Sha256FinalizeOk digest) (sha256.to-hex (& digest))]
      [(Sha256FinalizeErr _) ""])))

;; The lint header, one length-delimited validation field (empty if
;; skipped or unprovable), then the check's findings.
(define (build-package-lint-stamp-path [artifact-path : (& str)])
  (:cold) : String
  (str_cat.str-cat-scoped artifact-path ".lint"))

;: The stamp text after the identities for `report`: none for a clean
;: check, which replays the same in either output mode; otherwise the
;: rendered warnings, or a marker that no fresh build can replay events.
(define (build-package-lint-stamp-findings
  [report : (& check_cli_core.SelfhostCheckLintReport)])
  (:cold) : String
  (cond
    [(= report.findings 0) ""]
    ;; Machine output emitted its findings as events and stores none.
    [(events.machine?) "\nevents\n"]
    [else (str_cat.str-cat "\nwarnings\n" (string.copy (& report.rendered)))]))

;; Return the position of the final newline of a length-prefixed field.
(define (build-package-transcript-field-end
  [text : (& str)]
  [space : i64]
  [colon : i64])
  (:cold) : i64
  (when (or (< space 0) (<= colon (+ space 1))) (return -1))
  (let
    [size
      (match (string.parse-i64
        (string.substring-view text (+ space 1) (- (- colon space) 1)))
        [(OkParseI64 value) value]
        [(ErrParseI64 _) -1])]
    (when
      (or (< size 0) (>= size (- (string.string-length text) (+ colon 1))))
      (return -1))
    (let
      [end (+ (+ colon 1) size)]
      (if (= (string.string-ref text end) '\n')
        end
        -1))))

(define (build-package-matching-source? [path : (& str)] [expected : (& str)])
  (:cold) : bool
  (with-scratch
    (match (load.compiler-load-try-read-file-text path)
      [(ErrIoString _) false]
      [(OkIoString text)
        (match (source_overlay.compiler-source-content-identity path (& text))
          [(Ok content) (string.eq (& content.sha256) expected)]
          [(Err _) false])])))

;; Production records the path in the field name. Validation records put
;; paths in the length-delimited value, so they can contain whitespace.
(define (build-package-transcript-sources-unchanged?
  [transcript : (& str)]
  [start : i64]
  [validation : bool])
  (:cold) : bool
  (let
    [prefix : String "resolved-source-sha256:"]
    [prefix-size : i64 (string.string-length (& prefix))]
    [total : i64 (string.string-length transcript)]
    [at : i64 start]
    ;; Each field is `name length:value` and a newline; a malformed one is
    ;; not fresh.
    (while (< at total)
      (let
        [space : i64 (string.index-of-byte transcript at (cast 32 : u8))]
        [colon : i64
          (string.index-of-byte transcript (+ space 1) (cast 58 : u8))]
        [end (build-package-transcript-field-end transcript space colon)]
        (when (< end 0) (return false))
        (let
          [name (string.substring-view transcript at (- space at))]
          [value
            (string.substring-view transcript (+ colon 1) (- end (+ colon 1)))]
          (cond
            [validation
              (unless
                (build-package-matching-source? value name)
                (return false))]
            [(string.is-string-prefix-at name (& prefix) 0)
              (unless
                (build-package-matching-source?
                  (string.substring-view
                    name
                    prefix-size
                    (- (string.string-length name) prefix-size))
                  value)
                (return false))]
            [else unit])
          (set! at (+ end 1)))))
    true))

(define (build-package-validation-matches?
  [identity : (& str)]
  [proof : (& str)])
  (:cold) : bool
  (let
    [size (string.string-length proof)]
    (when (< size 64) (return false))
    (let
      [reads (string.substring-view proof 64 (- size 64))]
      (and
        (string.eq
          (string.substring-view proof 0 64)
          (& (build-package-validation-key identity reads)))
        (build-package-transcript-sources-unchanged? reads 0 true)))))

;; What the lint stamp beside a library archive holds for the lint header
;; a build publishes: nothing it can replay, no findings, or warnings to
;; replay (never as machine events).
(defenum BuildPackageLintStamp
  (Unreplayable)
  (Clean)
  (Warnings String))

(define (build-package-lint-stamp
  [artifact-path : (& str)]
  [header : (& str)]
  [validate-tests : bool]
  [validation-id : (& str)])
  (:cold) : BuildPackageLintStamp
  (let
    [start : i64 (string.string-length header)]
    [marker : i64 (string.string-length "\nwarnings\n")]
    (when (= start 0) (return Clean))
    (match (load.compiler-load-try-read-file-text
      (& (build-package-lint-stamp-path artifact-path)))
      [(ErrIoString _) Unreplayable]
      [(OkIoString text)
        (let
          [total : i64 (string.string-length (& text))]
          [space (+ start (string.string-length "validation"))]
          [colon (string.index-of-byte (& text) space (cast ':' : u8))]
          [end (build-package-transcript-field-end (& text) space colon)]
          [size : i64 (+ end 1)]
          ;; An acquired library that skips validation can reuse a root's
          ;; stamp without resolving any of that library's test dependencies.
          (cond
            [(or
                (< end 0)
                (not (string.is-string-prefix-at (& text) header 0))
                (not (string.is-string-prefix-at (& text) "validation " start))
                (and
                  validate-tests
                  (not
                    (build-package-validation-matches?
                      validation-id
                      (string.substring-view
                        (& text)
                        (+ colon 1)
                        (- end (+ colon 1)))))))
              Unreplayable]
            [(= total size) Clean]
            [(and
                (not (events.machine?))
                (>= total (+ size marker))
                (string.eq
                  (string.substring-view (& text) size marker)
                  "\nwarnings\n"))
              (Warnings
                (string.substring
                  (& text)
                  (+ size marker)
                  (- total (+ size marker))))]
            [else Unreplayable]))])))

(define (build-package-file-regular? [path : (& str)])
  (:cold) : bool
  (match (build-package-artifact-file-state path)
    [(Clean) true]
    [_ false]))

(define (build-package-file-text-eq? [path : (& str)] [expected : (& str)])
  (:cold) : bool
  (if (not (build-package-file-regular? path))
    false
    (match (io.try-read-file path)
      [(OkIoBytes contents) (string.eq (byte_buf.to-string contents) expected)]
      [(ErrIoBytes _) false])))

(define (build-package-content-digest [bytes : (& bytes)])
  (:cold) : String
  (let
    [count (byte_buf.bytes-length bytes)]
    [a (package_source_core.package-source-binding-hash-u64 17 count)]
    [b (package_source_core.package-source-binding-hash-u64 97 count)]
    (for [i (iterator.range 0 count)]
      (let
        [v (cast (byte_buf.bytes-ref bytes i) : i64)]
        (set! a (package_source_core.package-source-binding-hash-byte a v))
        (set! b (package_source_core.package-source-binding-hash-byte b v))))
    (str_cat.str-cat
      (string.int->string count)
      ":"
      (string.int->string a)
      ":"
      (string.int->string b))))

(define (build-package-file-digest [path : (& path str)] [context : String])
  (:cold) : ResultBuildPackageFileDigest
  (match (io.try-read-file path)
    [(ErrIoBytes error)
      (Err (str_cat.str-cat context ": " (io.error-message error)))]
    [(OkIoBytes contents)
      (Ok (build-package-content-digest (byte_buf.as-bytes (& contents))))]))

(define (build-package-sampled-file-digest-text
  [size : i64]
  [first : (__tl_dyn-array u8)]
  [last : (__tl_dyn-array u8)])
  (:cold) : String
  (let
    [first-count : i64 (array-length first)]
    [last-count : i64 (array-length last)]
    [hash-a0 : i64
      (package_source_core.package-source-binding-hash-u64 17 size)]
    [hash-a1 : i64
      (package_source_core.package-source-binding-hash-bytes
        (package_source_core.package-source-binding-hash-u64
          hash-a0
          first-count)
        (& first))]
    [hash-a : i64
      (package_source_core.package-source-binding-hash-bytes
        (package_source_core.package-source-binding-hash-u64 hash-a1 last-count)
        (& last))]
    [hash-b0 : i64
      (package_source_core.package-source-binding-hash-u64 97 size)]
    [hash-b1 : i64
      (package_source_core.package-source-binding-hash-bytes
        (package_source_core.package-source-binding-hash-u64
          hash-b0
          first-count)
        (& first))]
    [hash-b : i64
      (package_source_core.package-source-binding-hash-bytes
        (package_source_core.package-source-binding-hash-u64 hash-b1 last-count)
        (& last))]
    (str_cat.str-cat
      (string.int->string size)
      ":"
      (string.int->string hash-a)
      ":"
      (string.int->string hash-b))))

(define (build-package-tool-file-digest
  [path : (& path str)]
  [context : String])
  (:cold) : ResultBuildPackageFileDigest
  (match (fs.try-file-metadata path)
    [(ErrFsMetadata error)
      (Err (str_cat.str-cat context ": " (io.error-message error)))]
    [(OkFsMetadata metadata)
      (let
        [size : i64 (fs.metadata-size metadata)]
        [sample-size : i64 65536]
        (match (io.file-open path (OpenRead))
          [(ErrIoFile error)
            (Err (str_cat.str-cat context ": " (io.error-message error)))]
          [(OkIoFile handle)
            (let
              [first : (__tl_dyn-array u8) (__tl_make-array u8 0)]
              [last : (__tl_dyn-array u8) (__tl_make-array u8 0)]
              [ok : bool true]
              [error-message : String ""]
              (match (io.file-read-chunk (& handle) sample-size)
                [(ErrIoRead error)
                  (set! ok false)
                  (set! error-message (io.error-message error))]
                [(OkIoRead read)
                  (set! first (byte_buf.to-array (io.file-read-bytes read)))])
              (if (and ok (> size sample-size))
                ;; This branch keeps the handle from file-open live until file-close below.
                (match (unsafe
                  (io.file-seek (& handle) (- size sample-size)))
                  [(ErrIoUnit _)
                    (set! ok false)
                    (set! error-message "seek failed")]
                  [(OkIoUnit)
                    (match (io.file-read-chunk (& handle) sample-size)
                      [(ErrIoRead error)
                        (set! ok false)
                        (set! error-message (io.error-message error))]
                      [(OkIoRead read)
                        (set!
                          last
                          (byte_buf.to-array (io.file-read-bytes read)))])])
                unit)
              (io.file-close handle)
              (if ok
                (Ok (build-package-sampled-file-digest-text size first last))
                (Err (str_cat.str-cat context ": " error-message))))]))]))

(define (build-package-transcript-field [name : String] [value : String])
  (:cold) : String
  (str_cat.str-cat
    name
    " "
    (string.int->string (string.string-length value))
    ":"
    value
    "\n"))

(define (build-package-command-args-transcript
  [args : process.ProcessStringList])
  (:cold) : String
  (let
    [count : i64 (process.args-count args)]
    [out : String
      (build-package-transcript-field "argc" (string.int->string count))]
    (for [index (iterator.range 0 count)]
      (set!
        out
        (str_cat.str-cat
          out
          (build-package-transcript-field "arg" (process.args-ref args index)))))
    out))

(define (build-package-environment-digest [items : (& process.ProcessEnvList)]) : String
  (let
    [count : i64 (process.env-count items)]
    [bytes : byte_buf.ByteBuf (byte_buf.new)]
    (for [index (iterator.range 0 count)]
      (set!
        bytes
        (byte_buf.append-string
          bytes
          (build-package-transcript-field
            "name"
            (process.env-name-ref items index))))
      (set!
        bytes
        (byte_buf.append-string
          bytes
          (build-package-transcript-field
            "value"
            (process.env-value-ref items index)))))
    (build-package-bytes-sha256-hex (& (byte_buf.to-array bytes)))))

(define (build-package-command-transcript
  [role : String]
  [command : (& process.ProcessCommand)])
  (:cold) : ResultBuildString
  (let
    [executable : String (process.command-executable command)]
    (if (not (build-package-file-regular? (& executable)))
      (Err
        (str_cat.str-cat
          "build: cannot fingerprint "
          role
          " executable "
          executable))
      (let
        [digest
          (try
            (build-package-tool-file-digest
              executable
              (str_cat.str-cat
                "build: cannot fingerprint "
                (owned_view.compiler-owned-shared-view role)
                " executable")))]
        (Ok
          (str_cat.str-cat
            (build-package-transcript-field "tool-role" role)
            (build-package-transcript-field "tool-path" executable)
            (build-package-transcript-field "tool-digest" digest)
            (build-package-command-args-transcript
              (process.command-argv command))
            (build-package-transcript-field
              "command-env-sha256"
              (build-package-environment-digest
                (& (process.command-env command))))))))))

(define (build-package-runtime-inherited-env-transcript
  [tools : (& native_tools.SourceToolBindings)])
  (:cold) : String
  (str_cat.str-cat
    (build-package-transcript-field
      "working-directory"
      (string.copy (& tools.cwd)))
    (build-package-transcript-field
      "inherited-env-sha256"
      (build-package-environment-digest (& tools.inherited-env)))))

(define (build-package-link-path-transcript [path : String])
  (:cold) : ResultBuildString
  (if (build-package-file-regular? (& path))
    (let
      [digest
        (try
          (build-package-file-digest
            path
            "build: cannot fingerprint native link input"))]
      (Ok
        (str_cat.str-cat
          (build-package-transcript-field "link-file-path" path)
          (build-package-transcript-field "link-file-digest" digest))))
    (Ok "")))

;; Digest every raw argument and dependency archive that names a file.
(define (build-package-link-raw-file-transcript
  [inputs : (& build_run_core.SourceToolLinkInputs)])
  (:cold) : ResultBuildString
  (let
    [args : process.ProcessStringList
      (process.args-append
        (build_run_core.source-tool-link-inputs-raw-args inputs)
        (build_run_core.source-tool-link-inputs-archives inputs))]
    [index : i64 0]
    [count : i64 (process.args-count args)]
    [out : String ""]
    [ok : bool true]
    [error : String ""]
    (while (and ok (< index count))
      (let
        [path : String (process.args-ref args index)]
        (match (build-package-link-path-transcript path)
          [(Err message)
            (set! ok false)
            (set! error message)]
          [(Ok text) (set! out (str_cat.str-cat out text))])
        (+= index 1)))
    (if ok
      (Ok out)
      (Err error))))

(define (build-package-link-library-candidate [dir : (& str)] [name : (& str)])
  (:cold) : String
  (if (= (string.string-length dir) 0)
    (string.copy name)
    (load.compiler-load-join-root-path (string.copy dir) (string.copy name))))

(define (build-package-link-library-file-transcript
  [target : be_state.CompilerBackendTarget]
  [dir : String]
  [library : (& str)])
  (:cold) : ResultBuildString
  (let
    [direct : String (build-package-link-library-candidate (& dir) library)]
    [first : String
      (build-package-link-library-candidate
        (& dir)
        (&
          (match target
            [(Linux) (str_cat.str-cat-scoped "lib" library ".a")]
            [(Windows) (str_cat.str-cat-scoped library ".lib")])))]
    [second : String
      (build-package-link-library-candidate
        (& dir)
        (&
          (match target
            [(Linux) (str_cat.str-cat-scoped "lib" library ".so")]
            [(Windows) ""])))]
    [direct-text (try (build-package-link-path-transcript direct))]
    [first-text (try (build-package-link-path-transcript first))]
    (if (= (string.string-length second) 0)
      (Ok (str_cat.str-cat direct-text first-text))
      (let
        [second-text (try (build-package-link-path-transcript second))]
        (Ok (str_cat.str-cat direct-text first-text second-text))))))

(define (build-package-link-library-files-transcript
  [target : be_state.CompilerBackendTarget]
  [inputs : (& build_run_core.SourceToolLinkInputs)])
  (:cold) : ResultBuildString
  (let
    [libraries : process.ProcessStringList
      (build_run_core.source-tool-link-inputs-libs inputs)]
    [dirs : process.ProcessStringList
      (build_run_core.source-tool-link-inputs-search-dirs inputs)]
    [library-index : i64 0]
    [library-count : i64 (process.args-count libraries)]
    [out : String ""]
    [ok : bool true]
    [error : String ""]
    (while (and ok (< library-index library-count))
      (let
        [library : String (process.args-ref libraries library-index)]
        [dir-index : i64 0]
        [dir-count : i64 (process.args-count dirs)]
        (if (= dir-count 0)
          (match (build-package-link-library-file-transcript
            target
            ""
            (& library))
            [(Err message)
              (set! ok false)
              (set! error message)]
            [(Ok text) (set! out (str_cat.str-cat out text))])
          (while (and ok (< dir-index dir-count))
            (match (build-package-link-library-file-transcript
              target
              (process.args-ref dirs dir-index)
              (& library))
              [(Err message)
                (set! ok false)
                (set! error message)]
              [(Ok text) (set! out (str_cat.str-cat out text))])
            (+= dir-index 1)))
        (+= library-index 1)))
    (if ok
      (Ok out)
      (Err error))))

(define (build-package-link-file-transcript
  [target : be_state.CompilerBackendTarget]
  [inputs : (& build_run_core.SourceToolLinkInputs)])
  (:cold) : ResultBuildString
  (let
    [raw-text (try (build-package-link-raw-file-transcript inputs))]
    [library-text
      (try (build-package-link-library-files-transcript target inputs))]
    (Ok
      (str_cat.str-cat
        raw-text
        library-text
        (build-package-link-origins-transcript inputs)))))

;; Each link input's kind, value and declaring package, manifest and field, in
;; declaration order (source-tool-link-inputs-origins).
(define (build-package-link-origins-transcript
  [inputs : (& build_run_core.SourceToolLinkInputs)])
  (:cold) : String
  (let
    [origins : build_run_core.SourceToolLinkOrigins
      (build_run_core.source-tool-link-inputs-origins inputs)]
    [out : String ""]
    (for [index (iterator.range 0 (process.args-count origins.kinds))]
      (set!
        out
        (str_cat.str-cat
          out
          (build-package-transcript-field
            "native-link"
            (process.args-ref origins.kinds index))
          (build-package-transcript-field
            "native-link-value"
            (process.args-ref origins.values index))
          (build-package-transcript-field
            "native-link-declared-by"
            (process.args-ref origins.declared-by index)))))
    out))

(define (build-package-runtime-input-transcript-after-assembler
  [tools : (& native_tools.SourceToolBindings)]
  [base : String]
  [kind : load.CompilerPkgKind]
  [target : be_state.CompilerBackendTarget]
  [obj-path : (& str)]
  [artifact-path : (& str)]
  [link-inputs : (& build_run_core.SourceToolLinkInputs)]
  [debug? : bool])
  (:cold) : ResultBuildString
  (match kind
    [(CompilerPkgKindLib)
      (Ok
        (str_cat.str-cat
          base
          (build-package-transcript-field
            "archive-route"
            (string.copy (& build_run_core.source-tool-archive-route)))
          (build-package-transcript-field
            "archive-profile"
            (build_run_core.source-tool-archive-profile target))))]
    [(CompilerPkgKindBin)
      (let
        [command-text
          (cond
            [(build_run_core.source-tool-static-pe? target link-inputs)
              (build-package-transcript-field
                "runtime artifact tool"
                "typelisp-static-pe-v1")]
            [(build_run_core.source-tool-linux-crt-entry? target link-inputs)
              (build-package-transcript-field
                "runtime artifact tool"
                "typelisp-dynamic-elf-v1")]
            [(build_run_core.source-tool-static-elf? target link-inputs)
              (str_cat.str-cat
                (build-package-transcript-field
                  "runtime artifact tool"
                  "typelisp-static-elf-v1")
                (if debug?
                  (build-package-transcript-field
                    "runtime debug profile"
                    (string.copy (& native_profiles.elf-dwarf-profile-id)))
                  ""))]
            [else
              (let
                [command-inputs
                  (build_run_core.clone-source-tool-link-inputs link-inputs)]
                [command
                  (match target
                    [(Linux)
                      (try
                        (build_run_core.source-tool-linker-command
                          tools
                          (string.copy obj-path)
                          (string.copy artifact-path)
                          (& command-inputs)))]
                    [(Windows)
                      (let
                        [pdb-name : String
                          (build-package-pdb-name artifact-path)]
                        (try
                          (build_run_core.source-tool-windows-linker-command
                            tools
                            (string.copy obj-path)
                            (string.copy artifact-path)
                            command-inputs
                            debug?
                            pdb-name)))])]
                (try
                  (build-package-command-transcript
                    "runtime artifact tool"
                    command)))])]
        [link-file-text
          (try (build-package-link-file-transcript target link-inputs))]
        (Ok
          (str_cat.str-cat
            base
            command-text
            link-file-text
            (build-package-runtime-inherited-env-transcript tools))))]))

(define (build-package-bytes-sha256-hex [bytes : (& (__tl_dyn-array u8))])
  (:cold) : String
  (let
    [d : sha256.Sha256Digest
      (sha256.Sha256Digest (build-package-bytes-sha256 bytes))]
    (sha256.to-hex (& d))))

(define (build-package-source-sha256-hex
  [path : (& str)]
  [test-free : (&mut bool)])
  (:cold) : ResultBuildPackageFileDigest
  (match (load.compiler-load-try-read-disk-text path)
    [(ErrIoString error)
      (Err
        (str_cat.str-cat
          "build: cannot hash file "
          (string.copy path)
          ": "
          (io.error-message error)))]
    [(OkIoString text)
      ;; Only rule tests out. Discovery still decides what to typecheck.
      (when
        (and
          (deref test-free)
          (or
            (string.contains (& text) "(test")
            (string.contains (& text) "```")))
        (set! (deref test-free) false))
      (match (source_overlay.compiler-source-content-identity path (& text))
        [(Ok content) (Ok content.sha256)]
        [(Err error) (Err error.message)])]))

(define (build-package-collect-dep-tli-fields!
  [manifest-dir : (& str)]
  [deps : (& load.CompilerPkgDeps)]
  [profile : pkg_profile.PackageProfile]
  [visited : (&mut build_string_i64_map.Map)]
  [out : text_buf.TextBuf])
  (:cold) : text_buf.TextBuf
  (let
    [ordered : load.CompilerPkgDepList
      (load.compiler-pkg-deps-list (load.clone-compiler-pkg-deps deps))]
    [count : i64 (load.compiler-pkg-dep-list-count (& ordered))]
    [buf : text_buf.TextBuf out]
    (for [index (iterator.range 0 count)]
      (let
        [dep : load.CompilerPkgDep
          (load.compiler-pkg-dep-list-at (& ordered) index)]
        [dep-dir : String
          (load.compiler-load-canonical-path
            (&
              (load.compiler-load-join-root-path
                (string.copy manifest-dir)
                (string.copy (& dep.path)))))]
        (match (build_string_i64_map.get visited (string.copy (& dep-dir)))
          [(LookupFound _) unit]
          [(LookupMissing)
            (build_string_i64_map.insert-ref!
              visited
              (string.copy (& dep-dir))
              1)
            (let
              [dep-manifest-path : String
                (fs.path-join (& dep-dir) "typelisp.pkg")]
              (match (build-admit-manifest
                (string.copy (& dep-manifest-path))
                false)
                [(Err _) unit]
                [(Ok dep-manifest)
                  (set!
                    buf
                    (build-package-collect-dep-tli-fields!
                      (& dep-dir)
                      (& (load.compiler-pkg-deps-normal (& dep-manifest.deps)))
                      profile
                      visited
                      buf))
                  (let
                    [tli-path : String
                      (build-package-tli-path-profile
                        (& dep-dir)
                        (& dep-manifest.name)
                        profile)]
                    [digest : String
                      (match (io.try-read-file (& tli-path))
                        [(OkIoBytes bytes)
                          (build-package-bytes-sha256-hex
                            (& (byte_buf.to-array bytes)))]
                        [(ErrIoBytes _) "missing"])]
                    (set!
                      buf
                      (text_buf.append
                        buf
                        (build-package-transcript-field
                          (str_cat.str-cat
                            "dep-tli-sha256:"
                            (string.copy (& dep-dir)))
                          digest))))]))])))
    buf))

(define (build-package-runtime-cfg-digest [cfgs : sym_i64_env.SymI64Env]) : String
  (let
    [digest : sha256.Sha256Digest
      (sha256.Sha256Digest (tli_extract.tli-extract-cfg-digest cfgs))]
    (sha256.to-hex (& digest))))

(define (build-package-stdlib-transcript
  [state : (& load.CompilerLoadSessionState)]) : String
  (let
    [digest : String
      (load.compiler-load-session-state-hydrated-stdlib-sha256 state)]
    [prebuilt? : bool (not (string.eq digest ""))]
    (str_cat.str-cat
      (build-package-transcript-field
        "stdlib-mode"
        (if prebuilt?
          "prebuilt"
          "source"))
      (build-package-transcript-field
        "stdlib-tli-sha256"
        (if prebuilt?
          digest
          "none")))))

(define (build-package-v3-extra-inputs
  [paths : (& cli_option.CompilerInvocationPaths)]
  [manifest-dir : (& str)]
  [manifest : (& load.CompilerPkgManifest)]
  [profile : pkg_profile.PackageProfile]
  [cfg-digest : String]
  [stdlib-roots : (& cli_svec.Vec)]
  [sources : (& cli_svec.Vec)]
  [test-free : (&mut bool)])
  (:cold) : ResultBuildString
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    [manifest-digest : String (string.copy (& manifest.source-digest))]
    (set!
      out
      (text_buf.append
        out
        (build-package-transcript-field "cfg-fingerprint-sha256" cfg-digest)))
    (unless
      (string.eq paths.embedded-stdlib-source-manifest "")
      (set!
        out
        (text_buf.append
          out
          (build-package-transcript-field
            "embedded-stdlib-source-manifest"
            (string.copy (& paths.embedded-stdlib-source-manifest))))))
    (set!
      out
      (text_buf.append
        out
        (build-package-transcript-field
          "force-source"
          (if paths.force-dependency-source
            "true"
            "false"))))
    (set!
      out
      (text_buf.append
        out
        (build-package-transcript-field "manifest-sha256" manifest-digest)))
    (for [i (iterator.range 0 (cli_svec.len stdlib-roots))]
      (set!
        out
        (text_buf.append
          out
          (build-package-transcript-field
            "stdlib-root"
            (cli_svec.get stdlib-roots i "")))))
    (for [i (iterator.range 0 (cli_svec.len sources))]
      (let
        [src : String (cli_svec.get sources i "")]
        [src-digest : String
          (try (build-package-source-sha256-hex (& src) test-free))]
        (set!
          out
          (text_buf.append
            out
            (build-package-transcript-field
              (str_cat.str-cat "source-sha256:" src)
              src-digest)))))
    (let
      [visited : build_string_i64_map.Map
        (build_string_i64_map.with-capacity 16)]
      (set!
        out
        (build-package-collect-dep-tli-fields!
          manifest-dir
          (& manifest.deps)
          profile
          (&mut visited)
          out)))
    (Ok (text_buf.render out))))

(define (build-package-runtime-compilation-transcript
  [kind : load.CompilerPkgKind]
  [target : be_state.CompilerBackendTarget]
  [profile : pkg_profile.PackageProfile]
  [mode : be_state.CompilerBackendMode]
  [opt-level : i64]
  [debug-info : bool]
  [producer-identity : String]
  [extra-v3 : String])
  (:cold) : String
  (str_cat.str-cat
    (string.copy (& build-package-runtime-header))
    (build-package-transcript-field "producer" producer-identity)
    (build-package-transcript-field
      "target"
      (build_run_core.source-tool-target-name target))
    (build-package-transcript-field
      "profile"
      (pkg_profile.package-profile-name profile))
    (build-package-transcript-field "backend" (build-backend-mode-name mode))
    (build-package-transcript-field "opt-level" (string.int->string opt-level))
    (build-package-transcript-field
      "debug"
      (if debug-info
        "true"
        "false"))
    (build-package-transcript-field
      "kind"
      (match kind
        [(CompilerPkgKindBin) "bin"]
        [(CompilerPkgKindLib) "lib"]))
    extra-v3
    (build-package-transcript-field
      "assembler"
      (str_cat.str-cat
        "typelisp-"
        (build_run_core.source-tool-target-name target)))))

(define (build-package-runtime-input-transcript
  [debug : bool]
  [tools : (& native_tools.SourceToolBindings)]
  [kind : load.CompilerPkgKind]
  [target : be_state.CompilerBackendTarget]
  [profile : pkg_profile.PackageProfile]
  [mode : be_state.CompilerBackendMode]
  [opt-level : i64]
  [producer-identity : String]
  [_asm-path : (& str)]
  [obj-path : (& str)]
  [artifact-path : (& str)]
  [link-inputs : (& build_run_core.SourceToolLinkInputs)]
  [extra-v3 : String])
  (:cold) : ResultBuildString
  (build-package-runtime-input-transcript-after-assembler
    tools
    (build-package-runtime-compilation-transcript
      kind
      target
      profile
      mode
      opt-level
      debug
      producer-identity
      extra-v3)
    kind
    target
    obj-path
    artifact-path
    link-inputs
    debug))

(defenum ResultBuildPackageLibFingerprint
  (:must-use)
  (Ok String String)
  (Err String))

(define (build-package-lib-output-fingerprint
  [input-transcript : String]
  [tli-path : (& str)]
  [asm-path : (& str)]
  [artifact-digest : String]
  [tlci-path : (& str)])
  (:cold) : ResultBuildPackageLibFingerprint
  (let
    [tli-digest
      (try
        (build-package-file-digest
          tli-path
          "build: cannot fingerprint package tli"))]
    [asm-digest
      (try
        (build-package-file-digest
          asm-path
          "build: cannot fingerprint package assembly"))]
    [tlci-digest : String
      (if (string.eq tlci-path "")
        "none"
        (match (build-package-publication-file-state tlci-path)
          [(Clean)
            (try
              (build-package-file-digest
                tlci-path
                "build: cannot fingerprint package tlci"))]
          [(Missing) "none"]
          [(Stale reason)
            (return
              (Err
                (str_cat.str-cat
                  "build: cannot fingerprint package tlci: "
                  reason)))]))]
    (Ok
      (str_cat.str-cat
        input-transcript
        (build-package-transcript-field "tli-output" tli-digest)
        (build-package-transcript-field "assembly-output" asm-digest)
        (build-package-transcript-field
          "runtime-output"
          (string.copy (& artifact-digest)))
        (build-package-transcript-field "tlci-output" tlci-digest))
      artifact-digest)))

;; Re-resolve imports through the normal loader before accepting an archive.
;; The ledger records the bytes actually parsed, including external roots;
;; paths from an old fingerprint cannot reveal new, higher-priority matches.
(define (build-package-lib-source-transcript
  [base : (& str)]
  [ledger : (& source_overlay.CompilerSourceLedger)]
  [validation : bool]) : String
  (if (source_overlay.compiler-source-ledger-failed? ledger)
    ""
    (let
      [buf : text_buf.TextBuf
        (text_buf.append (text_buf.empty) (string.copy base))]
      (for [i
        (iterator.range 0 (source_overlay.compiler-source-ledger-count ledger))]
        (let
          [entry : source_overlay.CompilerSourceLedgerEntry
            (source_overlay.compiler-source-ledger-get ledger i)]
          (match entry.class
            [(Disk)
              (set!
                buf
                (text_buf.append
                  buf
                  (if validation
                    (build-package-transcript-field
                      entry.content.sha256
                      entry.path)
                    (build-package-transcript-field
                      (str_cat.str-cat "resolved-source-sha256:" entry.path)
                      entry.content.sha256))))]
            [_ unit])))
      (text_buf.render buf))))

(define (build-package-lib-member-transcript [members : (& cli_svec.Vec)])
  (:cold) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    [count : i64 (cli_svec.len members)]
    (for [i (iterator.range 0 count)]
      (set!
        out
        (text_buf.append
          out
          (build-package-transcript-field
            "archive-member"
            (cli_svec.get members i "")))))
    (text_buf.render
      (text_buf.append
        out
        (build-package-transcript-field
          "archive-member-count"
          (string.int->string count))))))

(defenum BuildPackageArchiveFreshness
  (Fresh String cli_svec.Vec)
  (Stale))

(define (build-package-lib-fresh-archive
  [input-transcript : String]
  [tli-path : (& str)]
  [asm-path : (& str)]
  [artifact-path : (& str)]
  [tlci-path : (& str)]
  [fingerprint-path : (& str)]
  [windows? : bool])
  (:cold) : BuildPackageArchiveFreshness
  (unless
    (and
      (build-package-file-regular? tli-path)
      (build-package-file-regular? asm-path)
      (build-package-file-regular? artifact-path)
      (build-package-file-regular? fingerprint-path)
      (<= (fs.file-size artifact-path) archive.max-archive-bytes))
    (return (Stale)))
  (match (io.try-read-file artifact-path)
    [(ErrIoBytes _) (Stale)]
    [(OkIoBytes contents)
      (let
        [archive-bytes (byte_buf.as-bytes (& contents))]
        [digest (build-package-content-digest archive-bytes)]
        (match (build-package-lib-output-fingerprint
          input-transcript
          tli-path
          asm-path
          digest
          tlci-path)
          [(Err _) (Stale)]
          [(Ok prefix digest)
            (let
              [members (archive.inventory archive-bytes windows?)]
              [expected
                (str_cat.str-cat
                  prefix
                  (build-package-lib-member-transcript (& members)))]
              (if (and
                (> (cli_svec.len (& members)) 0)
                (=
                  (fs.file-size fingerprint-path)
                  (string.string-length (& expected)))
                (build-package-file-text-eq? fingerprint-path (& expected)))
                (Fresh digest members)
                (Stale)))]))]))

(define (build-package-runtime-output-fingerprint
  [input-transcript : (& str)]
  [asm-path : (& asm-path str)]
  [obj-path : (& obj-path str)]
  [artifact-path : (& artifact-path str)]
  [pdb-path : (& str)])
  (:cold) : ResultBuildString
  (let
    [asm-digest
      (try
        (build-package-file-digest
          asm-path
          "build: cannot fingerprint package assembly"))]
    [obj-digest
      (try
        (build-package-file-digest
          obj-path
          "build: cannot fingerprint package object"))]
    [artifact-digest
      (try
        (build-package-file-digest
          artifact-path
          "build: cannot fingerprint package runtime artifact"))]
    [symbols
      (if (string.eq pdb-path "")
        ""
        (build-package-transcript-field
          "debug-symbols-output"
          (try
            (build-package-file-digest
              pdb-path
              "build: cannot fingerprint package debug symbols"))))]
    (Ok
      (string.concat5-borrowed
        input-transcript
        (& (build-package-transcript-field "assembly-output" asm-digest))
        (& (build-package-transcript-field "object-output" obj-digest))
        (& (build-package-transcript-field "runtime-output" artifact-digest))
        symbols))))

(define (build-package-runtime-outputs-regular?
  [asm-path : (& str)]
  [obj-path : (& str)]
  [artifact-path : (& str)]
  [fingerprint-path : (& str)])
  (:cold) : bool
  (and
    (build-package-file-regular? asm-path)
    (build-package-file-regular? obj-path)
    (build-package-file-regular? artifact-path)
    (build-package-file-regular? fingerprint-path)))

(define (build-package-runtime-fingerprint-fresh?
  [tools : (& native_tools.SourceToolBindings)]
  [input-transcript : (& str)]
  [asm-path : (& str)]
  [obj-path : (& str)]
  [artifact-path : (& str)]
  [fingerprint-path : (& str)]
  [pdb-path : (& str)])
  (:cold) : bool
  (when
    (and
      (not (string.eq pdb-path ""))
      (not (build-package-file-regular? pdb-path)))
    (return false))
  (if (not
    (build-package-runtime-outputs-regular?
      asm-path
      obj-path
      artifact-path
      fingerprint-path))
    false
    (match (build-package-runtime-output-fingerprint
      input-transcript
      asm-path
      obj-path
      artifact-path
      pdb-path)
      [(Err _) false]
      [(Ok expected)
        (match (io.try-read-file fingerprint-path)
          [(ErrIoBytes _) false]
          [(OkIoBytes contents)
            (let
              [saved : String (byte_buf.to-string contents)]
              (if (string.eq (& saved) (& expected))
                true
                (and
                  (string.is-string-prefix-at
                    (& saved)
                    (&
                      (build-package-transcript-field
                        "tool-role"
                        "external fallback linker"))
                    0)
                  (match (build-package-command-transcript
                    "external fallback linker"
                    (& tools.linker))
                    [(Err _) false]
                    [(Ok external)
                      (string.eq (& saved) (str_cat.str-cat external expected))]))))])])))

(define (build-package-runtime-assembly-fresh?
  [tools : (& native_tools.SourceToolBindings)]
  [input-transcript : (& str)]
  [asm-path : (& str)]
  [obj-path : (& str)]
  [artifact-path : (& str)]
  [fingerprint-path : (& str)]
  [pdb-path : (& str)]
  [asm : (& str)])
  (:cold) : bool
  (and
    (build-package-file-text-eq? asm-path asm)
    (build-package-runtime-fingerprint-fresh?
      tools
      input-transcript
      asm-path
      obj-path
      artifact-path
      fingerprint-path
      pdb-path)))

(define (build-package-stage-dir-attempt [output-dir : String] [attempt : i64])
  (:cold) : ResultBuildString
  (if (> attempt 64)
    (Err "build: package artifact staging has no free path")
    (let
      [candidate : String
        (load.compiler-load-join-root-path
          (owned_view.compiler-owned-shared-view output-dir)
          (str_cat.str-cat ".t" (string.int->string attempt)))]
      [status : i64 (fs.mkdir-status (& candidate))]
      (cond
        [(= status build-status-ok) (Ok candidate)]
        [(= status build-status-already-exists)
          (build-package-stage-dir-attempt output-dir (+ attempt 1))]
        [else
          (Err
            (str_cat.str-cat
              "build: failed to create package artifact staging directory "
              candidate))]))))

(define (build-package-stage-file
  [dir : (& str)]
  [stem : String]
  [final-path : (& final-path str)])
  (:cold) : String
  (let
    [extension : String (fs.extension final-path)]
    (load.compiler-load-join-root-path
      (string.copy dir)
      (if (= (string.string-length extension) 0)
        stem
        (str_cat.str-cat stem "." extension)))))

(define (build-package-stage-paths-with-tli
  [output-dir : String]
  [asm-path : (& asm-path str)]
  [obj-path : (& obj-path str)]
  [artifact-path : (& artifact-path str)]
  [fingerprint-path : (& fingerprint-path str)]
  [tli-path : (& tli-path str)]
  [tlci-path : (& tlci-path str)])
  (:cold) : ResultBuildPackageStagePaths
  (let
    [dir (try (build-package-stage-dir-attempt output-dir 1))]
    (Ok
      (BuildPackageStagePaths
        (owned_view.compiler-owned-shared-view dir)
        (build-package-stage-file (& dir) "a" asm-path)
        (build-package-stage-file (& dir) "o" obj-path)
        (build-package-stage-file (& dir) "r" artifact-path)
        (build-package-stage-file (& dir) "f" fingerprint-path)
        (if (> (string.string-length tli-path) 0)
          (build-package-stage-file (& dir) "i" tli-path)
          "")
        (if (> (string.string-length tlci-path) 0)
          (build-package-stage-file (& dir) "t" tlci-path)
          "")
        (if (> (string.string-length tli-path) 0)
          (build-package-stage-file
            (& dir)
            "l"
            (& (build-package-lint-stamp-path artifact-path)))
          "")))))

(define (build-package-report-stage-cleanup [result : io.ResultIoUnit])
  (:cold) : i64
  (match result
    [(OkIoUnit) 0]
    [(ErrIoUnit error)
      (events.report-error
        (str_cat.str-cat
          "build: failed to clean package stage: "
          (io.error-message error)))
      1]))

(define (build-package-remove-staged-file
  [path : String]
  [preserve-backup : bool])
  (:cold) : i64
  (if (string.eq (& path) "")
    0
    (let
      [status : i64
        (build-package-report-stage-cleanup
          (fs.try-remove-file-if-exists (& path)))]
      (if preserve-backup
        status
        (let
          [backup : String (str_cat.str-cat path ".previous")]
          [result : io.ResultIoUnit (fs.try-remove-file-if-exists (& backup))]
          (+
            status
            (build-package-report-stage-cleanup
              (cfg
                windows
                (match result
                  [(ErrIoUnit (IoPermissionDenied _))
                    (fs.try-remove-read-only-file (& backup))]
                  [_ result])
                result))))))))

(define (build-package-staged-pdb-path [artifact : (& str)])
  (:cold) : String
  (let
    [extension : String (fs.extension artifact)]
    (if (string.eq (& extension) "exe")
      (build-package-pdb-path artifact)
      "")))

(define (build-package-clean-stage-checked [paths : (& BuildPackageStagePaths)])
  (:cold) : i64
  (let
    [status : i64
      (+
        (build-package-remove-staged-file
          (build-package-staged-pdb-path (& paths.artifact))
          false)
        (build-package-remove-staged-file (string.copy (& paths.asm)) false)
        (build-package-remove-staged-file (string.copy (& paths.obj)) false)
        (build-package-remove-staged-file
          (string.copy (& paths.artifact))
          false)
        (build-package-remove-staged-file
          (string.copy (& paths.fingerprint))
          false)
        (build-package-remove-staged-file (string.copy (& paths.tli)) false)
        (build-package-remove-staged-file (string.copy (& paths.tlci)) false)
        (build-package-remove-staged-file (string.copy (& paths.lint)) false))]
    (if (= status 0)
      (build-package-report-stage-cleanup
        (fs.try-remove-dir-if-exists (& paths.dir)))
      1)))

(define (build-package-clean-stage [paths : (& BuildPackageStagePaths)])
  (:cold) : unit
  (build-package-clean-stage-checked paths)
  unit)

(define (build-package-rollback-preserves-backup?
  [rollback : (& rollback BuildPackageRollbackDisposition)]
  [backup-path : (& backup-path str)])
  (:cold) : bool
  (let
    [index : i64 0]
    [preserve : bool false]
    (while (and (not preserve) (< index rollback.len))
      (match (owned_view.compiler-owned-array-element-shared-view
        rollback.backups
        index)
        [(Retained backup _ _) (set! preserve (string.eq backup backup-path))]
        [_ unit])
      (+= index 1))
    preserve))

(define (build-package-remove-staged-file-after-rollback
  [path : String]
  [rollback : (& rollback BuildPackageRollbackDisposition)])
  (:cold) : unit
  (let
    [backup : String (str_cat.str-cat (string.copy (& path)) ".previous")]
    (build-package-remove-staged-file
      path
      (build-package-rollback-preserves-backup? rollback (& backup))))
  unit)

(define (build-package-clean-stage-after-rollback
  [paths : (& paths BuildPackageStagePaths)]
  [rollback : (& BuildPackageRollbackDisposition)])
  (:cold) : unit
  ;; Always discard new staged data. A retained backup keeps the stage
  ;; directory recoverable.
  (let
    [paths : BuildPackageStagePaths
      (owned_view.compiler-owned-reference-shared-view paths)]
    (build-package-remove-staged-file-after-rollback
      (build-package-staged-pdb-path (& paths.artifact))
      rollback)
    (build-package-remove-staged-file-after-rollback paths.asm rollback)
    (build-package-remove-staged-file-after-rollback paths.obj rollback)
    (build-package-remove-staged-file-after-rollback paths.artifact rollback)
    (build-package-remove-staged-file-after-rollback paths.fingerprint rollback)
    (build-package-remove-staged-file-after-rollback paths.tli rollback)
    (build-package-remove-staged-file-after-rollback paths.tlci rollback)
    (build-package-remove-staged-file-after-rollback paths.lint rollback)
    (unless
      (build-package-rollback-recovery-required? rollback)
      (let
        [_ : i64
          (build-package-report-stage-cleanup
            (fs.try-remove-dir-if-exists (& paths.dir)))]
        unit))
    unit))

(define (build-package-commit-plan-new)
  (:cold) : BuildPackageCommitPlan
  (BuildPackageCommitPlan
    (__tl_make-array BuildPackageCommitFile build-package-commit-file-capacity)
    0))

(define (build-package-commit-plan-add
  [plan : BuildPackageCommitPlan]
  [final-path : (& str)]
  [staged-path : (& str)])
  (:cold) : BuildPackageCommitPlan
  (build-package-commit-plan-add-file
    plan
    final-path
    (string.copy staged-path)
    staged-path))

;; An empty staged path retires a file, keeping its backup available for rollback.
(define (build-package-commit-plan-add-file
  [plan : BuildPackageCommitPlan]
  [final-path : (& str)]
  [staged-path : String]
  [backup-stem : (& str)])
  (:cold) : BuildPackageCommitPlan
  (let
    [files : (__tl_dyn-array BuildPackageCommitFile) plan.files]
    [index : i64 plan.len]
    (set!
      (array-ref files index)
      (BuildPackageCommitFile
        (string.copy final-path)
        staged-path
        (str_cat.str-cat-scoped backup-stem ".previous")
        false))
    (BuildPackageCommitPlan files (+ index 1))))

(define (build-package-commit-plan-add-tlci
  [plan : BuildPackageCommitPlan]
  [final-path : (& str)]
  [staged-path : (& str)]
  [has-tlci : bool]
  [tlci-dirty : bool])
  (:cold) : BuildPackageCommitPlan
  (cond
    [tlci-dirty (build-package-commit-plan-add plan final-path staged-path)]
    [(not has-tlci)
      (build-package-commit-plan-add-file
        plan
        (& (string.copy final-path))
        ""
        (& (string.copy staged-path)))]
    [else plan]))

(define (build-package-commit-plan-set-had-old!
  [plan : (&mut BuildPackageCommitPlan)]
  [index : i64])
  (:cold) : unit
  (let
    [item : BuildPackageCommitFile
      (owned_view.compiler-owned-element-view (& plan.files) index)]
    (set!
      (array-ref plan.files index)
      (BuildPackageCommitFile
        item.final-path
        item.staged-path
        item.backup-path
        true))))

(define (build-package-rollback-disposition-new)
  (:cold) : BuildPackageRollbackDisposition
  (BuildPackageRollbackDisposition
    (__tl_make-array
      BuildPackageBackupRollback
      build-package-commit-file-capacity)
    0
    ""))

(define (build-package-rollback-disposition-add-backup
  [rollback : BuildPackageRollbackDisposition]
  [backup : BuildPackageBackupRollback])
  (:cold) : BuildPackageRollbackDisposition
  (let
    [backups : (__tl_dyn-array BuildPackageBackupRollback) rollback.backups]
    [index : i64 rollback.len]
    (set! (array-ref backups index) backup)
    (BuildPackageRollbackDisposition backups (+ index 1) rollback.errors)))

(define (build-package-rollback-disposition-add-error
  [rollback : BuildPackageRollbackDisposition]
  [message : String])
  (:cold) : BuildPackageRollbackDisposition
  (set!
    rollback.errors
    (if (= (string.string-length rollback.errors) 0)
      message
      (str_cat.str-cat rollback.errors "\n" message)))
  rollback)

(define (build-package-rollback-recovery-required?
  [rollback : (& BuildPackageRollbackDisposition)])
  (:cold) : bool
  (let
    [index : i64 0]
    [required : bool false]
    (while (and (not required) (< index rollback.len))
      (match (owned_view.compiler-owned-array-element-shared-view
        rollback.backups
        index)
        [(Retained _ _ _) (set! required true)]
        [_ unit])
      (+= index 1))
    required))

(define (build-package-commit-error-message
  [primary : String]
  [rollback : (& BuildPackageRollbackDisposition)]
  [stage-dir : (& str)])
  (:cold) : String
  (let
    [with-secondary : String
      (if (= (string.string-length rollback.errors) 0)
        primary
        (string.concat3-borrowed (& primary) "\n" (& rollback.errors)))]
    (if (build-package-rollback-recovery-required? rollback)
      (str_cat.str-cat-scoped
        with-secondary
        "\nbuild: retained package artifact recovery stage: "
        stage-dir
        "; restore the reported .previous files before removing it")
      with-secondary)))

;; Only an explicit absence permits installing without a backup.
(define (build-package-publication-file-state [path : (& str)])
  (:cold) : BuildPackageArtifactState
  (match (fs.try-file-kind-no-follow path)
    [(OkFsFileKind kind)
      (if (fs.file-kind-regular? kind)
        (Clean)
        (Stale "not a regular file"))]
    [(ErrFsFileKind error)
      (match error
        [(IoNotFound _) (Missing)]
        [_ (Stale (io.error-message error))])]))

(define (build-package-commit-plan-preflight
  [plan : (& plan BuildPackageCommitPlan)])
  (:cold) : ResultBuildString
  (let
    [index : i64 0]
    [count : i64 plan.len]
    [ok : bool true]
    [error : String ""]
    (while (and ok (< index count))
      (let
        [item : BuildPackageCommitFile
          (owned_view.compiler-owned-array-element-shared-view plan.files index)]
        [final-state : BuildPackageArtifactState
          (build-package-publication-file-state (& item.final-path))]
        (if (and
          (not (string.eq (& item.staged-path) ""))
          (not (build-package-file-regular? (& item.staged-path))))
          (begin
            (set! ok false)
            (set!
              error
              (str_cat.str-cat
                "build: staged package artifact is missing or non-regular: "
                item.staged-path)))
          (match final-state
            [(Stale reason)
              (set! ok false)
              (set!
                error
                (str_cat.str-cat
                  "build: cannot replace package artifact "
                  item.final-path
                  ": "
                  reason))]
            [_ unit]))
        (+= index 1)))
    (if ok
      (Ok "")
      (Err error))))

(define (build-package-commit-plan-rollback
  [plan : BuildPackageCommitPlan]
  [installed : i64]
  [backed-up : i64])
  (:cold) : BuildPackageRollbackDisposition
  (let
    [index : i64 (- installed 1)]
    [rollback : BuildPackageRollbackDisposition
      (build-package-rollback-disposition-new)]
    (while (>= index 0)
      (let
        [item : BuildPackageCommitFile
          (owned_view.compiler-owned-array-element-shared-view plan.files index)]
        (unless
          (string.eq (& item.staged-path) "")
          (let
            [path : String item.final-path]
            (match (fs.try-remove-file-if-exists (& path))
              [(OkIoUnit) unit]
              [(ErrIoUnit io-error)
                (set!
                  rollback
                  (build-package-rollback-disposition-add-error
                    rollback
                    (str_cat.str-cat
                      "build: rollback failed to remove installed package artifact "
                      path
                      ": "
                      (io.error-message io-error))))])))
        (-= index 1)))
    (set! index (- backed-up 1))
    (while (>= index 0)
      (let
        [item : BuildPackageCommitFile
          (owned_view.compiler-owned-array-element-shared-view plan.files index)]
        (if item.had-old
          (let
            [backup : String item.backup-path]
            [final-path : String item.final-path]
            (match (fs.try-rename (& backup) (& final-path))
              [(OkIoUnit)
                (set!
                  rollback
                  (build-package-rollback-disposition-add-backup
                    rollback
                    (Restored backup final-path)))]
              [(ErrIoUnit io-error)
                (let
                  [io-message : String (io.error-message io-error)]
                  [failure : String
                    (str_cat.str-cat
                      "build: rollback failed to restore previous package artifact "
                      (owned_view.compiler-owned-shared-view backup)
                      " -> "
                      (owned_view.compiler-owned-shared-view final-path)
                      ": "
                      (owned_view.compiler-owned-shared-view io-message))]
                  (set!
                    rollback
                    (build-package-rollback-disposition-add-error
                      rollback
                      failure))
                  (set!
                    rollback
                    (build-package-rollback-disposition-add-backup
                      rollback
                      (Retained backup final-path io-message))))]))
          unit)
        (-= index 1)))
    rollback))

;; Only archive publication enables cancellation here. The Linux publisher
;; runs on the CLI thread, so deferring SIGINT/SIGTERM here preserves normal
;; signal delivery once the transaction and stage cleanup are finished.
(cfg
  (not windows)
  (define (build-package-publication-signal-bit [signal : i64])
    (:cold) : i64
    (unsafe
      (let
        [action : (Array i64 4) (make-array i64 4)]
        (cond
          [(!= (syscall 13 signal 0 (ptr->int (__tl_array-data action)) 8) 0)
            -1]
          [(= (array-ref action 0) 0) (shl 1 (- signal 1))]
          [else 0])))))

(cfg
  (not windows)
  (define (build-package-publication-cancel-enter)
    (:cold) : i64
    (unsafe
      (let
        [interrupt : i64 (build-package-publication-signal-bit 2)]
        [terminate : i64 (build-package-publication-signal-bit 15)]
        ;; Query both dispositions before changing the thread mask.
        (when (or (< interrupt 0) (< terminate 0)) (return -1))
        (let
          [signals : i64 (bit-or interrupt terminate)]
          [previous : i64 0]
          (if (=
            (syscall
              14
              0
              (ptr->int (ptr-addr-of signals))
              (ptr->int (ptr-addr-of previous))
              8)
            0)
            (bit-and signals (bit-not previous))
            -1))))))

(cfg
  (not windows)
  (define (build-package-publication-cancelled? [added : i64])
    (:cold) : bool
    (unsafe
      (let
        [pending : i64 0]
        (or
          (!= (syscall 127 (ptr->int (ptr-addr-of pending)) 8) 0)
          (!= (bit-and pending added) 0))))))

(cfg
  (not windows)
  (define (build-package-publication-cancel-leave [added : i64])
    (:cold) : i64
    (unsafe
      (let
        [mask : i64 added]
        (if (= (syscall 14 1 (ptr->int (ptr-addr-of mask)) 0 8) 0)
          0
          1)))))

(cfg
  windows
  (define build-package-console-cancel-state : i64
    0))

(cfg
  windows
  (unsafe
    (extern (build-package-set-console-handler [handler : (Ptr u8)] [add : i32]) : i32 (:symbol "SetConsoleCtrlHandler"))))

(cfg
  windows
  (extern (build-package-console-code-page) : u32 (:symbol "GetConsoleCP")))
(cfg
  windows
  (extern build-package-console-cancel-entry (:symbol "tl_build_package_console_cancel") : u8))

;; Windows calls this on a system thread. Bit 1 marks an active publication
;; and bit 0 records cancellation. The upper bits identify the publication
;; so a callback suspended after its load cannot cancel a later transaction.
(cfg
  windows
  (define (build-package-console-cancel [event : u32])
    (:export-symbol "tl_build_package_console_cancel") : i32
    (unsafe
      (let
        [state (ptr-addr-of build-package-console-cancel-state)]
        [active (atomic-load state)]
        (if (and (<= event 1) (!= (bit-and active 2) 0))
          (let
            [cancelled (bit-or active 1)]
            [previous (atomic-cas! state active cancelled)]
            (if (or (= previous active) (= previous cancelled))
              1
              0))
          0)))))

(cfg
  windows
  (define (build-package-publication-cancel-enter)
    (:cold) : i64
    (unsafe
      (cond
        [(= (build-package-console-code-page) 0) 0]
        [(!=
            (build-package-set-console-handler
              (ptr-cast
                (ptr-addr-of build-package-console-cancel-entry)
                : (Ptr u8))
              1)
            0)
          (let
            [state (ptr-addr-of build-package-console-cancel-state)]
            [active (+ (atomic-load state) 2)]
            (atomic-store! state active)
            active)]
        [else -1]))))

(cfg
  windows
  (define (build-package-publication-cancelled? [registered : i64])
    (:cold) : bool
    (unsafe
      (and
        (!= registered 0)
        (=
          (atomic-load (ptr-addr-of build-package-console-cancel-state))
          (+ registered 1))))))

(cfg
  windows
  (define (build-package-publication-cancel-leave [registered : i64])
    (:cold) : i64
    (unsafe
      (if (= registered 0)
        0
        (let
          [removed
            (build-package-set-console-handler
              (ptr-cast
                (ptr-addr-of build-package-console-cancel-entry)
                : (Ptr u8))
              0)]
          [state (ptr-addr-of build-package-console-cancel-state)]
          [idle (+ registered 2)]
          [previous (atomic-cas! state registered idle)]
          ;; If cancellation won the CAS, retire that state too. A handler
          ;; still installed after a removal failure now passes events on.
          (when (!= previous registered) (atomic-store! state idle))
          (cond [(= removed 0) 1] [(= previous (+ registered 1)) 130] [else 0]))))))

(define (build-package-commit-plan-run-checked
  [plan : BuildPackageCommitPlan]
  [rename : (-> (& str) (& str) io.ResultIoUnit)]
  [cancel-mask : i64])
  (:cold) : ResultBuildPackageCommit
  (match (build-package-commit-plan-preflight plan)
    [(Err message) (Err message (build-package-rollback-disposition-new))]
    [(Ok _)
      (let
        [index : i64 0]
        [count : i64 plan.len]
        [backed-up : i64 0]
        [installed : i64 0]
        [ok : bool true]
        [error : String ""]
        (while (and ok (< index count))
          (let
            [item : BuildPackageCommitFile
              (owned_view.compiler-owned-array-element-shared-view
                plan.files
                index)]
            [state : BuildPackageArtifactState
              (build-package-publication-file-state (& item.final-path))]
            (match state
              [(Clean)
                (let
                  [from : String item.final-path]
                  [to : String item.backup-path]
                  (match (rename (& from) (& to))
                    [(OkIoUnit)
                      (build-package-commit-plan-set-had-old! (&mut plan) index)]
                    [(ErrIoUnit io-error)
                      (set! ok false)
                      (set!
                        error
                        (str_cat.str-cat
                          "build: failed to stage previous package artifact: "
                          (io.error-message io-error)))]))]
              [(Missing) unit]
              [(Stale reason)
                (set! ok false)
                (set! error reason)])
            (if ok
              (+= backed-up 1)
              unit)
            (+= index 1)))
        (set! index 0)
        (while (and ok (< index count))
          (let
            [item : BuildPackageCommitFile
              (owned_view.compiler-owned-array-element-shared-view
                plan.files
                index)]
            [from : String item.staged-path]
            [to : String item.final-path]
            (unless
              (string.eq (& from) "")
              (match (rename (& from) (& to))
                [(OkIoUnit) unit]
                [(ErrIoUnit io-error)
                  (set! ok false)
                  (set!
                    error
                    (str_cat.str-cat
                      "build: failed to commit package artifact: "
                      (io.error-message io-error)))]))
            (when ok (+= installed 1))
            (+= index 1)))
        ;; The final cancellation check is the commit boundary. Keep all
        ;; backups until then, including those for retired files.
        (when
          (and
            ok
            (!= cancel-mask -1)
            (build-package-publication-cancelled? cancel-mask))
          (set! ok false)
          (set! error "build: package archive publication cancelled"))
        (if ok
          (Ok)
          (Err
            error
            (build-package-commit-plan-rollback plan installed backed-up))))]))

(define (build-package-write-tlci [path : (& path str)] [text : String])
  (:cold) : build_run_core.SourceToolCommandStatus
  (build_run_core.source-tool-write-file
    path
    text
    "build: failed to write package tlci"))

(define (build-package-write-assembly
  [path : (& path str)]
  [asm : String]
  [target : be_state.CompilerBackendTarget])
  (:cold) : build_run_core.SourceToolCommandStatus
  (let
    [_
      (try
        (build_run_core.source-tool-write-file
          path
          asm
          "build: failed to write package assembly"))]
    [haystack : String asm]
    [needle : String ".note.GNU-stack"]
    [note : String (build_run_core.source-tool-noexecstack-note)]
    (if (and
      (be_facts.compiler-backend-target-linux? target)
      (not (string.contains (& haystack) (& needle))))
      (match (io.try-append-file path (byte_buf.str-as-bytes (& note)))
        [(OkIoUnit) Ok]
        [(ErrIoUnit error)
          (Err
            (str_cat.str-cat
              "build: failed to write package assembly: "
              (io.error-message error)))])
      Ok)))

(defstruct BuildArtifactIdentity
  (name String)
  (target String)
  (profile String))

(define (build-artifact-identity
  [name : (& str)]
  [target : be_state.CompilerBackendTarget]
  [profile : pkg_profile.PackageProfile]) : BuildArtifactIdentity
  (if (events.enabled?)
    (BuildArtifactIdentity
      (string.copy name)
      (build_run_core.source-tool-target-name target)
      (pkg_profile.package-profile-name profile))
    (BuildArtifactIdentity "" "" "")))

(define (build-artifact!
  [identity : (& BuildArtifactIdentity)]
  [kind : (& str)]
  [path : (& str)]
  [dirty : bool]) : unit
  (when
    (and (events.enabled?) (not (string.eq path "")))
    (events.artifact!
      (& identity.name)
      (& identity.target)
      (& identity.profile)
      kind
      path
      dirty)))

(define (build-runtime-artifacts!
  [identity : (& BuildArtifactIdentity)]
  [kind : (& str)]
  [asm : (& str)]
  [object : (& str)]
  [runtime : (& str)]
  [fingerprint : (& str)]
  [dirty : bool]) : unit
  (when
    (events.enabled?)
    (build-artifact! identity kind runtime dirty)
    (build-artifact! identity "assembly" asm dirty)
    (build-artifact! identity "object" object dirty)
    (build-artifact! identity "runtime-inputs" fingerprint dirty)))

(define (build-package-announce-freshness
  [artifact-path : String]
  [tlci-path : String]
  [runtime-dirty : bool]
  [tlci-dirty : bool]
  [announce : bool])
  (:cold) : i64
  (if (and announce (not (user_config.user-config-quiet?)))
    (begin
      (events.write-report
        (&
          (str_cat.str-cat
            (if runtime-dirty
              "Built "
              "Fresh ")
            artifact-path
            "\n")))
      (when
        (> (string.string-length (& tlci-path)) 0)
        (events.write-report
          (&
            (str_cat.str-cat
              (if tlci-dirty
                "Built "
                "Fresh ")
              tlci-path
              "\n"))))
      0)
    0))

(define (build-package-commit-generated-artifacts
  [identity : (& BuildArtifactIdentity)]
  [stage : BuildPackageStagePaths]
  [asm-path : String]
  [obj-path : String]
  [artifact-path : String]
  [pdb-path : String]
  [retired-pdb : String]
  [fingerprint-path : String]
  [tlci-path : String]
  [tlci-text : String]
  [input-transcript : String]
  [runtime-dirty : bool]
  [tlci-dirty : bool]
  [announce : bool])
  (:cold) : i64
  (let
    [ok : bool true]
    [error : String ""]
    [plan : BuildPackageCommitPlan (build-package-commit-plan-new)]
    [staged-pdb : String
      (if (string.eq (& pdb-path) "")
        ""
        (build-package-pdb-path (& stage.artifact)))]
    (if runtime-dirty
      (match (build-package-runtime-output-fingerprint
        (& input-transcript)
        stage.asm
        stage.obj
        stage.artifact
        (& staged-pdb))
        [(Err message)
          (set! ok false)
          (set! error message)]
        [(Ok fingerprint)
          (match (build_run_core.source-tool-write-file
            stage.fingerprint
            fingerprint
            "build: failed to stage package runtime fingerprint")
            [(Err message)
              (set! ok false)
              (set! error message)]
            [(Ok)
              (set!
                plan
                (build-package-commit-plan-add plan (& asm-path) (& stage.asm)))
              (set!
                plan
                (build-package-commit-plan-add plan (& obj-path) (& stage.obj)))
              (when
                (not (string.eq (& pdb-path) ""))
                (set!
                  plan
                  (build-package-commit-plan-add
                    plan
                    (& pdb-path)
                    (& staged-pdb))))
              (when
                (not (string.eq (& retired-pdb) ""))
                (set!
                  plan
                  (build-package-commit-plan-add-file
                    plan
                    (& retired-pdb)
                    ""
                    (& (build-package-pdb-path (& stage.artifact))))))
              (set!
                plan
                (build-package-commit-plan-add
                  plan
                  (& artifact-path)
                  (& stage.artifact)))
              (set!
                plan
                (build-package-commit-plan-add
                  plan
                  (& fingerprint-path)
                  (& stage.fingerprint)))])])
      unit)
    (if (and ok tlci-dirty)
      (match (build-package-write-tlci stage.tlci tlci-text)
        [(Err message)
          (set! ok false)
          (set! error message)]
        [(Ok)
          (set!
            plan
            (build-package-commit-plan-add plan (& tlci-path) (& stage.tlci)))])
      unit)
    (if ok
      (match (build-package-commit-plan-run-checked plan fs.try-rename -1)
        [(Err message rollback)
          (build-package-clean-stage-after-rollback stage (& rollback))
          (events.report-error
            (build-package-commit-error-message
              message
              (& rollback)
              (& stage.dir)))
          1]
        [(Ok)
          (when (!= (build-package-clean-stage-checked (& stage)) 0) (return 1))
          (build-runtime-artifacts!
            identity
            "executable"
            (& asm-path)
            (& obj-path)
            (& artifact-path)
            (& fingerprint-path)
            runtime-dirty)
          (build-artifact! identity "debug-symbols" (& pdb-path) runtime-dirty)
          (build-artifact! identity "tlci" (& tlci-path) tlci-dirty)
          (build-package-announce-freshness
            artifact-path
            tlci-path
            runtime-dirty
            tlci-dirty
            announce)])
      (begin
        (build-package-clean-stage (& stage))
        (events.report-error error)
        1))))

(define (build-package-finish-assembly-fresh-artifacts
  [debug : bool]
  [tools : (& native_tools.SourceToolBindings)]
  [name : String]
  [kind : load.CompilerPkgKind]
  [target : be_state.CompilerBackendTarget]
  [opt-level : i64]
  [profile : pkg_profile.PackageProfile]
  [mode : be_state.CompilerBackendMode]
  [producer-identity : String]
  [output-dir : String]
  [asm-path : String]
  [obj-path : String]
  [artifact-path : String]
  [link-inputs : build_run_core.SourceToolLinkInputs]
  [tlci-path : String]
  [tlci-text : String]
  [asm : String]
  [extra-v3 : String]
  [announce : bool])
  (:cold) : i64
  (let
    [identity : BuildArtifactIdentity
      (build-artifact-identity (& name) target profile)]
    [pdb-path : String
      (if (match target
        [(Windows) debug]
        [_ false])
        (build-package-pdb-path (& artifact-path))
        "")]
    [retired-pdb : String
      (if (and (not debug) (be_facts.compiler-backend-target-windows? target))
        (let
          [sibling : String (build-package-pdb-path (& artifact-path))]
          (if (build-package-file-regular? (& sibling))
            sibling
            ""))
        "")]
    [fingerprint-path : String
      (build-package-runtime-fingerprint-path (& artifact-path))]
    [augmented-asm : String
      (build_run_core.source-tool-augment-assembly-for-target asm target)]
    [tlci-dirty : bool
      (and
        (> (string.string-length (& tlci-path)) 0)
        (not (build-package-file-text-eq? (& tlci-path) (& tlci-text))))]
    (match (build-package-runtime-input-transcript-after-assembler
      tools
      (build-package-runtime-compilation-transcript
        kind
        target
        profile
        mode
        opt-level
        debug
        producer-identity
        extra-v3)
      kind
      target
      (& obj-path)
      (& artifact-path)
      (& link-inputs)
      debug)
      [(Err message)
        (events.report-error message)
        1]
      [(Ok input-transcript)
        (let
          [runtime-dirty : bool
            (or
              (not (string.eq (& retired-pdb) ""))
              (not
                (build-package-runtime-assembly-fresh?
                  tools
                  (& input-transcript)
                  (& asm-path)
                  (& obj-path)
                  (& artifact-path)
                  (& fingerprint-path)
                  (& pdb-path)
                  (& augmented-asm))))]
          (events.compiler-cache-lookup!
            "package-runtime-assembly"
            (& artifact-path)
            (not runtime-dirty))
          (if (and (not runtime-dirty) (not tlci-dirty))
            (begin
              (compiler_driver_core.compiler-driver-reset-file-state!)
              (when
                (events.enabled?)
                (build_run_core.source-tool-link-plan!
                  target
                  (& link-inputs.origins)
                  ""))
              (build-runtime-artifacts!
                (& identity)
                "executable"
                (& asm-path)
                (& obj-path)
                (& artifact-path)
                (& fingerprint-path)
                false)
              (build-artifact! (& identity) "debug-symbols" (& pdb-path) false)
              (build-artifact! (& identity) "tlci" (& tlci-path) false)
              (build-package-announce-freshness
                artifact-path
                tlci-path
                false
                false
                announce))
            (match (build-package-stage-paths-with-tli
              output-dir
              asm-path
              obj-path
              artifact-path
              fingerprint-path
              ""
              tlci-path)
              [(Err message)
                (events.report-error message)
                1]
              [(Ok stage)
                (let
                  [external-fallback : bool false]
                  ;; Defer SIGINT/SIGTERM (or console events) over the link so
                  ;; an interrupted build reaps the linker and its stage.
                  [cancel-mask : i64
                    (if runtime-dirty
                      (build-package-publication-cancel-enter)
                      -1)]
                  [cancel : build_run_core.SourceToolCancel
                    (if (< cancel-mask 0)
                      (build_run_core.SourceToolCancel.NoCancel)
                      (build_run_core.SourceToolCancel.Cancel
                        cancel-mask
                        build-package-publication-cancelled?))]
                  [runtime-status : build_run_core.SourceToolCommandStatus
                    (if runtime-dirty
                      (match (build-package-write-assembly
                        stage.asm
                        augmented-asm
                        target)
                        [(Err message) (Err message)]
                        [(Ok)
                          (build-package-link-assembly
                            tools
                            debug
                            kind
                            (& name)
                            target
                            (& stage.asm)
                            (& stage.obj)
                            (& stage.artifact)
                            link-inputs
                            (build-package-pdb-name (& artifact-path))
                            (&mut external-fallback)
                            (& cancel))])
                      Ok)]
                  (when
                    (>= cancel-mask 0)
                    (let
                      [interrupted : bool
                        (build-package-publication-cancelled? cancel-mask)]
                      (when interrupted (build-package-clean-stage (& stage)))
                      ;; A deferred Linux signal is delivered here. Removing
                      ;; the stage first is best-effort: a signal that arrives
                      ;; after the pending check but before unblocking still
                      ;; finds it. Windows reports its console event.
                      (let
                        [status : i64
                          (build-package-publication-cancel-leave cancel-mask)]
                        (when
                          (!= status 0)
                          (unless
                            interrupted
                            (build-package-clean-stage (& stage))))
                        (when
                          (= status 1)
                          (events.report-error
                            "build: failed to restore cancellation delivery"))
                        (when (!= status 0) (return status))
                        (when interrupted (return 1)))))
                  (match runtime-status
                    [(Err message)
                      (build-package-clean-stage (& stage))
                      (events.report-error message)
                      1]
                    [(Ok)
                      (when
                        external-fallback
                        (match (build-package-command-transcript
                          "external fallback linker"
                          (& tools.linker))
                          [(Err reason)
                            (build-package-clean-stage (& stage))
                            (events.report-error reason)
                            (return 1)]
                          [(Ok external)
                            (set!
                              input-transcript
                              (str_cat.str-cat external input-transcript))]))
                      (compiler_driver_core.compiler-driver-reset-file-state!)
                      (build-package-commit-generated-artifacts
                        (& identity)
                        stage
                        asm-path
                        obj-path
                        artifact-path
                        pdb-path
                        retired-pdb
                        fingerprint-path
                        tlci-path
                        tlci-text
                        input-transcript
                        runtime-dirty
                        tlci-dirty
                        announce)]))])))])))

;; Observe the runtime child while its derived frontend surfaces are live.
;; The later catalog-finish report belongs to the restored parent, which owns
;; admitted mappings but did not perform this runtime's surface hydration.
(define (build-package-runtime-scope-release!
  [scope : compiler_driver_core.CompilerDriverPackageRuntimeScope])
  (:cold) : unit
  (begin
    (cfg
      dependency-tlci-verification
      (unless
        (array-ref scope.released 0)
        (compiler_dependency_tlci.compiler-dependency-tlci-verification-record!
          (owned_view.compiler-owned-shared-view scope.state.load-session)
          "runtime-finished"
          -1)))
    (compiler_driver_core.compiler-driver-package-runtime-scope-release! scope)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-finish-bin-artifacts
    [debug : bool]
    [paths : (& cli_option.CompilerInvocationPaths)]
    [tools : (& native_tools.SourceToolBindings)]
    [scope : compiler_driver_core.CompilerDriverPackageRuntimeScope]
    [manifest-path : (& str)]
    [manifest-dir : (& str)]
    [manifest : (& manifest load.CompilerPkgManifest)]
    [name : String]
    [kind : load.CompilerPkgKind]
    [target : be_state.CompilerBackendTarget]
    [opt-level : i64]
    [profile : pkg_profile.PackageProfile]
    [mode : be_state.CompilerBackendMode]
    [producer-identity : String]
    [entry-path : String]
    [emit-entry : bool]
    [crt-entry : bool]
    [decls : ast.AstDeclList]
    [owned-paths : ast.AstDeclPathList]
    [output-dir : String]
    [asm-path : String]
    [obj-path : String]
    [artifact-path : String]
    [link-inputs : build_run_core.SourceToolLinkInputs]
    [announce : bool]
    [cfgs : sym_i64_env.SymI64Env]
    [stdlib-roots : (& cli_svec.Vec)]
    [session : (&mut BuildPackageLintSession)]
    [lint : (& check_cli_core.SelfhostCheckLint)])
    (:cold) : i64
    (let
      [cfg-digest : String (build-package-runtime-cfg-digest cfgs)]
      [stdlib-inputs : String
        (build-package-stdlib-transcript (& scope.state.load-session))]
      ;; Owned paths are virtual and the entry `main` has none. Snapshot
      ;; their physical provenance before lowering consumes them.
      [diagnostic-source : test_cli_core.TlTestDiagnosticSource
        (test_cli_core.tltest-diagnostic-source
          (string.copy (& entry-path))
          (& decls)
          (& owned-paths))]
      [lowered : compiler_driver_core.ResultCompilerDriverLowered
        (events.compiler-phase
          "lower"
          (& entry-path)
          (compiler_driver_core.compiler-driver-package-runtime-lower
            (&mut scope)
            (owned_view.compiler-owned-shared-view name)
            target
            mode
            decls
            owned-paths
            ;; The check's parse state follows its macro origins; digests
            ;; above and below see the plain cfgs.
            (compiler_check_core.compiler-check-observer-cfgs
              (& session.state)
              cfgs)
            opt-level
            (load.compiler-load-dirname (& entry-path))))]
      ;; A denied lint result of the checked program stops the build before
      ;; any assembly, object, or fingerprint is written.
      [_lint : unit
        (match (& lowered)
          [(Ok _ _ _ _ _ _ lower-state)
            (when
              (build-package-lint-gate! session lint (& entry-path))
              (compiler_driver_core.compiler-driver-release-lower-arenas-after-emit!
                lower-state)
              (build-package-runtime-scope-release! scope)
              (return 1))]
          [(Err _ _) unit])]
      ;; Archive members may reference runtime entry points absent from the
      ;; consumer's IR. Preserve the runtime when linking those members.
      [_archive-runtime : unit
        (compiler_driver_core.compiler-driver-lowered-result-set-archive-runtime!
          (& lowered)
          (or
            (and
              emit-entry
              (build_run_core.source-tool-link-inputs-have-archives?
                (& link-inputs)))
            (compiler_driver_core.compiler-driver-last-hydrated-stdlib?)))]
      [prepared : ResultBuildString
        (match (compiler_driver_core.compiler-driver-emit-lowered-result-with-level-mode-entry-and-crt
          (owned_view.compiler-owned-shared-view entry-path)
          lowered
          target
          true
          mode
          opt-level
          emit-entry
          crt-entry
          false)
          [(Err diag advisories)
            (compiler_driver_core.compiler-driver-print-advisories
              (& advisories))
            (let
              [located : compiler_diagnostic.CompilerDiagnostic
                (build-package-diagnostic-physical
                  (string.copy (& entry-path))
                  (& diagnostic-source)
                  (deref diag))]
              (Err
                (if (events.machine?)
                  (begin
                    (compiler_driver_core.compiler-driver-emit-diagnostic!
                      (& located))
                    "")
                  (test_cli_core.tltest-render-source-diagnostic
                    (string.copy (& entry-path))
                    diagnostic-source
                    located))))]
          [(Ok asm advisories)
            (compiler_driver_core.compiler-driver-print-advisories
              (& advisories))
            (Ok asm)])]
      ;; Capture hydrated archive paths BEFORE releasing the runtime scope,
      ;; which resets the driver file state.
      [final-link-inputs : build_run_core.SourceToolLinkInputs
        (build_run_core.source-tool-link-inputs-with-hydrated-archives
          link-inputs)]
      [_release : unit (build-package-runtime-scope-release! scope)]
      [test-free : bool false]
      [extra-v3 : String
        (match (package_source_core.package-source-scan-manifest-for
          "build"
          manifest-path
          manifest-dir
          (& manifest.entry))
          [(Err _) ""]
          [(Ok sources)
            (match (build-package-v3-extra-inputs
              paths
              manifest-dir
              manifest
              profile
              cfg-digest
              stdlib-roots
              (& sources)
              (&mut test-free))
              [(Ok text) (str_cat.str-cat text stdlib-inputs)]
              [(Err _) ""])])]
      (match prepared
        [(Err message)
          (events.report-error message)
          1]
        [(Ok asm)
          (build-package-finish-assembly-fresh-artifacts
            debug
            tools
            name
            kind
            target
            opt-level
            profile
            mode
            producer-identity
            output-dir
            asm-path
            obj-path
            artifact-path
            final-link-inputs
            ""
            ""
            asm
            extra-v3
            announce)]))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-lib-file-sha256 [path : (& str)])
    (:cold) : (Array u8 32)
    (match (io.try-read-file path)
      [(ErrIoBytes _) (make-array u8 32)]
      [(OkIoBytes contents)
        (let
          [bytes : (__tl_dyn-array u8) (byte_buf.to-array contents)]
          (build-package-bytes-sha256 (& bytes)))])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-lib-pre-sources
    [decls : (& ast.AstDeclList)]
    [raw-paths : (& ast.AstDeclPathList)]
    [owned-paths : (& ast.AstDeclPathList)]
    [entry-path : (& str)]
    [package-name : (& str)]
    [manifest-dir : (& str)]
    [stdlib-roots : (& cli_svec.Vec)]
    [sources : (& cli_svec.Vec)])
    (:cold) : (__tl_dyn-array tli_extract.TliSource)
    (let
      [owned-sources : build_string_i64_map.Map
        (build-package-tlci-source-map sources)]
      [seen-owned : build_string_i64_map.Map
        (build_string_i64_map.with-capacity 16)]
      [mod-names : cli_svec.Vec (cli_svec.new)]
      [owned-list : cli_svec.Vec (cli_svec.new)]
      [raw-list : cli_svec.Vec (cli_svec.new)]
      [count : i64 (ast.ast-decl-list-len decls)]
      ;; Per file: its first `(module ...)` switch or `(module m (...))` body,
      ;; whether a switch is in effect, and whether root declarations other
      ;; than imports exist. Only root declarations get the file's dotted
      ;; fallback module; any other module is added from the checked program.
      [first-modules : (__tl_dyn-array String) (__tl_make-array String count)]
      [switched : (__tl_dyn-array bool) (__tl_make-array bool count)]
      [has-root : (__tl_dyn-array bool) (__tl_make-array bool count)]
      (for [index (iterator.range 0 count)]
        (let
          [raw-p : String (ast.ast-decl-path-list-get raw-paths index "")]
          [owned-p : String (ast.ast-decl-path-list-get owned-paths index "")]
          (when
            (and
              (build-package-tlci-source-owned? (& owned-sources) (& raw-p))
              (> (string.string-length (& owned-p)) 0))
            (let
              [slot : i64
                (match (build_string_i64_map.get
                  (& seen-owned)
                  (string.copy (& owned-p)))
                  [(LookupFound found) found]
                  [(LookupMissing)
                    (let
                      [fresh : i64 (cli_svec.len (& owned-list))]
                      (build_string_i64_map.insert-ref!
                        (&mut seen-owned)
                        (string.copy (& owned-p))
                        fresh)
                      (set! (array-ref first-modules fresh) "")
                      (cli_svec.push-ref!
                        (&mut owned-list)
                        (string.copy (& owned-p)))
                      (cli_svec.push-ref! (&mut raw-list) raw-p)
                      fresh)])]
              (match (ast.ast-decl-list-get decls index (ast.ast-decl-fallback))
                ;; A flat marker naming the root or the file's own dotted module
                ;; (the loader prepends one to moduleless files) selects its
                ;; root declarations.
                [(Module name-id)
                  (let
                    [name : String (ci.intern-str name-id)]
                    [canonical : String
                      (load.compiler-load-canonical-module-id-from-path
                        (& owned-p))]
                    [root? : bool
                      (or
                        (csym.compiler-symbol-root-module-id? name-id)
                        (= (string.string-length (& name)) 0)
                        (string.eq (& name) (& canonical)))]
                    (set! (array-ref switched slot) (not root?))
                    (when
                      (and
                        (not root?)
                        (=
                          (string.string-length
                            (& (array-ref first-modules slot)))
                          0))
                      (set! (array-ref first-modules slot) name)))]
                [(ModuleBody name-id _)
                  (when
                    (=
                      (string.string-length (& (array-ref first-modules slot)))
                      0)
                    (set!
                      (array-ref first-modules slot)
                      (ci.intern-str name-id)))]
                [(Import _ _) unit]
                [_
                  (unless
                    (array-ref switched slot)
                    (set! (array-ref has-root slot) true))])))))
      (for [slot (iterator.range 0 (cli_svec.len (& owned-list)))]
        (let
          [owned-p : String (cli_svec.get (& owned-list) slot "")]
          [explicit : String (string.copy (& (array-ref first-modules slot)))]
          (cli_svec.push-ref!
            (&mut mod-names)
            (if (and
              (> (string.string-length (& explicit)) 0)
              (not (array-ref has-root slot)))
              explicit
              (let
                [canon : String
                  (load.compiler-load-canonical-module-id-from-path (& owned-p))]
                (if (> (string.string-length (& canon)) 0)
                  canon
                  (string.copy package-name)))))))
      (when
        (= (cli_svec.len (& owned-list)) 0)
        (let
          [entry-owned : String
            (load.compiler-load-package-owned-path
              (string.copy package-name)
              manifest-dir
              stdlib-roots
              (string.copy entry-path))]
          [canon : String
            (load.compiler-load-canonical-module-id-from-path (& entry-owned))]
          [mod-name : String
            (if (> (string.string-length (& canon)) 0)
              canon
              (string.copy package-name))]
          (cli_svec.push-ref! (&mut mod-names) mod-name)
          (cli_svec.push-ref! (&mut owned-list) entry-owned)
          (cli_svec.push-ref! (&mut raw-list) (string.copy entry-path))))
      (let
        [n : i64 (cli_svec.len (& owned-list))]
        [out : (__tl_dyn-array tli_extract.TliSource)
          (__tl_make-array tli_extract.TliSource n)]
        (for [i (iterator.range 0 n)]
          (let
            [raw-p : String (cli_svec.get (& raw-list) i "")]
            (set!
              (array-ref out i)
              (tli_extract.TliSource
                (cli_svec.get (& mod-names) i "")
                (cli_svec.get (& owned-list) i "")
                (build-package-lib-file-sha256 (& raw-p))))))
        out))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-lib-snapshot-external-imports!
    [bundle : (&mut tli.TliBundle)]
    [load-state : (& load.CompilerLoadSessionState)])
    (:cold) : unit
    (let
      [mcount : i64 (array-length bundle.modules)]
      (for [m (iterator.range 0 mcount)]
        (let
          [icount : i64 (array-length (array-ref bundle.modules m).imports)]
          (for [i (iterator.range 0 icount)]
            (let
              [imp-name : String
                (string.copy
                  (&
                    (array-ref (array-ref bundle.modules m).imports i).module-name))]
              (match (load.compiler-load-session-state-tli-module-sha256
                load-state
                (& imp-name))
                [(Some ext-digest)
                  (set!
                    (array-ref (array-ref bundle.modules m).imports i).interface-sha256
                    ext-digest)]
                [(None) unit]))))))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-lib-stamp-tlci-companion!
    [bundle : (&mut tli.TliBundle)]
    [tlci-sha256 : (Array u8 32)])
    (:cold) : unit
    (set! bundle.flags (bit-or bundle.flags tli.tli-has-tlci-companion))
    (for [m (iterator.range 0 (array-length bundle.modules))]
      (for [k
        (iterator.range 0 (array-length (array-ref bundle.modules m).macros))]
        (when
          (!=
            (bit-and (array-ref (array-ref bundle.modules m).macros k).flags 1)
            0)
          (set!
            (array-ref (array-ref bundle.modules m).macros k).tlci-catalog-sha256
            tlci-sha256))))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-lib-clean-mods-dir! [mods-dir : (& str)])
    (:cold) : unit
    (match (fs.try-read-dir mods-dir)
      [(ErrIoStringVector _) unit]
      [(OkIoStringVector entries)
        (for [i (iterator.range 0 (fs.string-vector-len (& entries)))]
          (let
            [entry : String (fs.string-vector-get (& entries) i "")]
            [full : String (fs.path-join mods-dir (& entry))]
            (fs.try-remove-file-if-exists (& full))))])
    (fs.try-remove-dir-if-exists mods-dir)
    unit))

(define (build-package-target-is-host?
  [target : be_state.CompilerBackendTarget])
  (:cold) : bool
  (match target
    [(Linux) (cfg windows false true)]
    [(Windows) (cfg windows true false)]))

;; The expanded program carries owned package paths; the export capture
;; selects declarations by the raw source paths of the package source set.
;; Generated declarations keep the owned path of the file that expanded them.
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-lib-checked-raw-paths
    [checked-paths : (& ast.AstDeclPathList)]
    [raw-paths : (& ast.AstDeclPathList)]
    [raw-by-owned : (& build_string_i64_map.Map)])
    (:cold) : ast.AstDeclPathList
    (let
      [count : i64 (ast.ast-decl-path-list-len checked-paths)]
      [out : ast.AstDeclPathList (ast.ast-decl-path-list-with-capacity count)]
      (for [index (iterator.range 0 count)]
        (let
          [owned : String (ast.ast-decl-path-list-get checked-paths index "")]
          [raw : String
            (match (build_string_i64_map.get
              raw-by-owned
              (string.copy (& owned)))
              [(LookupFound slot)
                (ast.ast-decl-path-list-get raw-paths slot "")]
              [(LookupMissing) owned])]
          (ast.ast-decl-path-list-push-with-owner-and-provenance-id
            (&mut out)
            raw
            (ast.ast-decl-path-list-owner-id
              checked-paths
              index
              cbi.compiler-builtin-id-fix-empty)
            (ast.ast-decl-path-list-provenance-id
              checked-paths
              index
              cbi.compiler-builtin-id-fix-empty))))
      out)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-lib-owned-path-slots
    [owned-paths : (& ast.AstDeclPathList)])
    (:cold) : build_string_i64_map.Map
    (let
      [out : build_string_i64_map.Map (build_string_i64_map.with-capacity 16)]
      (for [index (iterator.range 0 (ast.ast-decl-path-list-len owned-paths))]
        (build_string_i64_map.insert-ref!
          (&mut out)
          (ast.ast-decl-path-list-get owned-paths index "")
          index))
      out)))

;; Pin in-bundle import digests (external ones were snapshotted from the load
;; session) and encode. The bytes own every string of the bundle.
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (defenum ResultBuildPackageLibInterface
    (Ok (__tl_dyn-array u8))
    (Err String)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-lib-encode-interface [bundle : (&mut tli.TliBundle)])
    (:cold) : ResultBuildPackageLibInterface
    (if (tli_extract.tli-extract-pin-imports! bundle)
      (ResultBuildPackageLibInterface.Ok (tli_codec.tli-encode-bundle bundle))
      (ResultBuildPackageLibInterface.Err
        "build: TLI import cycle cannot pin module record digests"))))

;; Stamp the companion digest into an encoded interface after the package
;; runtime is gone: decode the owned bytes, stamp, re-pin and re-encode.
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-lib-stamp-interface
    [bytes : (& (__tl_dyn-array u8))]
    [tlci-sha256 : (& (Array u8 32))])
    (:cold) : ResultBuildPackageLibInterface
    (match (tli_codec.tli-decode-bundle bytes)
      [(Err failure)
        (ResultBuildPackageLibInterface.Err
          (str_cat.str-cat
            "build: failed to re-read package tli: "
            (string.copy (& failure.message))))]
      [(Ok decoded)
        (let
          [bundle : tli.TliBundle decoded]
          (build-package-lib-stamp-tlci-companion!
            (&mut bundle)
            (deref tlci-sha256))
          (build-package-lib-encode-interface (&mut bundle)))])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (defenum BuildPackageLibCode
    (InterfaceOnly)
    (Emitted tli_extract.TliPartitionedEmitResult)
    (Failed String)))

;; Lower the checked library and emit its module objects. Lowering arenas are
;; released here on every path; a failure is rendered while the package
;; frontend is still live.
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-lib-lower-and-emit
    [ctx : tc_core.TcContext]
    [env : tc_core.TcTypeEnv]
    [checked-paths : ast.AstDeclPathList]
    [job : tc_core.TcJobState]
    [let-facts : tc_core.TcCheckedLetBindingFactState]
    [bundle : (&mut tli.TliBundle)]
    [mods-dir : (& str)]
    [target : be_state.CompilerBackendTarget]
    [mode : be_state.CompilerBackendMode]
    [request : (& BuildPackageEmitRequest)])
    (:cold) : BuildPackageLibCode
    (let
      [pools : ast.AstNodePoolContext (tc_core.tc-context-pools ctx)]
      [checked-program : ast.AstProgram (tc_core.tc-context-program ctx)]
      [lower-state : lower.CompilerLowerState (lower.compiler-lower-state-new)]
      [lower-mode : lower.CompilerLowerMode
        (compiler_driver_core.compiler-driver-lower-mode-for-target target mode)]
      (lower.compiler-lower-state-enable-module-ownership! lower-state true)
      (lower.compiler-lower-state-set-spmd-package!
        lower-state
        (string.copy (& request.manifest.name)))
      (unsafe
        (ast.ast-node-pool-context-install! pools))
      (let
        [lower-names : lower.LowerNameEnv
          (match (& checked-program)
            [(ast.AstProgram.Program decls-box)
              (lower.lower-name-env-from-decls-with-state
                lower-state
                (& (deref decls-box))
                (& checked-paths)
                ""
                lower.LowerNameEnv.Nil)])]
        (match (events.compiler-phase
          "lower"
          (& request.entry-path)
          (lower.lower-compiler-program-checked-with-names-mode
            lower-state
            ctx
            (tc_core.tc-env-with-cache env)
            checked-program
            checked-paths
            ""
            lower-names
            lower-mode))
          [(Err diag-box)
            (tc_core.tc-checked-let-binding-facts-finish! let-facts)
            (lower.compiler-lower-state-release-arenas! lower-state)
            (BuildPackageLibCode.Failed
              (compiler_driver_core.compiler-driver-emit-or-render-source-diagnostic
                (deref diag-box)))]
          [(Ok whole-program whole-spans lower-owner)
            (tc_core.tc-checked-let-binding-facts-finish! let-facts)
            (let
              [part-result : tli_extract.ResultTliPartitionedEmit
                (events.compiler-phase
                  "emit-modules"
                  (& request.entry-path)
                  (tli_extract.tli-emit-partitioned-modules!
                    bundle
                    ""
                    ""
                    ""
                    whole-program
                    whole-spans
                    lower-owner
                    pools
                    job
                    mods-dir
                    ""
                    target
                    mode
                    (be_facts.compiler-backend-target-windows? target)
                    request.resolved.values.opt-level
                    false))]
              (lower.compiler-lower-state-release-arenas! lower-owner)
              (match part-result
                [(Err message) (BuildPackageLibCode.Failed message)]
                [(Ok emitted) (BuildPackageLibCode.Emitted emitted)]))])))))

(defenum ResultBuildPackageLibraryPlan
  (:must-use)
  (Ok BuildPackageCommitPlan String bool)
  (Err String))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-lib-prepare-publication
    [request : (& BuildPackageEmitRequest)]
    [stage : (& BuildPackageStagePaths)]
    [input-transcript : String]
    [fingerprint-path : (& str)]
    [members : (& cli_svec.Vec)]
    [tlci-text : String]
    [has-tlci : bool])
    (:cold) : ResultBuildPackageLibraryPlan
    (let
      [tlci-dirty : bool
        (and
          has-tlci
          (not
            (build-package-file-text-eq? (& request.tlci-path) (& tlci-text))))]
      (when
        tlci-dirty
        (match (build-package-write-tlci (& stage.tlci) tlci-text)
          [(Err message) (return (Err message))]
          [(Ok) unit]))
      (let
        [interface-plan : BuildPackageCommitPlan
          (build-package-commit-plan-add
            (build-package-commit-plan-new)
            (& request.tli-path)
            (& stage.tli))]
        [plan : BuildPackageCommitPlan
          (build-package-commit-plan-add-tlci
            (if request.interface-only
              interface-plan
              (build-package-commit-plan-add
                (build-package-commit-plan-add
                  interface-plan
                  (& request.asm-path)
                  (& stage.asm))
                (& request.artifact-path)
                (& stage.artifact)))
            (& request.tlci-path)
            (& stage.tlci)
            has-tlci
            tlci-dirty)]
        (when request.interface-only (return (Ok plan "" tlci-dirty)))
        ;; A build that publishes no lint retires the stamp: the warnings it
        ;; held belong to the replaced archive.
        (set!
          plan
          (build-package-commit-plan-add-file
            plan
            (& (build-package-lint-stamp-path (& request.artifact-path)))
            (if (string.eq (& request.lint-stamp) "")
              ""
              (string.copy (& stage.lint)))
            (& stage.lint)))
        (match (build-package-lib-output-fingerprint
          input-transcript
          (& stage.tli)
          (& stage.asm)
          (try
            (build-package-file-digest
              (& stage.artifact)
              "build: cannot fingerprint package runtime artifact"))
          (&
            (cond
              [tlci-dirty (string.copy (& stage.tlci))]
              [has-tlci (string.copy (& request.tlci-path))]
              [else ""])))
          [(Err message) (Err message)]
          [(Ok text digest)
            (match (build_run_core.source-tool-write-file
              (& stage.fingerprint)
              (&
                (str_cat.str-cat
                  text
                  (build-package-lib-member-transcript members)))
              "build: failed to stage package runtime fingerprint")
              [(Err message) (Err message)]
              [(Ok)
                (Ok
                  (build-package-commit-plan-add
                    plan
                    fingerprint-path
                    (& stage.fingerprint))
                  digest
                  tlci-dirty)])])))))

(defenum ResultBuildPackageLibraryPublication
  (:must-use)
  (Ok String bool)
  (Err String))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-lib-commit-under-lock
    [request : (& BuildPackageEmitRequest)]
    [stage : BuildPackageStagePaths]
    [input-transcript : String]
    [fingerprint-path : (& str)]
    [members : (& cli_svec.Vec)]
    [tlci-text : String]
    [has-tlci : bool]
    [cancel-mask : i64])
    (:cold) : ResultBuildPackageLibraryPublication
    (match (build-package-lib-prepare-publication
      request
      (& stage)
      input-transcript
      fingerprint-path
      members
      tlci-text
      has-tlci)
      [(Err message)
        (build-package-clean-stage (& stage))
        (Err message)]
      [(Ok plan digest tlci-dirty)
        (compiler_driver_core.compiler-driver-reset-file-state!)
        (match (build-package-commit-plan-run-checked
          plan
          fs.try-rename
          cancel-mask)
          [(Err message rollback)
            (build-package-clean-stage-after-rollback (& stage) (& rollback))
            (Err
              (build-package-commit-error-message
                message
                (& rollback)
                (& stage.dir)))]
          [(Ok)
            (if (= (build-package-clean-stage-checked (& stage)) 0)
              (Ok digest tlci-dirty)
              (Err
                "build: package archive committed with incomplete stage cleanup"))])])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-lib-publish-staged!
    [request : (& BuildPackageEmitRequest)]
    [stage : BuildPackageStagePaths]
    [input-transcript : String]
    [fingerprint-path : (& str)]
    [members : (& cli_svec.Vec)]
    [tlci-text : String]
    [has-tlci : bool])
    (:cold) : i64
    ;; The emit attempt holds the profile lock across freshness, staging
    ;; and publication, for both native targets and interface-only builds.
    (let
      [archive? : bool (not request.interface-only)]
      [cancel-mask : i64
        (if archive?
          (build-package-publication-cancel-enter)
          -1)]
      [result : ResultBuildPackageLibraryPublication
        (if (and archive? (= cancel-mask -1))
          (begin
            (build-package-clean-stage (& stage))
            (Err
              "build: failed to defer cancellation during archive publication"))
          (build-package-lib-commit-under-lock
            request
            stage
            input-transcript
            fingerprint-path
            members
            tlci-text
            has-tlci
            cancel-mask))]
      (match (& result)
        [(Err message) (events.report-error (string.copy message))]
        [_ unit])
      (let
        [status : i64
          (if (= cancel-mask -1)
            0
            (build-package-publication-cancel-leave cancel-mask))]
        (when
          (= status 1)
          (events.report-error "build: failed to restore cancellation delivery"))
        (when (!= status 0) (return status))
        (match result
          [(Err _) 1]
          [(Ok digest tlci-dirty)
            (build-package-library-artifacts!
              request
              (& digest)
              members
              archive?
              true
              has-tlci
              tlci-dirty)
            (if archive?
              (build-package-announce-freshness
                (string.copy (& request.artifact-path))
                (if has-tlci
                  (string.copy (& request.tlci-path))
                  "")
                true
                tlci-dirty
                request.announce)
              0)])))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-lib-finish-archive!
    [request : (& BuildPackageEmitRequest)]
    [input-transcript : String]
    [stage : BuildPackageStagePaths]
    [mods-dir : String]
    [emitted : tli_extract.TliPartitionedEmitResult]
    [target : be_state.CompilerBackendTarget]
    [fingerprint-path : String]
    [tlci-text : String]
    [has-tlci : bool])
    (:cold) : i64
    (let
      [combined-asm : text_buf.TextBuf (text_buf.empty)]
      (if (= (array-length emitted.asm-files) 0)
        (set!
          combined-asm
          (text_buf.append combined-asm "; empty library package\n"))
        (for [ai (iterator.range 0 (array-length emitted.asm-files))]
          (let
            [mod-asm-path : String
              (fs.path-join (& mods-dir) (& (array-ref emitted.asm-files ai)))]
            (match (io.try-read-file (& mod-asm-path))
              [(io.OkIoBytes chunk)
                (let
                  [chunk-text : String (byte_buf.to-string chunk)]
                  (set! combined-asm (text_buf.append combined-asm chunk-text)))]
              [(io.ErrIoBytes error)
                (build-package-lib-clean-mods-dir! (& mods-dir))
                (build-package-clean-stage (& stage))
                (events.report-error
                  (str_cat.str-cat
                    "build: cannot read package module assembly: "
                    (io.error-message error)))
                (return 1)]))))
      (let
        [asm-text : String (text_buf.render combined-asm)]
        (match (build_run_core.source-tool-write-file
          (& stage.asm)
          (& asm-text)
          "build: failed to stage package library assembly")
          [(Ok) unit]
          [(Err message)
            (build-package-lib-clean-mods-dir! (& mods-dir))
            (build-package-clean-stage (& stage))
            (events.report-error message)
            (return 1)])))
    (match (build_run_core.source-tool-assemble-module-archive
      target
      (& mods-dir)
      (& emitted.asm-files)
      (str_cat.str-cat
        "000_"
        (tli_extract.tli-partition-sanitize-module-filename
          (& request.manifest.name))
        ".s")
      (& stage.artifact))
      [(Err message)
        (build-package-lib-clean-mods-dir! (& mods-dir))
        (build-package-clean-stage (& stage))
        (events.report-error message)
        1]
      [(Ok members)
        (build-package-lib-clean-mods-dir! (& mods-dir))
        (build-package-lib-publish-staged!
          request
          stage
          input-transcript
          (& fingerprint-path)
          (& members)
          tlci-text
          has-tlci)])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-emit-lib-tli!
    [scope : compiler_driver_core.CompilerDriverPackageRuntimeScope]
    [request : (& BuildPackageEmitRequest)]
    [session : (&mut BuildPackageLintSession)]
    [input-transcript : String]
    [decls : ast.AstDeclList]
    [raw-paths : ast.AstDeclPathList]
    [owned-paths : ast.AstDeclPathList]
    [cfgs : sym_i64_env.SymI64Env])
    (:cold) : i64
    (let
      [output-dir : String
        (build-package-output-dir-profile
          (string.copy (& request.manifest-dir))
          (string.copy (& request.manifest.name))
          (pkg_profile.clone-package-profile
            (& request.resolved.values.profile)))]
      [target : be_state.CompilerBackendTarget
        (be_state.clone-compiler-backend-target (& request.target))]
      [mode : be_state.CompilerBackendMode
        (be_state.clone-compiler-backend-mode (& request.mode))]
      [profile : pkg_profile.PackageProfile
        (pkg_profile.clone-package-profile (& request.resolved.values.profile))]
      [fingerprint-path : String
        (build-package-runtime-fingerprint-path (& request.artifact-path))]
      [source-digest : i64
        (match (build-package-tlci-source-digest
          (& request.manifest-path)
          (& request.manifest-dir)
          (& request.lib-sources)
          (& request.producer-identity))
          [(Err message)
            (build-package-runtime-scope-release! scope)
            (events.report-error message)
            (return 1)]
          [(Ok digest) digest])]
      (let
        [pre-sources : (__tl_dyn-array tli_extract.TliSource)
          (build-package-lib-pre-sources
            (& decls)
            (& raw-paths)
            (& owned-paths)
            (& request.entry-path)
            (& request.manifest.name)
            (& request.manifest-dir)
            (& request.resolved.stdlib-bindings)
            (& request.lib-sources))]
        [raw-by-owned : build_string_i64_map.Map
          (build-package-lib-owned-path-slots (& owned-paths))]
        [_capture-fe : unit
          (compiler_driver_core.compiler-driver-package-runtime-capture-frontend!
            (&mut scope))]
        [tc-req : tc_api.TypecheckRequest
          (tc_api.TypecheckRequest
            (owned_view.compiler-owned-shared-view scope.state.load-session)
            (owned_view.compiler-owned-shared-view
              scope.state.typecheck-prefix-cache)
            scope.state.typecheck-state
            (ast.AstProgram.Program (box decls))
            owned-paths
            (cli_svec.clone-vec (& request.resolved.stdlib-bindings))
            (load.compiler-load-dirname (& request.entry-path))
            (compiler_check_core.compiler-check-observer-cfgs
              (& session.state)
              cfgs)
            (tc_core.tc-prefix-default-cache-scope)
            (ast.ast-node-pool-context-capture-active)
            (ci.intern-compat-state-capture-active)
            (tc_core.tc-job-state-semantic-observer scope.state.typecheck-state)
            true)]
        [cfg-digest : (Array u8 32) (tli_extract.tli-extract-cfg-digest cfgs)]
        [records : (__tl_dyn-array tli_extract.TliExtractModule)
          (tli_extract.tli-extract-open-modules (& tc-req) (& pre-sources))]
        [job : tc_core.TcJobState scope.state.typecheck-state]
        [let-facts : tc_core.TcCheckedLetBindingFactState
          (tc_core.tc-job-state-checked-let-binding-facts job)]
        [target-triple : String
          (tli_cli.tli-sysroot-target-triple
            (build_run_core.source-tool-backend-target-cfg target))]
        [stage : BuildPackageStagePaths
          (match (build-package-stage-paths-with-tli
            (string.copy (& output-dir))
            (string.copy (& request.asm-path))
            (string.copy (& request.obj-path))
            (string.copy (& request.artifact-path))
            (string.copy (& fingerprint-path))
            (string.copy (& request.tli-path))
            (string.copy (& request.tlci-path)))
            [(Err message)
              (build-package-runtime-scope-release! scope)
              (events.report-error message)
              (return 1)]
            [(Ok s) s])]
        [mods-dir : String (fs.path-join (& stage.dir) "mods")]
        [templates : tli_extract.TliPackageTemplates (None)]
        (unless
          (build-mkdir-ok? (& mods-dir))
          (build-package-runtime-scope-release! scope)
          (build-package-clean-stage (& stage))
          (events.report-error
            (str_cat.str-cat
              "build: failed to create module stage dir "
              mods-dir))
          (return 1))
        (tc_core.tc-checked-let-binding-facts-begin! let-facts false)
        (match (events.compiler-phase
          "typecheck"
          (& request.entry-path)
          (tli_extract.tli-typecheck-for-extract-and-lower-with-templates
            tc-req
            true
            (&mut templates)))
          [(or (Partial diagnostics _ _ _) (Err diagnostics))
            ;; The diagnostic names package-runtime sources: render it first.
            (let
              [message : String
                (if (events.machine?)
                  (begin
                    (compiler_driver_core.compiler-driver-emit-diagnostics!
                      (& (__tl-box-place diagnostics)))
                    "")
                  (compiler_driver_core.compiler-driver-render-source-diagnostic
                    (compiler_diagnostic.compiler-diagnostic-list-first
                      (& (__tl-box-place diagnostics)))))]
              (tc_core.tc-global-call-effects-finish! job)
              (tc_core.tc-checked-let-binding-facts-finish! let-facts)
              (build-package-runtime-scope-release! scope)
              (build-package-lib-clean-mods-dir! (& mods-dir))
              (build-package-clean-stage (& stage))
              (events.report-error message)
              1)]
          [(Ok _ ctx env checked-paths)
            ;; A denied lint result stops the library before extraction,
            ;; lowering, or any staged artifact is committed.
            (when
              (build-package-lint-gate!
                session
                (& request.lint)
                (& request.entry-path))
              (tc_core.tc-global-call-effects-finish! job)
              (tc_core.tc-checked-let-binding-facts-finish! let-facts)
              (build-package-runtime-scope-release! scope)
              (build-package-lib-clean-mods-dir! (& mods-dir))
              (build-package-clean-stage (& stage))
              (return 1))
            ;; Preflight has succeeded or found no test material. Commit
            ;; its proof and the warnings with the archive they belong to.
            (when
              (and
                (not request.interface-only)
                (> (string.string-length (& request.lint-stamp)) 0))
              (match (build_run_core.source-tool-write-file
                (& stage.lint)
                (&
                  (str_cat.str-cat-scoped
                    request.lint-stamp
                    (build-package-validation-field request)
                    session.rendered))
                "build: failed to stage package lint stamp")
                [(Ok) unit]
                [(Err message)
                  (tc_core.tc-global-call-effects-finish! job)
                  (tc_core.tc-checked-let-binding-facts-finish! let-facts)
                  (build-package-runtime-scope-release! scope)
                  (build-package-lib-clean-mods-dir! (& mods-dir))
                  (build-package-clean-stage (& stage))
                  (events.report-error message)
                  (return 1)]))
            (tc_core.tc-checked-let-binding-facts-freeze! let-facts)
            (let
              ;; Capture the expanded program: a `: Decls` or `: Module`
              ;; macro's generated `defmacro` exists only after expansion,
              ;; and the companion catalog must carry it.
              [checked-decls : ast.AstDeclList
                (match (tc_core.tc-context-program ctx)
                  [(ast.AstProgram.Program decls-box) (deref decls-box)])]
              [exports : ResultBuildPackageTlciExports
                (build-package-tlci-capture-exports
                  (&
                    (compiler_tlci_native_producer.tlci-native-source-context-new
                      (tc_core.tc-context-pools ctx)
                      (ci.intern-compat-state-capture-active)))
                  (& request.manifest)
                  (& request.resolved.stdlib-bindings)
                  mode
                  (& checked-decls)
                  (build-package-lib-checked-raw-paths
                    (& checked-paths)
                    (& raw-paths)
                    (& raw-by-owned))
                  (& request.manifest-dir)
                  (& request.lib-sources))]
              [macro-names : (__tl_dyn-array String)
                (match (& exports)
                  [(Ok _ names _ _)
                    (let
                      [n : i64 (array-length names)]
                      [dst : (__tl_dyn-array String) (__tl_make-array String n)]
                      (for [i (iterator.range 0 n)]
                        (set!
                          (array-ref dst i)
                          (string.copy (& (array-ref names i)))))
                      dst)]
                  [(Err message)
                    (tc_core.tc-global-call-effects-finish! job)
                    (tc_core.tc-checked-let-binding-facts-finish! let-facts)
                    (build-package-runtime-scope-release! scope)
                    (build-package-lib-clean-mods-dir! (& mods-dir))
                    (build-package-clean-stage (& stage))
                    (events.report-error message)
                    (return 1)])]
              [all-sources : (__tl_dyn-array tli_extract.TliSource)
                (tli_extract.tli-extract-add-package-template-sources
                  (& templates)
                  (tli_extract.tli-extract-add-generated-sources
                    ctx
                    (& checked-paths)
                    (& pre-sources)))]
              [all-records : (__tl_dyn-array tli_extract.TliExtractModule)
                (tli_extract.tli-extract-extend-records records (& all-sources))]
              [companion : tli_extract.TliPackageCompanionBinding
                (tli_extract.TliPackageCompanionBinding
                  (> (array-length macro-names) 0)
                  (make-array u8 32)
                  macro-names)]
              [bundle : tli.TliBundle
                (tli_extract.tli-extract-checked-with-companion
                  ctx
                  env
                  (& checked-paths)
                  (& all-sources)
                  all-records
                  (& cfg-digest)
                  0
                  (string.copy (& request.producer-identity))
                  target-triple
                  true
                  (& companion))]
              (match (tli_extract.tli-extract-package-templates!
                (&mut bundle)
                (& all-sources)
                (& request.manifest.name)
                (& templates)
                (tc_core.tc-context-pools ctx))
                [(Ok) unit]
                [(Err message)
                  (tc_core.tc-global-call-effects-finish! job)
                  (tc_core.tc-checked-let-binding-facts-finish! let-facts)
                  (build-package-runtime-scope-release! scope)
                  (build-package-lib-clean-mods-dir! (& mods-dir))
                  (build-package-clean-stage (& stage))
                  (io.print-error message)
                  (return 1)])
              (build-package-lib-snapshot-external-imports!
                (&mut bundle)
                (& scope.state.load-session))
              (tc_core.tc-global-call-effects-finish! job)
              (let
                [code : BuildPackageLibCode
                  (if request.interface-only
                    (begin
                      (tc_core.tc-checked-let-binding-facts-finish! let-facts)
                      (BuildPackageLibCode.InterfaceOnly))
                    (build-package-lib-lower-and-emit
                      ctx
                      env
                      checked-paths
                      job
                      let-facts
                      (&mut bundle)
                      (& mods-dir)
                      target
                      mode
                      request))]
                ;; The extracted bundle still names package-runtime strings: encode it
                ;; while the runtime is live, so finishing reads only owned bytes.
                [interface : ResultBuildPackageLibInterface
                  (build-package-lib-encode-interface (&mut bundle))]
                (match (& code)
                  [(Failed message)
                    (build-package-runtime-scope-release! scope)
                    (build-package-lib-clean-mods-dir! (& mods-dir))
                    (build-package-clean-stage (& stage))
                    (events.report-error (string.copy message))
                    (return 1)]
                  [_ unit])
                (match (& interface)
                  [(Err message)
                    (build-package-runtime-scope-release! scope)
                    (build-package-lib-clean-mods-dir! (& mods-dir))
                    (build-package-clean-stage (& stage))
                    (events.report-error (string.copy message))
                    (return 1)]
                  [_ unit])
                ;; Finishing reads only owned capture text and interface bytes, so lowering
                ;; (released by the emit) and the package frontend retire first.
                (build-package-runtime-scope-release! scope)
                (let
                  [tlci-emitted : BuildPackageTlciEmitted
                    (build-package-tlci-emit-optional
                      exports
                      (string.copy (& request.producer-identity))
                      source-digest)]
                  (match tlci-emitted
                    [(Err message)
                      (build-package-lib-clean-mods-dir! (& mods-dir))
                      (build-package-clean-stage (& stage))
                      (events.report-error message)
                      1]
                    [_
                      (let
                        [has-tlci : bool
                          (match (& tlci-emitted)
                            [(SomeTlci _ _) true]
                            [_ false])]
                        [stamped : ResultBuildPackageLibInterface
                          (match (& tlci-emitted)
                            [(SomeTlci _ digest)
                              (match (& interface)
                                [(Ok bytes)
                                  (build-package-lib-stamp-interface
                                    bytes
                                    digest)]
                                [(Err message)
                                  (ResultBuildPackageLibInterface.Err
                                    (string.copy message))])]
                            [_ interface])]
                        [tlci-text : String
                          (match tlci-emitted
                            [(SomeTlci text _) text]
                            [_ ""])]
                        (match stamped
                          [(Err message)
                            (build-package-lib-clean-mods-dir! (& mods-dir))
                            (build-package-clean-stage (& stage))
                            (events.report-error message)
                            (return 1)]
                          [(Ok encoded-arr)
                            (let
                              [encoded-buf : byte_buf.ByteBuf
                                (byte_buf.from-array encoded-arr)]
                              (match (io.try-write-file
                                (& stage.tli)
                                (byte_buf.as-bytes (& encoded-buf)))
                                [(OkIoUnit) unit]
                                [(ErrIoUnit err)
                                  (build-package-lib-clean-mods-dir!
                                    (& mods-dir))
                                  (build-package-clean-stage (& stage))
                                  (events.report-error
                                    (str_cat.str-cat
                                      "build: failed to write package tli: "
                                      (io.error-message err)))
                                  (return 1)]))])
                        (match code
                          [(Emitted emitted)
                            (build-package-lib-finish-archive!
                              request
                              input-transcript
                              stage
                              mods-dir
                              emitted
                              target
                              fingerprint-path
                              tlci-text
                              has-tlci)]
                          [_
                            (build-package-lib-clean-mods-dir! (& mods-dir))
                            (build-package-lib-publish-staged!
                              request
                              stage
                              ""
                              ""
                              (& (cli_svec.new))
                              tlci-text
                              has-tlci)]))]))))])))))

(define (build-package-doctest-paths
  [owner : (& str)]
  [paths : ast.AstDeclPathList])
  (:cold) : ast.AstDeclPathList
  (let
    [owner-id : i64
      (ast.ast-decl-path-list-owner-id
        (& paths)
        0
        cbi.compiler-builtin-id-fix-empty)]
    [provenance-id : i64
      (ast.ast-decl-path-list-provenance-id
        (& paths)
        0
        cbi.compiler-builtin-id-fix-empty)]
    (match (ast.ast-decl-path-list-step paths)
      [(Nil) (ast.ast-decl-path-list-new)]
      [(Cons path rest)
        (let
          [tail : ast.AstDeclPathList (build-package-doctest-paths owner rest)]
          (if (build-package-tlci-stdlib-path? owner path)
            tail
            (ast.ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
              path
              owner-id
              provenance-id
              tail)))])))

(defstruct BuildPackageValidationProof
  (id String)
  (inputs String))

(define (build-package-closure-doctest-status
  [owner : String]
  [entry-path : String]
  [target : be_state.CompilerBackendTarget]
  [profile : pkg_profile.PackageProfile]
  [stdlib-roots : cli_svec.Vec]
  [cfg-names : (& cfg-names cli_svec.Vec)]
  [graph-cfgs : (& cfg_core.CompilerCfgSnapshot)]
  [graph-roots : (& cli_svec.Vec)]
  [manifest-dir : String]
  [deps : load.CompilerPkgDeps]
  [emit-entry : bool]
  [debug? : bool])
  (:cold) : i64
  (load.compiler-load-session-set-package-profile!
    (load.compiler-load-serial-test-session-state)
    profile)
  (match (compiler_driver_core.compiler-driver-load-package-discovery-paths
    entry-path
    target
    cfg-names
    graph-cfgs
    graph-roots
    (& stdlib-roots)
    (& manifest-dir)
    (& deps)
    emit-entry
    true
    debug?)
    [(Err diag)
      (events.report-error
        (compiler_driver_core.compiler-driver-emit-or-render-source-diagnostic
          (deref diag)))
      1]
    [(Ok paths)
      (let
        [state (load.compiler-load-serial-test-session-state)]
        [_
          (unless
            emit-entry
            (load.compiler-load-session-record-disk-inputs! (&mut state)))]
        [status
          (doc_test.doc-test-report-status
            (doc_test.doc-test-typecheck-package-paths-with-roots-and-cfg
              (build-package-doctest-paths (& owner) paths)
              stdlib-roots
              manifest-dir
              deps
              (compiler_check_core.compiler-check-package-config
                (compiler_driver_core.compiler-driver-target-cfgs-with-debug
                  target
                  (target_cfg.compiler-target-user-cfgs cfg-names)
                  debug?)
                (cfg_core.compiler-cfg-snapshot-to-env graph-cfgs)
                (cli_svec.clone-vec graph-roots))))]
        ;; The private library worker appends its reads after all public
        ;; events. NUL cannot occur in NDJSON or in a filesystem path.
        (unless
          emit-entry
          (let
            [ledger
              (load.compiler-load-session-state-source-provider-finish!
                (&mut state))]
            (when
              (and
                (= status 0)
                (not (source_overlay.compiler-source-ledger-failed? (& ledger))))
              (let
                [separator
                  (byte_buf.to-string
                    (byte_buf.push (byte_buf.new) (cast 0 : u8)))]
                [rows (build-package-lib-source-transcript "" (& ledger) true)]
                (when
                  (!=
                    (events.write-guarded
                      1
                      (& (str_cat.str-cat-scoped separator rows separator)))
                    0)
                  (return 1))))))
        status)]))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (defstruct BuildPackageEmitRequest
    (tools native_tools.SourceToolBindings)
    (manifest-path String)
    (manifest load.CompilerPkgManifest)
    (resolved load.ResolvedCompilerConfig)
    (target be_state.CompilerBackendTarget)
    (mode be_state.CompilerBackendMode)
    (producer-identity String)
    (entry-path String)
    (manifest-dir String)
    (kind load.CompilerPkgKind)
    (asm-path String)
    (obj-path String)
    (artifact-path String)
    (tli-path String)
    (tlci-path String)
    (lib-input-transcript String)
    (lib-sources cli_svec.Vec)
    (manifest-link-inputs build_run_core.SourceToolLinkInputs)
    (dep-link-inputs build_run_core.SourceToolLinkInputs)
    (emit-entry bool)
    (compile-cfgs cfg_core.CompilerCfgSnapshot)
    (announce bool)
    (graph-cfgs cfg_core.CompilerCfgSnapshot)
    (graph-roots cli_svec.Vec)
    (invocation cli_option.CompilerInvocationPaths)
    (interface-only bool)
    (validation-deps load.CompilerPkgDeps)
    (validate-tests bool)
    (validation BuildPackageValidationProof)
    ;; The configured lint this artifact publishes from its production check.
    (lint check_cli_core.SelfhostCheckLint)
    ;; A library's lint stamp header, or none when its build publishes no
    ;; lint; the stamp beside the archive must start with it to be replayed.
    (lint-stamp String)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-validation-field
    [request : (& BuildPackageEmitRequest)])
    (:cold) : String
    (let
      [key
        (build-package-validation-key
          (& request.validation.id)
          (& request.validation.inputs))]
      (build-package-transcript-field
        "validation"
        (if (string.eq (& key) "")
          ""
          (str_cat.str-cat-scoped key request.validation.inputs))))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  ;; Prediction and archive reuse require the same validation and lint
  ;; evidence. Only a confirmed hit may print the stored warnings.
  (define (build-package-lib-accept-stamp!
    [request : (& BuildPackageEmitRequest)]
    [replay : bool])
    (:cold) : bool
    (match (build-package-lint-stamp
      (& request.artifact-path)
      (& request.lint-stamp)
      request.validate-tests
      (& request.validation.id))
      [(Unreplayable) false]
      [(Clean) true]
      [(Warnings rendered)
        (when replay (check_cli_core.selfhost-check-print-lint rendered))
        true])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-library-artifacts!
    [request : (& BuildPackageEmitRequest)]
    [archive-digest : (& str)]
    [members : (& cli_svec.Vec)]
    [runtime-dirty : bool]
    [tli-dirty : bool]
    [has-tlci : bool]
    [tlci-dirty : bool]) : unit
    (when
      (events.enabled?)
      (let
        [identity : BuildArtifactIdentity
          (build-artifact-identity
            (& request.manifest.name)
            (be_state.clone-compiler-backend-target (& request.target))
            (pkg_profile.clone-package-profile
              (& request.resolved.values.profile)))]
        (when
          (not (string.eq archive-digest ""))
          (events.archive-artifact!
            (& identity.name)
            (& identity.target)
            (& identity.profile)
            (& request.artifact-path)
            runtime-dirty
            (& build_run_core.source-tool-archive-route)
            (&
              (build_run_core.source-tool-archive-profile
                (be_state.clone-compiler-backend-target (& request.target))))
            archive-digest
            members)
          (build-artifact!
            (& identity)
            "assembly"
            (& request.asm-path)
            runtime-dirty)
          (build-artifact!
            (& identity)
            "runtime-inputs"
            (&
              (build-package-runtime-fingerprint-path (& request.artifact-path)))
            runtime-dirty))
        (build-artifact! (& identity) "tli" (& request.tli-path) tli-dirty)
        (when
          has-tlci
          (build-artifact! (& identity) "tlci" (& request.tlci-path) tlci-dirty))))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (defenum ResultBuildPackageEmit
    (Finished i64)
    (Preflight cli_svec.Vec bool)
    ;; The archive predicted fresh was stale: retry with the lint scanned.
    (Rescan)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (clone-result-build-package-emit
    [value : (& value ResultBuildPackageEmit)])
    (:cold) : ResultBuildPackageEmit
    (match value
      [(Finished status) (Finished status)]
      [(Preflight inline-sources doctests)
        (Preflight (cli_svec.clone-vec inline-sources) doctests)]
      [(Rescan) (Rescan)])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-emit-attempt-unlocked
    [request : (& BuildPackageEmitRequest)]
    [check-closure : bool]
    [predict : bool])
    (:cold) : ResultBuildPackageEmit
    (let
      [home : arena.Arena (arena.current)]
      (with-scratch
        (let
          [scope : compiler_driver_core.CompilerDriverPackageRuntimeScope
            (unsafe
              ;; unsafe: installs the global load session; replaced before this arena ends
              (compiler_driver_core.compiler-driver-package-runtime-scope-new-with-paths
                home
                (& request.invocation)))]
          [result : ResultBuildPackageEmit
            (in-arena
              home
              (unsafe
                ;; unsafe: the runtime scope owns the loaded frontend and TLI catalogs
                (build-package-emit-one-in-runtime-scope
                  (owned_view.compiler-owned-shared-view scope)
                  request
                  check-closure
                  predict)))]
          (unsafe
            ;; unsafe: restores the enclosing load session before the scratch arena ends
            (match (& result)
              [(Preflight _ _)
                (compiler_driver_core.compiler-driver-package-runtime-scope-release!
                  scope)]
              [_ (build-package-runtime-scope-release! scope)]))
          result)))))

(define (build-package-profile-lock-path [output-dir : (& str)])
  (:cold) : String
  (str_cat.str-cat (string.copy output-dir) ".typelisp-artifact.lock"))

;; Each package profile shares its artifact names across compiler processes.
;; Keep the guard beside the profile directory so clean can remove its outputs.
;; Hold it from freshness through publication, with preflight workers between
;; attempts.
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-emit-attempt
    [request : (& BuildPackageEmitRequest)]
    [check-closure : bool])
    (:cold) : ResultBuildPackageEmit
    (let
      [output-dir : String (fs.dirname (& request.artifact-path))]
      [guard : String (build-package-profile-lock-path (& output-dir))]
      [lock : fs.FsFileLock
        (match (fs.file-lock-acquire (& guard))
          [(OkFsFileLock value) value]
          [(ErrFsFileLock error)
            (events.report-error
              (str_cat.str-cat
                "build: lock package artifact directory: "
                (io.error-message error)))
            (return (Finished 1))])]
      [result : ResultBuildPackageEmit
        (if (build-mkdir-ok? (& output-dir))
          (match (build-package-emit-attempt-unlocked
            request
            check-closure
            true)
            [(Rescan)
              (build-package-emit-attempt-unlocked request check-closure false)]
            [(Finished status) (Finished status)]
            [(Preflight inline-sources doctests)
              (Preflight inline-sources doctests)])
          (begin
            (events.report-error
              (str_cat.str-cat
                "build: failed to create package output directory "
                output-dir))
            (Finished 1)))]
      (match (fs.file-lock-release lock)
        [(OkIoUnit) result]
        [(ErrIoUnit error)
          (events.report-error
            (str_cat.str-cat
              "build: unlock package artifact directory: "
              (io.error-message error)))
          (Finished 1)]))))

(define (build-package-finish-job!
  [name : (& str)]
  [manifest-path : (& str)]
  [target : (& str)]
  [profile : (& str)]
  [status : i64]) : i64
  (when
    (events.enabled?)
    (with-scratch
      (let
        [out : events.EventRecord (events.begin-record "package-result")]
        (events.string-field (&mut out) "package" name)
        (events.cache-path-field (&mut out) "manifest_path" manifest-path)
        (events.string-field (&mut out) "target" target)
        (events.string-field (&mut out) "profile" profile)
        (events.int-field (&mut out) "exit_code" status)
        (events.finish-record! out))))
  status)

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-emit-one-with-surface
    [request : (&mut BuildPackageEmitRequest)])
    (:cold) : i64
    (match (build-package-emit-attempt request request.validate-tests)
      [(Finished status) status]
      [(Preflight inline-sources doctests)
        (let
          [record (not (string.eq (& request.lib-input-transcript) ""))]
          [state (load.compiler-load-serial-test-session-state)]
          [_
            (when
              record
              (load.compiler-load-session-record-disk-inputs! (&mut state)))]
          [inline-status : i64
            (test_cli_core.tltest-inline-typecheck-package-sources-with-cfg
              inline-sources
              (cli_svec.clone-vec (& request.resolved.stdlib-bindings))
              (string.copy (& request.manifest-dir))
              (string.copy (& request.manifest.name))
              (load.clone-compiler-pkg-deps (& request.validation-deps))
              (cfg_core.compiler-cfg-snapshot-to-env (& request.compile-cfgs))
              (cfg_core.compiler-cfg-snapshot-to-env (& request.graph-cfgs))
              (& request.graph-roots)
              "typecheck-prefix-inline-build-package"
              test_cli_core.TlTestInlineObserve.Unobserved)]
          (when
            record
            (let
              [ledger
                (load.compiler-load-session-state-source-provider-finish!
                  (&mut state))]
              (if (source_overlay.compiler-source-ledger-failed? (& ledger))
                (set! request.validation.id "")
                (set!
                  request.validation.inputs
                  (build-package-lib-source-transcript "" (& ledger) true)))))
          (when (not (= inline-status 0)) (return inline-status))
          (compiler_driver_core.compiler-driver-reset-file-state!)
          (ci.intern-persistent-arena-reset!)
          (when
            doctests
            (let
              ;; Only the dependency view changes for the worker. Cloning
              ;; the whole manifest here would follow lint declarations
              ;; whose intern storage the inline preflight has retired.
              [production
                (replace!
                  request.manifest.deps
                  (load.clone-compiler-pkg-deps (& request.validation-deps)))]
              [status : i64
                (build-package-run-doctest-worker
                  (& request.resolved)
                  (string.copy (& request.manifest-path))
                  (& request.manifest)
                  (& request.graph-cfgs)
                  (& request.graph-roots)
                  (& request.invocation)
                  (&mut request.validation))]
              (set! request.manifest.deps production)
              (when (not (= status 0)) (return status))
              (compiler_driver_core.compiler-driver-reset-file-state!)
              (ci.intern-persistent-arena-reset!)))
          (match (build-package-emit-attempt request false)
            [(Finished status) status]
            [(or (Preflight _ _) (Rescan))
              (events.report-error "build: package preflight did not complete")
              1]))]
      [(Rescan)
        (events.report-error "build: package lint rescan did not complete")
        1])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  ;; One artifact's observed production check: the observer installed on
  ;; its typecheck job and lint's collector.
  (defstruct BuildPackageLintSession
    (state compiler_check_core.CompilerCheckObserverState)
    (collector lint_driver_core.SelfhostLintMustUseCollector)
    ;; The published findings as the lint stamp stores them, once the gate
    ;; passed.
    (rendered String)
    ;; Whether a configured lint skipped its scan for an archive predicted
    ;; fresh.
    (pending bool)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  ;: End the artifact's check and publish its configured lint result:
  ;: warnings are printed, and true means the policy denies it, so the
  ;: caller commits nothing.
  (define (build-package-lint-gate!
    [session : (&mut BuildPackageLintSession)]
    [lint : (& check_cli_core.SelfhostCheckLint)]
    [path : (& str)])
    (:cold) : bool
    (compiler_check_core.compiler-check-observer-finish!
      (replace!
        session.state
        compiler_check_core.CompilerCheckObserverState.Idle))
    (lint_driver_core.selfhost-lint-collector-finish-unsafe!
      (&mut session.collector)
      true)
    (let
      [report : check_cli_core.SelfhostCheckLintReport
        (check_cli_core.selfhost-check-package-lint-report
          lint
          (replace!
            session.collector
            (lint_driver_core.selfhost-lint-must-use-collector path)))]
      (check_cli_core.selfhost-check-print-lint
        (string.copy (& report.rendered)))
      (set! session.rendered (build-package-lint-stamp-findings (& report)))
      report.denied)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-emit-one-in-runtime-scope
    [scope : compiler_driver_core.CompilerDriverPackageRuntimeScope]
    [request : (& BuildPackageEmitRequest)]
    [check-closure : bool]
    [predict : bool])
    (:cold) : ResultBuildPackageEmit
    (let
      ;; As `check` lints its package: a configured lint collects every
      ;; package source the one check reaches. When the library archive
      ;; already answers the build, its scan is skipped; a load that proves
      ;; it stale after all asks for a rescan.
      [pending : bool
        (and
          predict
          (check_cli_core.selfhost-check-lint-configured? (& request.lint))
          (build-package-lib-predicted-fresh? request))]
      [collector : lint_driver_core.SelfhostLintMustUseCollector
        (if pending
          (lint_driver_core.selfhost-lint-must-use-collector
            (& request.entry-path))
          (build-package-lint-collector request))]
      [_track : unit
        (lint_driver_core.selfhost-lint-collector-track-unsafe!
          (&mut collector)
          (tc_core.tc-job-state-unused-unsafe scope.state.typecheck-state))]
      [facts-arena : arena.Arena (arena.make)]
      [state : compiler_check_core.CompilerCheckObserverState
        (compiler_check_core.compiler-check-observer-begin!
          scope.state.typecheck-state
          (if pending
            compiler_check_core.CompilerCheckObserver.Unobserved
            (check_cli_core.selfhost-check-must-use-observer
              (& request.lint)
              (& collector)
              (arena.raw-handle facts-arena))))]
      [session : BuildPackageLintSession
        (BuildPackageLintSession state collector "" pending)]
      [released : i64
        (unsafe
          (cast (ptr->int (__tl_array-data scope.released)) : i64))]
      [result : ResultBuildPackageEmit
        (build-package-emit-one-observed
          scope
          request
          check-closure
          (&mut session))]
      ;; A check that ended before the gate delivers nothing. A failure path
      ;; that released the runtime scope released its job with it; the flag
      ;; outlives the scope, as the caller's own release reads it.
      (unless
        (unsafe
          (ptr-read (int->ptr (cast released : u64) : (Ptr bool))))
        (begin
          (compiler_check_core.compiler-check-observer-abandon! session.state)
          (lint_driver_core.selfhost-lint-collector-finish-unsafe!
            (&mut session.collector)
            false)))
      (arena.destroy-safe! facts-arena)
      result)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  ;: Whether the library archive `request` publishes is fresh before its load:
  ;: its outputs exist, its stored fingerprint opens with `request`'s inputs,
  ;: every source its build read has the bytes it read, and its stamp
  ;: proves the requested checks. The load's own freshness check stays the
  ;: authority; this only lets a configured lint skip its scan.
  (define (build-package-lib-predicted-fresh?
    [request : (& BuildPackageEmitRequest)])
    (:cold) : bool
    (let
      [fingerprint-path : String
        (build-package-runtime-fingerprint-path (& request.artifact-path))]
      (unless
        (and
          (build-package-kind-lib?
            (load.clone-compiler-pkg-kind (& request.kind)))
          (not request.interface-only)
          (build-package-file-regular? (& request.tli-path))
          (build-package-file-regular? (& request.asm-path))
          (build-package-file-regular? (& request.artifact-path))
          (build-package-lib-accept-stamp! request false))
        (return false))
      (match (load.compiler-load-try-read-file-text (& fingerprint-path))
        [(ErrIoString _) false]
        [(OkIoString text)
          (let
            [base : i64 (string.string-length (& request.lib-input-transcript))]
            (and
              (>= (string.string-length (& text)) base)
              (string.eq
                (string.substring-view (& text) 0 base)
                (& request.lib-input-transcript))
              (build-package-transcript-sources-unchanged? (& text) base false)))]))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  ;: The artifact's lint collector, as `check` collects its package's.
  (define (build-package-lint-collector [request : (& BuildPackageEmitRequest)])
    (:cold) : lint_driver_core.SelfhostLintMustUseCollector
    (check_cli_core.selfhost-check-package-lint-collector
      (& request.lint)
      (& request.entry-path)
      (& request.manifest-path)
      (& request.manifest-dir)
      (& request.manifest)
      (& request.resolved.values)
      (&
        (lint_driver_core.selfhost-lint-package-import-roots
          (& request.entry-path)
          (& request.manifest-dir)
          (& request.resolved.stdlib-bindings)))
      (cfg_core.compiler-cfg-snapshot-to-env (& request.compile-cfgs)))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-emit-one-observed
    [scope : compiler_driver_core.CompilerDriverPackageRuntimeScope]
    [request : (& BuildPackageEmitRequest)]
    [check-closure : bool]
    [session : (&mut BuildPackageLintSession)])
    (:cold) : ResultBuildPackageEmit
    (let
      [cfgs : sym_i64_env.SymI64Env
        (cfg_core.compiler-cfg-snapshot-to-env (& request.compile-cfgs))]
      [is-lib : bool
        (build-package-kind-lib?
          (load.clone-compiler-pkg-kind (& request.kind)))]
      [req-target : be_state.CompilerBackendTarget
        (be_state.clone-compiler-backend-target (& request.target))]
      (match (compiler_driver_core.compiler-driver-package-runtime-open-tli!
        (& scope)
        (& request.entry-path)
        (& request.manifest-dir)
        (& request.manifest.deps)
        req-target
        (& request.resolved.stdlib-bindings)
        cfgs
        (cfg_core.compiler-cfg-snapshot-to-env (& request.graph-cfgs))
        (& request.graph-roots)
        request.resolved.values.opt-level
        (not is-lib))
        [(Err diag)
          (build_run_core.source-tool-report-package-diagnostic (deref diag))
          (return (Finished 1))]
        [(Ok) unit])
      (let
        [capture-inputs : bool (and is-lib (not request.interface-only))]
        [_install : unit
          (when
            capture-inputs
            (load.compiler-load-session-state-source-provider-install!
              (&mut scope.state.load-session)
              (source_overlay.compiler-source-overlay-empty
                (string.copy (& request.invocation.cwd)))))]
        [loaded : load.ResultCompilerLoadWithPaths
          (compiler_driver_core.compiler-driver-package-runtime-load
            (owned_view.compiler-owned-shared-view scope)
            (string.copy (& request.entry-path))
            (cli_svec.clone-vec (& request.resolved.stdlib-bindings))
            (string.copy (& request.manifest-dir))
            (load.clone-compiler-pkg-deps (& request.manifest.deps))
            request.emit-entry
            (compiler_check_core.compiler-check-observer-cfgs
              (& session.state)
              cfgs))]
        [input-transcript : String
          (if capture-inputs
            (let
              [ledger : source_overlay.CompilerSourceLedger
                (load.compiler-load-session-state-source-provider-finish!
                  (&mut scope.state.load-session))]
              (build-package-lib-source-transcript
                (&
                  (str_cat.str-cat
                    (string.copy (& request.lib-input-transcript))
                    (build-package-stdlib-transcript
                      (& scope.state.load-session))))
                (& ledger)
                false))
            "")]
        [verify-lib-deps? : bool
          (cfg
            dependency-tlci-verification
            (and
              (>
                (load.compiler-pkg-dep-list-count
                  (&
                    (load.compiler-pkg-deps-list
                      (load.clone-compiler-pkg-deps (& request.manifest.deps)))))
                0)
              request.invocation.verify-dependency-tlci)
            false)]
        (match loaded
          [(Err diag)
            (events.report-error
              (compiler_driver_core.compiler-driver-emit-or-render-source-diagnostic
                (deref diag)))
            (Finished 1)]
          [(Ok decls paths _ seen)
            (events.compiler-cache-lookup!
              "prebuilt-stdlib"
              (& request.entry-path)
              (load.compiler-load-session-state-tli-stdlib-hydrated?
                (& scope.state.load-session)))
            (let
              [archive : BuildPackageArchiveFreshness
                (if (and
                  capture-inputs
                  (not verify-lib-deps?)
                  (> (string.string-length (& input-transcript)) 0))
                  (let
                    ;; A fresh archive also needs the stamp of the lint this
                    ;; build publishes; another lint rebuilds and gates it.
                    [freshness : BuildPackageArchiveFreshness
                      (match (build-package-lib-fresh-archive
                        (string.copy (& input-transcript))
                        (& request.tli-path)
                        (& request.asm-path)
                        (& request.artifact-path)
                        (& request.tlci-path)
                        (&
                          (build-package-runtime-fingerprint-path
                            (& request.artifact-path)))
                        (match (& request.target)
                          [(Windows) true]
                          [(Linux) false]))
                        [(Fresh digest members)
                          (if (build-package-lib-accept-stamp! request true)
                            (Fresh digest members)
                            (Stale))]
                        [(Stale) (Stale)])]
                    (events.compiler-cache-lookup!
                      "package-library"
                      (& request.artifact-path)
                      (match (& freshness)
                        [(Fresh _ _) true]
                        [(Stale) false]))
                    freshness)
                  (Stale))]
              (match archive
                [(Fresh digest members)
                  (build-package-library-artifacts!
                    request
                    (& digest)
                    (& members)
                    false
                    false
                    (build-package-file-regular? (& request.tlci-path))
                    false)
                  (return
                    (Finished
                      (build-package-announce-freshness
                        (string.copy (& request.artifact-path))
                        (if (build-package-file-regular? (& request.tlci-path))
                          (string.copy (& request.tlci-path))
                          "")
                        false
                        false
                        request.announce)))]
                [(Stale) unit]))
            ;; A stale archive needs the lint the skipped scan would have
            ;; collected.
            (when session.pending (return (Rescan)))
            (when
              check-closure
              (let
                [files : cli_svec.Vec
                  (package_source_core.package-source-reachable-owned-files
                    (&
                      (load.compiler-load-package-reachable-paths
                        (& request.entry-path)
                        (& paths)
                        seen))
                    (& request.manifest-dir)
                    (& request.resolved.stdlib-bindings)
                    (& request.invocation))]
                [inline-sources : cli_svec.Vec (cli_svec.new)]
                [doctests : bool false]
                (for [index (iterator.range 0 (cli_svec.len (& files)))]
                  (let
                    [path : String (cli_svec.get (& files) index "")]
                    (match (test_cli_core.tltest-discover-inline-tests (& path))
                      [(Readable found)
                        (when
                          found
                          (cli_svec.push-ref!
                            (&mut inline-sources)
                            (string.copy (& path))))]
                      [(Unreadable)
                        (events.report-error
                          (compiler_driver_core.compiler-driver-emit-or-render-source-diagnostic
                            (deref
                              (load.compiler-load-source-read-diagnostic
                                (& path)))))
                        (return (Finished 1))])
                    (unless
                      doctests
                      (match (doc_test.doc-test-discover-package-file (& path))
                        [(Readable has-examples) (set! doctests has-examples)]
                        [(Unreadable)
                          (events.report-error
                            (compiler_driver_core.compiler-driver-emit-or-render-source-diagnostic
                              (deref
                                (load.compiler-load-source-read-diagnostic
                                  (& path)))))
                          (return (Finished 1))]))))
                (when
                  (or doctests (> (cli_svec.len (& inline-sources)) 0))
                  (return (Preflight inline-sources doctests)))))
            (let
              [owned-paths : ast.AstDeclPathList
                (load.compiler-load-package-owned-paths-for-decls
                  (& request.manifest.name)
                  (& request.manifest-dir)
                  (& request.resolved.stdlib-bindings)
                  (& request.entry-path)
                  (& decls)
                  (& paths))]
              (if is-lib
                (Finished
                  (build-package-emit-lib-tli!
                    scope
                    request
                    session
                    input-transcript
                    decls
                    paths
                    owned-paths
                    cfgs))
                (let
                  [_
                    (match (build-package-validate-fetched-extern-links
                      (& request.invocation)
                      (& decls)
                      (& paths))
                      [(Err failure)
                        (build-package-print-failure failure)
                        (return (Finished 1))]
                      [(Ok _) unit])]
                  [metadata-link-inputs : build_run_core.SourceToolLinkInputs
                    (build_run_core.source-tool-link-inputs-from-decls
                      (& decls)
                      (& paths))]
                  [effective-link-inputs : build_run_core.SourceToolLinkInputs
                    (build-package-effective-link-inputs
                      (& request.manifest-link-inputs)
                      (& metadata-link-inputs)
                      (& request.dep-link-inputs))]
                  [crt-entry : bool
                    (and
                      request.emit-entry
                      (build_run_core.source-tool-linux-crt-entry?
                        (be_state.clone-compiler-backend-target
                          (& request.target))
                        effective-link-inputs))]
                  (Finished
                    (build-package-finish-bin-artifacts
                      request.resolved.values.debug
                      (& request.invocation)
                      (& request.tools)
                      scope
                      (& request.manifest-path)
                      (& request.manifest-dir)
                      (& request.manifest)
                      (string.copy (& request.manifest.name))
                      (load.clone-compiler-pkg-kind (& request.kind))
                      (be_state.clone-compiler-backend-target
                        (& request.target))
                      request.resolved.values.opt-level
                      (pkg_profile.clone-package-profile
                        (& request.resolved.values.profile))
                      (be_state.clone-compiler-backend-mode (& request.mode))
                      (string.copy (& request.producer-identity))
                      (string.copy (& request.entry-path))
                      request.emit-entry
                      crt-entry
                      decls
                      owned-paths
                      (build-package-output-dir-profile
                        (string.copy (& request.manifest-dir))
                        (string.copy (& request.manifest.name))
                        (pkg_profile.clone-package-profile
                          (& request.resolved.values.profile)))
                      (string.copy (& request.asm-path))
                      (string.copy (& request.obj-path))
                      (string.copy (& request.artifact-path))
                      effective-link-inputs
                      request.announce
                      cfgs
                      (& request.resolved.stdlib-bindings)
                      session
                      (& request.lint))))))])))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-emit-one-mode
    [tools : (& native_tools.SourceToolBindings)]
    [manifest-path : String]
    [manifest : load.CompilerPkgManifest]
    [node : BuildPackageNodeConfig]
    [graph-options : (& cli_option.CliCompileOptions)]
    [dep-link-inputs : build_run_core.SourceToolLinkInputs]
    [catalog-deps : load.CompilerPkgDepList]
    [producer-identity : String]
    [announce : bool]
    [interface-only : bool]
    [validation : BuildPackageValidation])
    (:cold) : i64
    (if (events.enabled?)
      (let
        [name : String (string.copy (& manifest.name))]
        [path : String (string.copy (& manifest-path))]
        [compiler (build-package-node-compiler (& node))]
        [target : String
          (build_run_core.source-tool-target-name
            (build_run_core.source-tool-backend-target
              (target_cfg.clone-compiler-target-cfg (& compiler.values.target))))]
        [profile : String
          (pkg_profile.package-profile-name
            (pkg_profile.clone-package-profile (& compiler.values.profile)))]
        [status : i64
          (build-package-emit-one-job
            tools
            manifest-path
            manifest
            node
            graph-options
            dep-link-inputs
            catalog-deps
            producer-identity
            announce
            interface-only
            validation)]
        (build-package-finish-job!
          (& name)
          (& path)
          (& target)
          (& profile)
          status))
      (build-package-emit-one-job
        tools
        manifest-path
        manifest
        node
        graph-options
        dep-link-inputs
        catalog-deps
        producer-identity
        announce
        interface-only
        validation))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (build-package-emit-one-job
    [tools : (& native_tools.SourceToolBindings)]
    [manifest-path : String]
    [manifest : load.CompilerPkgManifest]
    [node : BuildPackageNodeConfig]
    [graph-options : (& cli_option.CliCompileOptions)]
    [dep-link-inputs : build_run_core.SourceToolLinkInputs]
    [catalog-deps : load.CompilerPkgDepList]
    [producer-identity : String]
    [announce : bool]
    [interface-only : bool]
    [validation : BuildPackageValidation])
    (:cold) : i64
    (let
      ;; The artifact's configured lint: its baseline starts here, and its
      ;; inputs head the library's lint stamp, never its fingerprint.
      [lint-identity : String (build-package-lint-identity (& node))]
      [lint-storage (__tl_make-array lint_baseline.Run 1)]
      [run : i64
        (match (& node)
          [(Unlinted _) 0]
          [(Linted config)
            (match (check_cli_core.selfhost-check-start-lint
              config
              (& graph-options.paths.cwd)
              (& (load.compiler-load-dirname (& manifest-path)))
              (&mut lint-storage))
              [(Ready value) value]
              [(Failed status) (return status)])])]
      [parts : BuildPackageNodeParts (build-package-node-parts node run)]
      [resolved : load.ResolvedCompilerConfig parts.resolved]
      [check-lint : check_cli_core.SelfhostCheckLint parts.lint]
      [production-deps : load.CompilerPkgDeps
        (build_run_core.source-tool-package-deps-view
          (& manifest.deps)
          (package_dep_core.PackageDepContext.NormalContext)
          (target_cfg.clone-compiler-target-cfg (& resolved.values.target)))]
      [validate-tests : bool
        (match (& validation)
          [(ValidateRoot _ _) true]
          [(ValidateAcquired)
            (not (build-package-declares-test-only? (& manifest.deps)))])]
      [validation-id : String
        (match (& validation)
          [(ValidateRoot _ id) (string.copy id)]
          [(ValidateAcquired)
            (if validate-tests
              "validated"
              "")])]
      [validation-deps : load.CompilerPkgDeps
        (match validation
          [(ValidateRoot deps _) deps]
          [(ValidateAcquired)
            (load.clone-compiler-pkg-deps (& production-deps))])]
      [catalog-deps : load.CompilerPkgDepList
        (load.compiler-pkg-deps-list
          (build_run_core.source-tool-package-deps-view
            (& (load.compiler-pkg-deps-from-list catalog-deps))
            (package_dep_core.PackageDepContext.NormalContext)
            (target_cfg.clone-compiler-target-cfg (& resolved.values.target))))]
      ;; Emission, archives, public TLCI, link inputs, and freshness see only
      ;; the production view.
      [manifest : load.CompilerPkgManifest
        (build-package-manifest-with-deps manifest production-deps)]
      [target : be_state.CompilerBackendTarget
        (build_run_core.source-tool-backend-target
          (target_cfg.clone-compiler-target-cfg (& resolved.values.target)))]
      [mode : be_state.CompilerBackendMode
        (build_run_core.source-tool-backend-mode
          (cli_option.clone-cli-backend-mode (& resolved.values.backend-mode)))]
      [opt-level : i64 resolved.values.opt-level]
      [profile : pkg_profile.PackageProfile
        (pkg_profile.clone-package-profile (& resolved.values.profile))]
      ;; Windows package DAG nodes are serial same-process compiles; keep only
      ;; persistent cache floors between dependency and root emits.
      [_ : unit
        (cfg
          windows
          (compiler_driver_core.compiler-driver-reset-file-state!)
          unit)]
      [manifest-dir : String (load.compiler-load-dirname manifest-path)]
      [compile-context : BuildPackageCompileContext
        (build-package-compile-context (& manifest-dir) manifest)]
      [entry-path : String
        (load.compiler-load-join-root-path
          (owned_view.compiler-owned-shared-view manifest-dir)
          (owned_view.compiler-owned-shared-view manifest.entry))]
      [name : String (owned_view.compiler-owned-shared-view manifest.name)]
      [kind : load.CompilerPkgKind manifest.kind]
      [asm-path : String
        (build-package-asm-path-profile (& manifest-dir) (& name) profile)]
      [obj-path : String
        (build-package-obj-path-profile
          (& manifest-dir)
          (& name)
          profile
          target)]
      [artifact-paths : BuildPackageArtifactPaths
        (build-package-artifact-paths
          (& manifest-dir)
          (& name)
          kind
          profile
          target)]
      [artifact-path : String
        (build-package-runtime-artifact-path (& artifact-paths))]
      [tli-path : String (string.copy (& artifact-paths.tli))]
      [tlci-path : String
        (build-package-host-tlci-artifact-path artifact-paths)]
      [_reset-file-state : unit
        (compiler_driver_core.compiler-driver-reset-file-state!)]
      [_package-artifact-profile : unit
        (load.compiler-load-session-set-package-profile!
          (load.compiler-load-serial-test-session-state)
          profile)]
      [_dependency-catalogs : unit
        (compiler_dependency_tlci.compiler-dependency-tlci-prepare-deps!
          (load.compiler-load-serial-test-session-state)
          (owned_view.compiler-owned-shared-view manifest-dir)
          (load.compiler-pkg-deps-from-list catalog-deps))]
      (if (or
        (> (string.string-length compile-context.error) 0)
        (not
          (build-mkdir-ok?
            (&
              (load.compiler-load-join-root-path
                (string.copy (& manifest-dir))
                "target")))))
        (let
          [message : String
            (if (> (string.string-length compile-context.error) 0)
              compile-context.error
              (str_cat.str-cat
                "build: failed to create package output directory "
                (build-package-output-dir-profile manifest-dir name profile)))]
          (events.report-error message)
          1)
        (let
          [compile-cfgs : sym_i64_env.SymI64Env
            (build-package-compile-cfgs
              target
              compile-context.root-compiler
              (& resolved.values.cfgs)
              resolved.values.debug)]
          [lib-sources : cli_svec.Vec
            (if (build-package-kind-lib? kind)
              (match (package_source_core.package-source-scan-manifest-for
                "build"
                (& manifest-path)
                (& manifest-dir)
                (& manifest.entry))
                [(Err message)
                  (events.report-error message)
                  (return 1)]
                [(Ok sources) sources])
              (cli_svec.new))]
          [test-free (string.eq (& validation-id) "validated")]
          [lib-input-transcript : String
            (if (and (build-package-kind-lib? kind) (not interface-only))
              (match (build-package-v3-extra-inputs
                (& graph-options.paths)
                (& manifest-dir)
                (& manifest)
                profile
                (build-package-runtime-cfg-digest compile-cfgs)
                (& resolved.stdlib-bindings)
                (& lib-sources)
                (&mut test-free))
                [(Err message)
                  (events.report-error message)
                  (return 1)]
                [(Ok extra-v3)
                  (match (build-package-runtime-input-transcript
                    resolved.values.debug
                    tools
                    (load.CompilerPkgKind.CompilerPkgKindLib)
                    target
                    profile
                    mode
                    opt-level
                    (string.copy (& producer-identity))
                    (& asm-path)
                    (& obj-path)
                    (& artifact-path)
                    (& (build_run_core.source-tool-link-inputs-empty))
                    (str_cat.str-cat
                      (build-package-transcript-field "partitioned-tli" "true")
                      extra-v3))
                    [(Err message)
                      (events.report-error message)
                      (return 1)]
                    [(Ok transcript) transcript])])
              "")]
          ;; Only an alias-free, test-free library has no preflight inputs
          ;; beyond the production fingerprint. Skipped checks stay empty.
          [proof-id
            (if (or test-free (string.eq (& validation-id) ""))
              validation-id
              (str_cat.str-cat-scoped lib-input-transcript validation-id))]
          (let
            [manifest-link-inputs : build_run_core.SourceToolLinkInputs
              (build_run_core.build-package-manifest-link-inputs
                (& manifest.link)
                (& manifest-dir)
                (&
                  (build_run_core.build-package-link-owner
                    (& manifest.name)
                    (& manifest-path)))
                target)]
            [emit-entry : bool (build-package-kind-entry? kind)]
            [invocation : cli_option.CompilerInvocationPaths
              (cli_option.compiler-invocation-paths-with-debug
                (& graph-options.paths)
                resolved.values.debug)]
            (build-package-emit-one-with-surface
              (&mut
                (BuildPackageEmitRequest
                  (native_tools.clone-source-tool-bindings tools)
                  manifest-path
                  manifest
                  resolved
                  target
                  mode
                  producer-identity
                  entry-path
                  manifest-dir
                  kind
                  asm-path
                  obj-path
                  artifact-path
                  tli-path
                  tlci-path
                  lib-input-transcript
                  lib-sources
                  manifest-link-inputs
                  dep-link-inputs
                  emit-entry
                  (cfg_core.compiler-cfg-snapshot-from-env compile-cfgs)
                  announce
                  (cfg_core.compiler-cfg-snapshot-from-env
                    (load.compiler-pkg-graph-cfgs
                      (build_run_core.source-tool-backend-target-cfg target)
                      (& graph-options.cfgs)
                      (and graph-options.has-debug graph-options.debug)))
                  (cli_svec.clone-vec (& graph-options.stdlib-roots))
                  invocation
                  interface-only
                  validation-deps
                  validate-tests
                  (BuildPackageValidationProof proof-id "")
                  check-lint
                  (if (string.eq (& lint-identity) "")
                    ""
                    (build-package-transcript-field "lint" lint-identity)))))))))))

(cfg
  (not
    (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci))
  (define (build-package-emit-one-mode
    [_tools : (& native_tools.SourceToolBindings)]
    [_manifest-path : String]
    [_manifest : load.CompilerPkgManifest]
    [_node : BuildPackageNodeConfig]
    [_graph-options : (& cli_option.CliCompileOptions)]
    [_dep-link-inputs : build_run_core.SourceToolLinkInputs]
    [_catalog-deps : load.CompilerPkgDepList]
    [_producer-identity : String]
    [_announce : bool]
    [_interface-only : bool]
    [_validation : BuildPackageValidation])
    (:cold) : i64
    (events.report-error
      "build: package emission requires checked frontend surface support")
    1))

(define (build-package-dependency-catalog-finish [status : i64])
  (:cold) : i64
  (let
    [state : load.CompilerLoadSessionState
      (load.compiler-load-serial-test-session-state)]
    (compiler_dependency_tlci.compiler-dependency-tlci-verification-finish!
      (owned_view.compiler-owned-shared-view state))
    (match (load.compiler-load-session-state-dependency-catalog-release! state)
      [(Ok) status]
      [(Err message)
        (events.report-error
          (str_cat.str-cat
            "build: failed to release dependency catalog mapping: "
            message))
        (if (= status 0)
          1
          status)])))

(define (build-package-worker-args-with-flag
  [paths : (& cli_option.CompilerInvocationPaths)]
  [worker-flag : String]
  [manifest-path : String]
  [config : (& load.ResolvedCompilerConfig)]
  [manifest : (& load.CompilerPkgManifest)])
  (:cold) : process.ProcessStringList
  (let
    [args0 : process.ProcessStringList
      (if paths.unified-worker
        (process.args-single "build")
        (process.args-empty))]
    [args1 : process.ProcessStringList
      (build_run_core.source-tool-args-append args0 (& worker-flag))]
    [args2 : process.ProcessStringList
      (build_run_core.source-tool-worker-append-option
        args1
        "--manifest-path"
        manifest-path)]
    [args3 : process.ProcessStringList
      (build_run_core.source-tool-worker-append-option
        args2
        "--target"
        (cli_option.cli-option-target-name
          (target_cfg.clone-compiler-target-cfg (& config.values.target))))]
    [args4 : process.ProcessStringList
      (build_run_core.source-tool-worker-append-option
        args3
        "--backend-mode"
        (cli_option.cli-option-backend-mode-name
          (cli_option.clone-cli-backend-mode (& config.values.backend-mode))))]
    [args5 : process.ProcessStringList
      (build_run_core.source-tool-worker-append-option
        args4
        "--profile"
        (pkg_profile.package-profile-name
          (pkg_profile.clone-package-profile (& config.values.profile))))]
    [args6 : process.ProcessStringList
      (build_run_core.source-tool-worker-append-option
        args5
        "--opt-level"
        (cli_option.cli-option-opt-level-name config.values.opt-level))]
    [debug-args : process.ProcessStringList
      (if config.values.debug
        (build_run_core.source-tool-args-append args6 "--debug")
        args6)]
    [args7 : process.ProcessStringList debug-args]
    [args8 : process.ProcessStringList
      (build_run_core.source-tool-worker-append-invocation
        (build_run_core.source-tool-worker-append-manifest args7 manifest)
        paths)]
    (build_run_core.source-tool-worker-append-values
      (build_run_core.source-tool-worker-append-values
        (build_run_core.source-tool-worker-append-config-origins args8 config)
        (& config.stdlib-bindings)
        "--stdlib-root")
      (& config.values.cfgs)
      "--cfg")))

(define (build-package-worker-append-cache-remote
  [args : process.ProcessStringList]
  [remote : (& events.CacheRemote)]) : process.ProcessStringList
  (if (string.eq (& remote.component) "")
    args
    (build_run_core.source-tool-args-append
      (build_run_core.source-tool-worker-append-option
        args
        "--worker-cache-remote"
        (string.copy (& remote.component)))
      (&
        (if remote.public?
          "1"
          "0")))))

;; A fetched library has no package dependencies. For a leaf that reads
;; only its checkout and embedded or admitted stdlib roots, pass the proof
;; for each of those checkouts once. Local sources can name arbitrary disk
;; paths, so keep the enclosing proofs if a local stdlib is in scope.
(define (build-package-worker-source-scopes
  [paths : (& paths cli_option.CompilerInvocationPaths)]
  [checkout-root : (& str)]
  [roots : (& cli_svec.Vec)]
  [graph-roots : (& cli_svec.Vec)])
  (:cold) : fs.FsStringVector
  (let
    [scopes : fs.FsStringVector (fs.string-vector-new)]
    [implicit
      (source_overlay.compiler-source-canonical-path (& paths.cwd) "stdlib")]
    [count (cli_svec.len roots)]
    (fs.string-vector-push! (&mut scopes) (string.copy checkout-root))
    (unless
      (load.compiler-load-source-absent? (& implicit))
      (fs.string-vector-push! (&mut scopes) implicit))
    (for [i (iterator.range 0 (+ count (cli_svec.len graph-roots)))]
      (let
        [root
          (if (< i count)
            (cli_svec.get roots i "")
            (cli_svec.get graph-roots (- i count) ""))]
        (fs.string-vector-push!
          (&mut scopes)
          (source_overlay.compiler-source-canonical-path (& paths.cwd) (& root)))))
    scopes))

(define (build-package-worker-append-proofs
  [args : process.ProcessStringList]
  [paths : (& paths cli_option.CompilerInvocationPaths)]
  [manifest-path : (& str)]
  [leaf : bool]
  [roots : (& cli_svec.Vec)]
  [graph-roots : (& cli_svec.Vec)])
  (:cold) : process.ProcessStringList
  (when (= paths.fetched-sources.indexes.len 0) (return args))
  (let
    [manifest
      (source_overlay.compiler-source-canonical-path
        (& paths.cwd)
        manifest-path)]
    [own (load.compiler-load-fetched-source-index paths (& manifest))]
    (when
      (or (not leaf) (< own 0))
      (return
        (build_run_core.source-tool-worker-append-source-inventories
          args
          (& paths.fetched-sources))))
    (let
      [scopes
        (build-package-worker-source-scopes
          paths
          (& (array-ref paths.fetched-sources.indexes.slots own).root)
          roots
          graph-roots)]
      [count (fs.string-vector-len (& scopes))]
      (for [i (iterator.range 1 count)]
        (when
          (<
            (load.compiler-load-fetched-source-index
              paths
              (& (fs.string-vector-get (& scopes) i "")))
            0)
          (return
            (build_run_core.source-tool-worker-append-source-inventories
              args
              (& paths.fetched-sources)))))
      (for [i (iterator.range 0 paths.fetched-sources.indexes.len)]
        (let
          [index : (& paths package_cache_core.PackageSourceIndex)
            (& (array-ref paths.fetched-sources.indexes.slots i))]
          (for [j (iterator.range 0 count)]
            (let
              [scope (fs.string-vector-get (& scopes) j "")]
              (when
                (or
                  (source_overlay.compiler-source-path-under?
                    (& scope)
                    (& index.root))
                  (source_overlay.compiler-source-path-under?
                    (& index.root)
                    (& scope)))
                (set!
                  args
                  (build_run_core.source-tool-worker-append-source-inventory
                    args
                    index))
                (break))))))
      args)))

(define (build-package-worker-command
  [tools : (& native_tools.SourceToolBindings)]
  [manifest-path : String]
  [manifest : (& load.CompilerPkgManifest)]
  [config : (& load.ResolvedCompilerConfig)]
  [graph-options : (& cli_option.CliCompileOptions)]
  [provenance : (& BuildPackageSourceProvenance)]
  [artifact : (& BuildPackageNodeConfig)])
  (:cold) : process.ProcessCommand
  (let
    [proofs
      (build-package-worker-append-proofs
        (process.args-empty)
        (& graph-options.paths)
        (& manifest-path)
        true
        (& config.stdlib-bindings)
        (& graph-options.stdlib-roots))]
    [args : process.ProcessStringList
      (build-package-worker-args-with-flag
        (& graph-options.paths)
        "--package-worker"
        manifest-path
        config
        manifest)]
    (set!
      args
      (process.args-append
        (build_run_core.source-tool-worker-append-tools args tools)
        proofs))
    (match provenance
      [(Fetched _ _ remote)
        (set! args (build-package-worker-append-cache-remote args remote))]
      [(Local) unit])
    (set! args (build-package-worker-append-lint args artifact))
    (process.command-with-cwd
      (process.command
        (string.copy (& graph-options.paths.executable))
        (build_run_core.source-tool-worker-append-values
          (build_run_core.source-tool-worker-append-values
            (if graph-options.debug
              (build_run_core.source-tool-args-append args "--graph-debug")
              args)
            (& graph-options.cfgs)
            "--graph-cfg")
          (& graph-options.stdlib-roots)
          "--graph-stdlib-root"))
      (string.copy (& tools.cwd)))))

(define (build-package-doctest-worker-command
  [manifest-path : String]
  [config : (& load.ResolvedCompilerConfig)]
  [manifest : (& load.CompilerPkgManifest)]
  [graph-cfgs : (& cfg_core.CompilerCfgSnapshot)]
  [graph-roots : (& cli_svec.Vec)]
  [paths : (& cli_option.CompilerInvocationPaths)])
  (:cold) : build_run_core.ResultSourceToolWorkerCommand
  (let
    [proofs
      (build-package-worker-append-proofs
        (process.args-empty)
        paths
        (& manifest-path)
        (match (& manifest.kind)
          [(CompilerPkgKindLib) true]
          [_ false])
        (& config.stdlib-bindings)
        graph-roots)]
    [args : process.ProcessStringList
      (process.args-append
        (build-package-worker-args-with-flag
          paths
          "--package-doctest-worker"
          manifest-path
          config
          manifest)
        proofs)]
    (for [index (iterator.range 0 graph-cfgs.len)]
      (set!
        args
        (build_run_core.source-tool-worker-append-option
          args
          "--graph-cfg"
          (string.copy (& (array-ref graph-cfgs.slots index))))))
    (build_run_core.source-tool-command-with-manifest-inputs
      (process.command-with-cwd
        (process.command
          (string.copy (& paths.executable))
          (build_run_core.source-tool-worker-append-values
            (build-package-worker-append-cache-remote
              args
              (& events.cache-remote))
            graph-roots
            "--graph-stdlib-root"))
        (string.copy (& paths.cwd)))
      (& (load.compiler-load-serial-test-session-state))
      1
      (byte_buf.new)
      (events.machine?)
      (& manifest.deps))))

(define (build-package-run-doctest-worker
  [resolved : (& load.ResolvedCompilerConfig)]
  [manifest-path : String]
  [manifest : (& load.CompilerPkgManifest)]
  [graph-cfgs : (& cfg_core.CompilerCfgSnapshot)]
  [graph-roots : (& cli_svec.Vec)]
  [paths : (& cli_option.CompilerInvocationPaths)]
  [validation : (&mut BuildPackageValidationProof)])
  (:cold) : i64
  (let
    [command : process.ProcessCommand
      (match (build-package-doctest-worker-command
        manifest-path
        resolved
        manifest
        graph-cfgs
        graph-roots
        paths)
        [(Ok command) command]
        [(Err failure)
          (build_run_core.source-tool-report-worker-manifest-failure failure)
          (return 1)])]
    (match (process.output command)
      [(OkProcessOutput output)
        (when
          (build-package-kind-lib?
            (load.clone-compiler-pkg-kind (& manifest.kind)))
          (let
            [at (string.index-of-byte (& output.stdout) 0 (cast 0 : u8))]
            [end (- (string.string-length (& output.stdout)) 1)]
            (if (and
              (>= at 0)
              (> end at)
              (=
                (string.index-of-byte (& output.stdout) (+ at 1) (cast 0 : u8))
                end))
              (set!
                validation.inputs
                (str_cat.str-cat-scoped
                  validation.inputs
                  (string.substring (& output.stdout) (+ at 1) (- end (+ at 1)))))
              (set! validation.id ""))
            (when
              (>= at 0)
              (set! output.stdout (string.substring (& output.stdout) 0 at)))))
        (if (events.machine?)
          (begin
            (events.relay! (& (process.output-stdout (& output))))
            (build_run_core.source-tool-stderr-write
              (process.output-stderr (& output))))
          (build_run_core.source-tool-forward-output (& output)))
        (process.output-status output)]
      [(ErrProcessOutput error)
        (events.report-error
          (str_cat.str-cat
            "build: failed to run package doctest worker: "
            (process.error-message error)))
        1])))

(define (build-package-worker-run-from
  [idx : i64]
  [count : i64]
  [producer-identity : String])
  (:cold) : i64
  (match (build-package-worker-config-from idx count)
    [(Err message)
      (events.report-error message)
      1]
    [(Ok config)
      (if (build-package-kind-lib? config.manifest.kind)
        (let
          [catalog-deps : load.CompilerPkgDepList
            (load.clone-compiler-pkg-dep-list (& config.manifest.deps.ordered))]
          [node : BuildPackageNodeConfig
            (match (build-package-worker-node
              config.resolved
              (& config.lint-fields)
              (& config.lint-rules))
              [(Ok node) node]
              [(Err message)
                (events.report-error message)
                (return 1)])]
          (load.compiler-command-session-finish
            (load.compiler-command-session-enter-with-manifests
              (& config.graph-options.paths)
              (__tl_make-array
                (load.compiler-package-manifest-input
                  (& config.manifest-path)
                  (& config.manifest))))
            (build-package-dependency-catalog-finish
              (build-package-emit-one-mode
                (& config.tools)
                config.manifest-path
                config.manifest
                node
                (& config.graph-options)
                (build_run_core.source-tool-link-inputs-empty)
                catalog-deps
                producer-identity
                true
                false
                (ValidateAcquired)))))
        (begin
          (events.report-error
            "build: package worker can only build staticlib packages")
          1))]))

(define (build-package-doctest-worker-run-from [idx : i64] [count : i64])
  (:cold) : i64
  (match (build-package-worker-config-from idx count)
    [(Err message)
      (events.report-error message)
      1]
    [(Ok config)
      (set! config.graph-options.paths.debug-info config.resolved.values.debug)
      (let
        [session : load.CompilerCommandSession
          (load.compiler-command-session-enter-with-manifests
            (& config.graph-options.paths)
            (load.compiler-package-manifest-input-array
              (& config.inputs)
              (& config.manifest-path)
              (& config.manifest)))]
        [manifest-dir : String
          (load.compiler-load-dirname config.manifest-path)]
        [entry-path : String
          (load.compiler-load-join-root-path
            (string.copy (& manifest-dir))
            config.manifest.entry)]
        (load.compiler-command-session-finish
          session
          (build-package-closure-doctest-status
            config.manifest.name
            entry-path
            (build_run_core.source-tool-backend-target
              config.resolved.values.target)
            config.resolved.values.profile
            config.resolved.stdlib-bindings
            (& config.resolved.values.cfgs)
            (&
              (cfg_core.compiler-cfg-snapshot-from-env
                (target_cfg.compiler-target-user-cfgs
                  (& config.graph-options.cfgs))))
            (& config.graph-options.stdlib-roots)
            manifest-dir
            config.manifest.deps
            (build-package-kind-entry? config.manifest.kind)
            config.resolved.values.debug)))]))

(define (build-package-deps-built?
  [manifest-dir : String]
  [deps : load.CompilerPkgDepList]
  [built : (& built build_string_i64_map.Map)])
  (:cold) : bool
  ;; A node waits only on its production dependencies. An acquired library's
  ;; test-only declarations are never part of its consumer's graph.
  (for [index (iterator.range 0 (load.compiler-pkg-dep-list-count deps))]
    (let
      [dep : load.CompilerPkgDep (load.compiler-pkg-dep-list-at deps index)]
      (unless
        dep.activation.test-only
        (match (build_string_i64_map.get
          built
          (build-package-dep-manifest-path (& manifest-dir) (& dep)))
          [(LookupFound _) unit]
          [(LookupMissing) (return false)]))))
  true)

(define (build-package-node-ready?
  [node : (& BuildPackageGraphNode)]
  [built : (& built build_string_i64_map.Map)])
  (:cold) : bool
  (let
    [manifest-path : String (string.copy (& node.manifest-path))]
    [manifest-dir : String (load.compiler-load-dirname manifest-path)]
    [manifest : load.CompilerPkgManifest
      (owned_view.compiler-owned-reference-shared-view (& node.manifest))]
    (build-package-deps-built?
      manifest-dir
      (load.compiler-pkg-deps-list manifest.deps)
      built)))

(define (build-package-node-scheduled?
  [scheduled : (& scheduled build_string_i64_map.Map)]
  [manifest-path : (& str)])
  (:cold) : bool
  (match (build_string_i64_map.get scheduled (string.copy manifest-path))
    [(LookupFound _) true]
    [(LookupMissing) false]))

(define (build-package-graph-worker-list-empty?
  [items : (& items BuildPackageGraphWorkerList)])
  (:cold) : bool
  (match items
    [(Empty) true]
    [(More _ _) false]))

(define (build-package-graph-worker-list-reverse-with
  [remaining : BuildPackageGraphWorkerList]
  [out : BuildPackageGraphWorkerList])
  (:cold) : BuildPackageGraphWorkerList
  (match remaining
    [(Empty) out]
    [(More worker tail)
      (build-package-graph-worker-list-reverse-with
        (deref tail)
        (More worker (box out)))]))

(define (build-package-start-worker
  [tools : (& native_tools.SourceToolBindings)]
  [node : BuildPackageGraphNode]
  [options : (& cli_option.CliCompileOptions)]
  [artifact-lint : bool])
  (:cold) : ResultBuildPackageGraphWorker
  (let
    [manifest-path : String
      (owned_view.compiler-owned-shared-view node.manifest-path)]
    [manifest : load.CompilerPkgManifest
      (owned_view.compiler-owned-shared-view node.manifest)]
    [name : String (string.copy (& manifest.name))]
    [resolved : load.ResolvedCompilerConfig
      (load.compiler-pkg-resolve-dependency-config
        (& manifest.settings)
        (& (load.compiler-load-dirname (& manifest-path)))
        options)]
    [target : be_state.CompilerBackendTarget
      (build_run_core.source-tool-backend-target
        (target_cfg.clone-compiler-target-cfg (& resolved.values.target)))]
    [artifacts : BuildPackageArtifactPaths
      (build-package-graph-node-artifact-paths
        (& node)
        (pkg_profile.clone-package-profile (& resolved.values.profile))
        target)]
    [artifact : BuildPackageNodeConfig
      (build-package-dependency-node
        artifact-lint
        (& manifest)
        (& manifest-path)
        resolved
        options
        (& node.provenance))]
    [command : process.ProcessCommand
      (build-package-worker-command
        tools
        manifest-path
        (& manifest)
        (build-package-node-compiler (& artifact))
        options
        (& node.provenance)
        (& artifact))]
    [_ (try (build-package-validate-graph-node-checkout (& node)))]
    (match (process.start
      (build_run_core.source-tool-frame-worker-command
        command
        (byte_buf.new)
        (events.machine?)))
      [(OkProcessChild child)
        (Ok (BuildPackageGraphWorker node artifacts child))]
      [(ErrProcessChild error)
        (Err
          (OperationalFailure
            (str_cat.str-cat
              "build: failed to start package dependency `"
              name
              "`: "
              (process.error-message error))))])))

(define (build-package-schedule-pass-with
  [tools : (& native_tools.SourceToolBindings)]
  [nodes : (& BuildPackageGraphNodeVec)]
  [scheduled : build_string_i64_map.Map]
  [built : (& built build_string_i64_map.Map)]
  [options : (& cli_option.CliCompileOptions)]
  [workers : BuildPackageGraphWorkerList]
  [index : i64]
  [count : i64]
  [remaining : i64]
  [artifact-lint : bool])
  (:cold) : ResultBuildPackageSchedulePass
  (if (or (>= index count) (= remaining 0))
    (Ok
      (BuildPackageSchedulePass
        scheduled
        (build-package-graph-worker-list-reverse-with workers (Empty))))
    (let
      [node : BuildPackageGraphNode
        (build-package-graph-node-vec-at nodes index)]
      [manifest-path : String
        (owned_view.compiler-owned-shared-view node.manifest-path)]
      (if (or
        (build-package-node-scheduled? scheduled (& manifest-path))
        (not (build-package-node-ready? (& node) built)))
        (build-package-schedule-pass-with
          tools
          nodes
          scheduled
          built
          options
          workers
          (+ index 1)
          count
          remaining
          artifact-lint)
        (match (build-package-start-worker tools node options artifact-lint)
          [(Err message)
            ;; Reap started children before the caller releases graph guards.
            (cleanup-build-package-graph-worker-list workers)
            (Err message)]
          [(Ok worker)
            (build-string-index-map-put! (&mut scheduled) manifest-path 1)
            (build-package-schedule-pass-with
              tools
              nodes
              scheduled
              built
              options
              (More worker (box workers))
              (+ index 1)
              count
              (- remaining 1)
              artifact-lint)])))))

(define (build-package-schedule-pass
  [tools : (& native_tools.SourceToolBindings)]
  [nodes : (& BuildPackageGraphNodeVec)]
  [scheduled : build_string_i64_map.Map]
  [built : (& build_string_i64_map.Map)]
  [options : (& cli_option.CliCompileOptions)]
  [artifact-lint : bool])
  (:cold) : ResultBuildPackageSchedulePass
  (let
    [count : i64 (build-package-graph-node-vec-len nodes)]
    (build-package-schedule-pass-with
      tools
      nodes
      scheduled
      built
      options
      (Empty)
      0
      count
      (if (> (user_config.user-config-jobs) 0)
        (user_config.user-config-jobs)
        -1)
      artifact-lint)))

(define (build-package-all-built?
  [nodes : (& BuildPackageGraphNodeVec)]
  [built : (& built build_string_i64_map.Map)])
  (:cold) : bool
  (let
    [index : i64 0]
    [count : i64 (build-package-graph-node-vec-len nodes)]
    [all-built : bool true]
    (while (and all-built (< index count))
      (let
        [node : BuildPackageGraphNode
          (build-package-graph-node-vec-at nodes index)]
        [manifest-path : String node.manifest-path]
        (match (build_string_i64_map.get built manifest-path)
          [(LookupFound _) unit]
          [(LookupMissing) (set! all-built false)])
        (+= index 1)))
    all-built))

(define (build-package-failure-status [failed-status : i64] [status : i64])
  (:cold) : i64
  (if (= failed-status 0)
    status
    failed-status))

(define (build-package-wait-worker
  [worker : (&mut worker BuildPackageGraphWorker)]
  [built : (&mut built build_string_i64_map.Map)]
  [announce : bool]
  [failed-status : (&mut failed-status i64)])
  (:cold) : unit
  (let
    [manifest-path : String (string.copy (& worker.node.manifest-path))]
    [name : String (string.copy (& worker.node.manifest.name))]
    [runtime-path : String (string.copy (& worker.artifacts.runtime))]
    [tli-path : String (string.copy (& worker.artifacts.tli))]
    [result : process.ResultProcessOutput (process.wait (&mut worker.child))]
    (match result
      [(OkProcessOutput output)
        (if (events.machine?)
          (begin
            (events.relay! (& (process.output-stdout (& output))))
            (when
              (or announce (not (process.success? output)))
              (build_run_core.source-tool-stderr-write
                (process.output-stderr (& output)))))
          (when
            (or announce (not (process.success? output)))
            (build_run_core.source-tool-forward-output output)))
        (if (process.success? output)
          (let
            [runtime-state : BuildPackageArtifactState
              (build-package-artifact-file-state (& runtime-path))]
            (if (build-package-artifact-state-dirty? (& runtime-state))
              (begin
                (build-package-print-failure
                  (build-package-artifact-status-failure
                    name
                    "target runtime"
                    runtime-path
                    runtime-state))
                (set!
                  (deref failed-status)
                  (build-package-failure-status (deref failed-status) 1)))
              (let
                [tli-state : BuildPackageArtifactState
                  (build-package-artifact-file-state (& tli-path))]
                (if (build-package-artifact-state-dirty? (& tli-state))
                  (begin
                    (build-package-print-failure
                      (build-package-artifact-status-failure
                        name
                        "library interface (.tli)"
                        tli-path
                        tli-state))
                    (set!
                      (deref failed-status)
                      (build-package-failure-status (deref failed-status) 1)))
                  (build-string-index-map-put! built manifest-path 1)))))
          (let
            [status : i64 (process.output-status output)]
            (events.report-error
              (str_cat.str-cat
                "build: package dependency `"
                name
                "` failed with status "
                (string.int->string status)))
            (set!
              (deref failed-status)
              (build-package-failure-status (deref failed-status) status))))]
      [(ErrProcessOutput error)
        (events.report-error
          (str_cat.str-cat
            "build: failed to wait for package dependency `"
            name
            "`: "
            (process.error-message error)))
        (set!
          (deref failed-status)
          (build-package-failure-status (deref failed-status) 1))])))

(define (build-package-wait-workers-with
  [workers : BuildPackageGraphWorkerList]
  [built : build_string_i64_map.Map]
  [announce : bool]
  [failed-status : i64])
  (:cold) : ResultBuildPackageWait
  (match workers
    [(Empty)
      (if (= failed-status 0)
        (Ok built)
        (Err failed-status))]
    [(More worker tail)
      (let
        [next-built : build_string_i64_map.Map built]
        [next-failed-status : i64 failed-status]
        (build-package-wait-worker
          (&mut worker)
          (&mut next-built)
          announce
          (&mut next-failed-status))
        (cleanup-build-package-graph-worker worker)
        (build-package-wait-workers-with
          (deref tail)
          next-built
          announce
          next-failed-status))]))

(define (build-package-emit-graph-nodes-parallel-loop
  [tools : (& native_tools.SourceToolBindings)]
  [nodes : (& BuildPackageGraphNodeVec)]
  [options : (& cli_option.CliCompileOptions)]
  [announce : bool]
  [artifact-lint : bool]
  [scheduled : build_string_i64_map.Map]
  [built : build_string_i64_map.Map])
  (:cold) : i64
  (if (build-package-all-built? nodes built)
    0
    (match (build-package-schedule-pass
      tools
      nodes
      scheduled
      (& built)
      options
      artifact-lint)
      [(Err failure)
        (build-package-print-failure failure)
        1]
      [(Ok pass)
        (if (build-package-graph-worker-list-empty? (& pass.workers))
          (begin
            (cleanup-build-package-schedule-pass pass)
            (build-package-print-failure
              (build-package-failure
                DependencyGraph
                "."
                "build: package dependency scheduler made no progress"))
            1)
          (match (build-package-wait-workers-with pass.workers built announce 0)
            [(Err status) status]
            [(Ok next-built)
              (build-package-emit-graph-nodes-parallel-loop
                tools
                nodes
                options
                announce
                artifact-lint
                pass.scheduled
                next-built)]))])))

(define (build-package-emit-graph-nodes-serial-mode
  [tools : (& native_tools.SourceToolBindings)]
  [nodes : (& BuildPackageGraphNodeVec)]
  [options : (& cli_option.CliCompileOptions)]
  [producer-identity : String]
  [announce : bool]
  [interface-only : bool]
  [artifact-lint : bool])
  (:cold) : i64
  (let
    [index : i64 0]
    [count : i64 (build-package-graph-node-vec-len nodes)]
    [status : i64 0]
    (while (and (= status 0) (< index count))
      (let
        [node : BuildPackageGraphNode
          (build-package-graph-node-vec-at nodes index)]
        [validation : ResultBuildPackageString
          (build-package-validate-graph-node-checkout (& node))]
        [manifest-path : String node.manifest-path]
        [manifest : load.CompilerPkgManifest node.manifest]
        [node-status : i64
          (match validation
            [(Err failure)
              (build-package-print-failure failure)
              1]
            [(Ok _)
              (let
                [resolved : load.ResolvedCompilerConfig
                  (load.compiler-pkg-resolve-dependency-config
                    (& manifest.settings)
                    (& (load.compiler-load-dirname (& manifest-path)))
                    options)]
                (match (& node.provenance)
                  [(Fetched _ _ remote)
                    (events.set-cache-remote!
                      (events.CacheRemote
                        (string.copy (& remote.component))
                        remote.public?))]
                  [(Local) unit])
                (let
                  [artifact : BuildPackageNodeConfig
                    (build-package-dependency-node
                      artifact-lint
                      (& manifest)
                      (& manifest-path)
                      resolved
                      options
                      (& node.provenance))]
                  [result : i64
                    (build-package-emit-one-mode
                      tools
                      manifest-path
                      (owned_view.compiler-owned-shared-view manifest)
                      artifact
                      options
                      (build_run_core.source-tool-link-inputs-empty)
                      (load.compiler-pkg-deps-list manifest.deps)
                      (owned_view.compiler-owned-shared-view producer-identity)
                      announce
                      interface-only
                      (ValidateAcquired))]
                  (events.set-cache-remote! (events.CacheRemote "" false))
                  result))])]
        (if (= node-status 0)
          (+= index 1)
          (begin
            (events.report-error
              (str_cat.str-cat
                "build: package dependency `"
                manifest.name
                "` failed with status "
                (string.int->string node-status)))
            (set! status node-status)))))
    status))

(define (build-package-async-worker-supported? [executable : (& str)])
  (:cold) : bool
  (match (process.start
    (process.command
      (string.copy executable)
      (build_run_core.source-tool-args-append (process.args-empty) "--version")))
    [(OkProcessChild child)
      (let
        [ok : bool
          (match (process.wait (&mut child))
            [(OkProcessOutput output) (= (process.output-status output) 0)]
            [(ErrProcessOutput _) false])]
        (process.cleanup-process-child child)
        ok)]
    [(ErrProcessChild _) false]))

(define (build-package-emit-graph-nodes
  [tools : (& native_tools.SourceToolBindings)]
  [nodes : (& BuildPackageGraphNodeVec)]
  [options : (& cli_option.CliCompileOptions)]
  [producer-identity : String]
  [announce : bool]
  [artifact-lint : bool])
  (:cold) : i64
  (if (and
    (!= (user_config.user-config-jobs) 1)
    (build-package-async-worker-supported? (& options.paths.executable)))
    (build-package-emit-graph-nodes-parallel-loop
      tools
      nodes
      options
      announce
      artifact-lint
      (build_string_i64_map.with-capacity 32)
      (build_string_i64_map.with-capacity 32))
    (build-package-emit-graph-nodes-serial-mode
      tools
      nodes
      options
      producer-identity
      announce
      false
      artifact-lint)))

;; What a source build's lint report reads once its production check ends.
(defstruct BuildSourceLint
  (lint check_cli_core.SelfhostCheckLint)
  (collector lint_driver_core.SelfhostLintMustUseCollector)
  (path String)
  (source String))

;: The rendered lint result of the source build whose `BuildSourceLint` is at
;: `address`, as `Err` when the configured policy denies it.
(define (build-source-lint-report [address : i64])
  (:cold) : build_run_core.ResultSourceToolString
  (let
    [state : BuildSourceLint
      (unsafe
        (ptr-read (int->ptr (cast address : u64) : (Ptr BuildSourceLint))))]
    [report : check_cli_core.SelfhostCheckLintReport
      (check_cli_core.selfhost-check-lint-report
        (& state.lint)
        state.collector
        (& state.path)
        (& state.source))]
    (if report.denied
      (build_run_core.ResultSourceToolString.Err report.rendered)
      (build_run_core.ResultSourceToolString.Ok report.rendered))))

(define (build-doctest-build-source
  [source : String]
  [output : String]
  [has-output : bool]
  [resolved : load.ResolvedCompilerConfig]
  [paths : (& cli_option.CompilerInvocationPaths)]
  [link-inputs : build_run_core.SourceToolLinkInputs])
  (:cold) : i64
  (let
    [target : be_state.CompilerBackendTarget
      (build_run_core.source-tool-backend-target
        (target_cfg.clone-compiler-target-cfg (& resolved.values.target)))]
    [doctest-status : i64
      (doc_test.doc-test-typecheck-file-status
        (owned_view.compiler-owned-shared-view source)
        (owned_view.compiler-owned-shared-view resolved.stdlib-bindings)
        target
        (& resolved.values.cfgs))]
    (if (= doctest-status 0)
      (let
        [inline-test-status : i64
          (test_cli_core.tltest-inline-typecheck-file-with-cfg
            (owned_view.compiler-owned-shared-view source)
            (owned_view.compiler-owned-shared-view resolved.stdlib-bindings)
            (compiler_driver_core.compiler-driver-fresh-inline-test-cfgs
              target
              (& resolved.values.cfgs))
            "typecheck-prefix-inline-build")]
        (if (= inline-test-status 0)
          (begin
            (compiler_driver_core.compiler-driver-reset-file-state!)
            (build-source-linted
              source
              resolved
              paths
              link-inputs
              (BuildSourceAction.Build output has-output)))
          inline-test-status))
      doctest-status)))

;; What a source build does with its checked program: write it to `output`,
;; or run it with the program's arguments.
(defenum BuildSourceAction
  (Build String bool)
  (Run process.ProcessStringList))

;: Build or run `source`, publishing the lint `typelisp lint` and `typelisp
;: check` resolve for it from the build's own production check.
(define (build-source-linted
  [source : String]
  [resolved : load.ResolvedCompilerConfig]
  [paths : (& cli_option.CompilerInvocationPaths)]
  [link-inputs : build_run_core.SourceToolLinkInputs]
  [action : BuildSourceAction])
  (:cold) : i64
  (let
    [config : lint_config.ResolvedLintConfig
      (lint_config.resolve-lint-config
        (& (load.compiler-pkg-settings-empty))
        resolved
        "sources"
        ""
        (string.copy (& source))
        (& paths.cwd)
        (& paths.debug-path-remap)
        true
        (& (lint_config.lint-compatibility)))]
    [storage (__tl_make-array lint_baseline.Run 1)]
    [run : i64
      (match (check_cli_core.selfhost-check-start-lint
        (& config)
        (& paths.cwd)
        "."
        (&mut storage))
        [(Ready value) value]
        [(Failed status) (return status)])]
    [lint : check_cli_core.SelfhostCheckLint
      (check_cli_core.SelfhostCheckLint.Enabled config.policy run)]
    [compiler : load.ResolvedCompilerConfig config.compiler]
    [values : load.ResolvedCompilerValues compiler.values]
    [target : be_state.CompilerBackendTarget
      (build_run_core.source-tool-backend-target values.target)]
    [mode : be_state.CompilerBackendMode
      (build_run_core.source-tool-backend-mode values.backend-mode)]
    [text : String
      (match (load.compiler-load-try-read-file-text (& source))
        [(OkIoString text) text]
        [(ErrIoString _) ""])]
    [collector : lint_driver_core.SelfhostLintMustUseCollector
      (check_cli_core.selfhost-check-must-use-collector
        (& lint)
        (& source)
        (& text))]
    [facts-arena : arena.Arena (arena.make)]
    ;; The must-use facts come from the production check; the doctest and
    ;; inline-test preflights are not observed.
    [observer : compiler_check_core.CompilerCheckObserver
      (check_cli_core.selfhost-check-must-use-observer
        (& lint)
        (& collector)
        (arena.raw-handle facts-arena))]
    [state : (__tl_dyn-array BuildSourceLint)
      (__tl_make-array
        (BuildSourceLint lint collector (string.copy (& source)) text))]
    [observed : build_run_core.SourceToolLint
      (build_run_core.SourceToolLint.Observed
        observer
        (unsafe
          (cast (ptr->int (__tl_array-data state)) : i64))
        build-source-lint-report)]
    [status : i64
      (match action
        [(Build output has-output)
          (build_run_core.source-tool-build-source
            source
            output
            has-output
            target
            compiler.stdlib-bindings
            values.cfgs
            values.opt-level
            mode
            link-inputs
            observed)]
        [(Run runtime-args)
          (build_run_core.source-tool-run-source-linted
            source
            target
            compiler.stdlib-bindings
            values.cfgs
            runtime-args
            values.opt-level
            mode
            link-inputs
            true
            observed)])]
    (arena.destroy-safe! facts-arena)
    status))

(define (build-package-graph-options
  [manifest : (& load.CompilerPkgManifest)]
  [options : cli_option.CliCompileOptions]) : cli_option.CliCompileOptions
  (let
    [out : cli_option.CliCompileOptions options]
    (set!
      out.target
      (load.compiler-pkg-graph-target (& manifest.settings) (& out)))
    out))

(define (build-package-graph-manifest-inputs
  [manifest-path : (& str)]
  [manifest : (& load.CompilerPkgManifest)]
  [nodes : (& BuildPackageGraphNodeVec)]) : (__tl_dyn-array
    load.CompilerPackageManifestInput)
  (let
    [count : i64 (build-package-graph-node-vec-len nodes)]
    [inputs : (__tl_dyn-array load.CompilerPackageManifestInput)
      (__tl_make-array load.CompilerPackageManifestInput (+ count 1))]
    (set!
      (array-ref inputs 0)
      (load.compiler-package-manifest-input manifest-path manifest))
    (for [i (iterator.range 0 count)]
      (let
        [node : BuildPackageGraphNode (build-package-graph-node-vec-at nodes i)]
        (set!
          (array-ref inputs (+ i 1))
          (load.compiler-package-manifest-input
            (& node.manifest-path)
            (& node.manifest)))))
    inputs))

(define (build-package-graph-session
  [paths : (& cli_option.CompilerInvocationPaths)]
  [manifest-path : (& str)]
  [manifest : (& load.CompilerPkgManifest)]
  [nodes : (& BuildPackageGraphNodeVec)]) : load.CompilerCommandSession
  (load.compiler-command-session-enter-with-manifests
    paths
    (build-package-graph-manifest-inputs manifest-path manifest nodes)))

(defstruct BuildPackageGraphGuard
  (identity fs.FsFileIdentity)
  (path String))

(defenum ResultBuildPackageGraphGuard
  (:must-use)
  (Ok BuildPackageGraphGuard)
  (Err io.IoError))

(define (build-package-graph-guard
  [manifest-path : (& str)]
  [profile : (& pkg_profile.PackageProfile)])
  (:cold) : ResultBuildPackageGraphGuard
  (let
    [directory : String
      (fs.path-join (& (load.compiler-load-dirname manifest-path)) "target")]
    (match (fs.try-mkdir-if-missing (& directory))
      [(ErrIoUnit error) (return (Err error))]
      [(OkIoUnit) unit])
    (match (fs.file-identity (& directory))
      [(ErrFsFileIdentity error) (Err error)]
      [(OkFsFileIdentity identity)
        (Ok
          (BuildPackageGraphGuard
            identity
            (fs.path-join
              (& directory)
              (&
                (str_cat.str-cat
                  (pkg_profile.package-profile-name
                    (pkg_profile.clone-package-profile profile))
                  ".g")))))])))

(define (build-package-graph-guard-less?
  [left : (& BuildPackageGraphGuard)]
  [right : (& BuildPackageGraphGuard)])
  (:cold) : bool
  (or
    (< left.identity.device right.identity.device)
    (and
      (= left.identity.device right.identity.device)
      (< left.identity.file right.identity.file))))

(defenum BuildPackageGraphLocks
  (Empty)
  (Held fs.FsFileLock (Box BuildPackageGraphLocks)))

(define (build-package-graph-release-guards
  [locks : BuildPackageGraphLocks]
  [status : i64])
  (:cold) : i64
  (match locks
    [(Empty) status]
    [(Held lock rest)
      (let
        [result : i64
          (match (fs.file-lock-release lock)
            [(OkIoUnit) status]
            [(ErrIoUnit error)
              (events.report-error
                (str_cat.str-cat
                  "build: unlock package graph: "
                  (io.error-message error)))
              1])]
        (build-package-graph-release-guards (deref rest) result))]))

(defenum ResultBuildPackageGraphLocks
  (:must-use)
  (Ok BuildPackageGraphLocks)
  (Err i64 io.IoError))

;; Lock in physical directory order, since two graphs may name the same
;; library through different aliases. Within a graph the workers still emit
;; in parallel and use their per-attempt artifact guards.
(define (build-package-graph-acquire-guards
  [nodes : (& nodes BuildPackageGraphNodeVec)]
  [root-library : (& nodes str)]
  [profile : (& pkg_profile.PackageProfile)])
  (:cold) : ResultBuildPackageGraphLocks
  (let
    [count : i64 (build-package-graph-node-vec-len nodes)]
    [total : i64
      (if (string.eq root-library "")
        count
        (+ count 1))]
    [guards : (__tl_dyn-array BuildPackageGraphGuard)
      (__tl_make-array BuildPackageGraphGuard total)]
    [order : (__tl_dyn-array i64) (__tl_make-array i64 total)]
    [locks : BuildPackageGraphLocks (Empty)]
    (for [index (iterator.range 0 total)]
      (let
        [path : (& nodes str)
          (if (= index count)
            root-library
            (& (array-ref nodes.slots index).manifest-path))]
        [guard
          (match (build-package-graph-guard path profile)
            [(Ok value) value]
            [(Err error) (return (Err index error))])]
        [slot : i64 index]
        (while (and
          (> slot 0)
          (build-package-graph-guard-less?
            (& guard)
            (& (array-ref guards (array-ref order (- slot 1))))))
          (set! (array-ref order slot) (array-ref order (- slot 1)))
          (-= slot 1))
        (set! (array-ref order slot) index)
        (set! (array-ref guards index) guard)))
    (for [index (iterator.range 0 total)]
      (let
        [guard : (& guards BuildPackageGraphGuard)
          (& (array-ref guards (array-ref order index)))]
        (when
          (or
            (= index 0)
            (build-package-graph-guard-less?
              (& (array-ref guards (array-ref order (- index 1))))
              guard))
          (match (fs.file-lock-acquire (& guard.path))
            [(ErrFsFileLock error)
              (build-package-graph-release-guards locks 1)
              (return (Err (array-ref order index) error))]
            [(OkFsFileLock lock) (set! locks (Held lock (box locks)))]))))
    (Ok locks)))

(define (build-package-graph-locks-error
  [index : i64]
  [error : io.IoError]
  [nodes : (& nodes BuildPackageGraphNodeVec)]
  [root-path : (& nodes str)]
  [root-name : (& nodes str)]
  [profile : (& pkg_profile.PackageProfile)]
  [target : be_state.CompilerBackendTarget])
  (:cold) : i64
  (let
    [root? : bool (= index (build-package-graph-node-vec-len nodes))]
    [path : (& nodes str)
      (if root?
        root-path
        (& (array-ref nodes.slots index).manifest-path))]
    [name : (& nodes str)
      (if root?
        root-name
        (& (array-ref nodes.slots index).manifest.name))]
    [output : String
      (build-package-output-dir-profile
        (load.compiler-load-dirname path)
        name
        (pkg_profile.clone-package-profile profile))]
    (events.report-error
      (if (=
        (fs.file-kind-status (& (fs.dirname (& output))))
        fs.fs-file-kind-directory-code)
        (str_cat.str-cat "build: lock package graph: " (io.error-message error))
        (str_cat.str-cat
          "build: failed to create package output directory "
          output)))
    (build-package-finish-job!
      name
      path
      (& (build_run_core.source-tool-target-name target))
      (&
        (pkg_profile.package-profile-name
          (pkg_profile.clone-package-profile profile)))
      1)))

(define (build-package-emit-owned
  [manifest-path : String]
  [manifest : load.CompilerPkgManifest]
  [graph-options : cli_option.CliCompileOptions]
  [resolved : load.ResolvedCompilerConfig]
  [producer-identity : String]
  [announce : bool])
  (:cold) : i64
  (let
    [normalized-path : String
      (build-package-normalize-manifest-path manifest-path)]
    [target : be_state.CompilerBackendTarget
      (build_run_core.source-tool-backend-target
        (target_cfg.clone-compiler-target-cfg (& resolved.values.target)))]
    [tools : native_tools.SourceToolBindings
      (native_tools.bindings
        (& graph-options.paths.native-tools)
        (target_cfg.clone-compiler-target-cfg (& resolved.values.target)))]
    [sysroot-error : String
      (tli_cli.tli-build-sysroot-error
        (& graph-options.paths.sysroot)
        (target_cfg.clone-compiler-target-cfg (& resolved.values.target)))]
    (unless
      (build_run_core.source-tool-validate-package-target-cfg
        (& normalized-path)
        (& resolved.values))
      (return 1))
    (unless
      (string.eq sysroot-error "")
      (events.report-error sysroot-error)
      (return 1))
    ;; The graph holds the root's test-validation view. Production emission,
    ;; catalogs, and link inputs later narrow it to the normal view.
    (match (build-package-resolve-manifest-deps
      (&mut graph-options.paths)
      (string.copy (& normalized-path))
      (& manifest)
      (package_dep_core.PackageDepContext.TestContext)
      (target_cfg.clone-compiler-target-cfg (& resolved.values.target)))
      [(Err failure)
        (build-package-print-failure failure)
        1]
      [(Ok resolved-manifest)
        (match (build-package-dependency-graph
          (& graph-options.paths)
          (string.copy (& normalized-path))
          (&
            (build_run_core.source-tool-package-deps-view
              (& manifest.deps)
              (package_dep_core.PackageDepContext.TestContext)
              (target_cfg.clone-compiler-target-cfg (& resolved.values.target))))
          (& resolved-manifest.deps))
          [(Err failure)
            (build-package-print-failure failure)
            1]
          [(Ok graph)
            (load.compiler-command-session-finish
              (build-package-graph-session
                (& graph-options.paths)
                (& normalized-path)
                (& resolved-manifest)
                (& graph.order))
              (build-package-emit-resolved-graph
                (& tools)
                normalized-path
                resolved-manifest
                graph.order
                (& graph-options)
                resolved
                target
                producer-identity
                announce))])])))

(define (build-package-emit-resolved-graph
  [tools : (& native_tools.SourceToolBindings)]
  [normalized-path : String]
  [resolved-manifest : load.CompilerPkgManifest]
  [nodes : BuildPackageGraphNodeVec]
  [graph-options : (& cli_option.CliCompileOptions)]
  [resolved : load.ResolvedCompilerConfig]
  [target : be_state.CompilerBackendTarget]
  [producer-identity : String]
  [announce : bool]) : i64
  (match (build-package-graph-acquire-guards
    (& nodes)
    (&
      (if (build-package-kind-lib? resolved-manifest.kind)
        (string.copy (& normalized-path))
        ""))
    (& resolved.values.profile))
    [(Err index error)
      (build-package-graph-locks-error
        index
        error
        (& nodes)
        (& normalized-path)
        (& resolved-manifest.name)
        (& resolved.values.profile)
        target)]
    [(Ok locks)
      (let
        [status : i64
          (build-package-dependency-catalog-finish
            (build-package-emit-guarded-graph
              tools
              normalized-path
              resolved-manifest
              nodes
              graph-options
              resolved
              target
              producer-identity
              announce))]
        (build-package-graph-release-guards locks status))]))

(define (build-package-emit-guarded-graph
  [tools : (& native_tools.SourceToolBindings)]
  [normalized-path : String]
  [resolved-manifest : load.CompilerPkgManifest]
  [nodes : BuildPackageGraphNodeVec]
  [graph-options : (& cli_option.CliCompileOptions)]
  [resolved : load.ResolvedCompilerConfig]
  [target : be_state.CompilerBackendTarget]
  [producer-identity : String]
  [announce : bool]) : i64
  (let
    [dep-status : i64
      (build-package-emit-graph-nodes
        tools
        (& nodes)
        graph-options
        (string.copy (& producer-identity))
        announce
        true)]
    (unless (= dep-status 0) (return dep-status))
    (match (build-package-validate-graph-checkouts-from (& nodes))
      [(Err failure)
        (build-package-print-failure failure)
        1]
      [(Ok _)
        (match (build-package-graph-link-inputs
          graph-options.paths.force-dependency-source
          true
          (& nodes)
          (pkg_profile.clone-package-profile (& resolved.values.profile))
          target)
          [(Err failure)
            (build-package-print-failure failure)
            1]
          [(Ok dep-link-inputs)
            (let
              [manifest-dir : String
                (load.compiler-load-dirname (& normalized-path))]
              [validation-id : String
                (if (build-package-kind-lib? resolved-manifest.kind)
                  (build-package-validation-id
                    (& resolved-manifest.deps)
                    (& nodes)
                    (pkg_profile.clone-package-profile
                      (& resolved.values.profile))
                    target)
                  "")]
              [production-deps : load.CompilerPkgDeps
                (build_run_core.source-tool-package-deps-view
                  (& resolved-manifest.deps)
                  (package_dep_core.PackageDepContext.NormalContext)
                  (target_cfg.clone-compiler-target-cfg
                    (& resolved.values.target)))]
              [validation
                (BuildPackageValidation.ValidateRoot
                  (load.clone-compiler-pkg-deps (& resolved-manifest.deps))
                  validation-id)]
              ;; The root artifact publishes the root package's configured
              ;; lint, with the root-only CLI controls.
              [artifact : BuildPackageNodeConfig
                (build-package-lint-config
                  (& resolved-manifest)
                  (& normalized-path)
                  resolved
                  (& graph-options.paths)
                  true)]
              (build-package-emit-one-mode
                tools
                normalized-path
                resolved-manifest
                artifact
                graph-options
                dep-link-inputs
                (build-package-graph-catalog-deps
                  (& nodes)
                  manifest-dir
                  (load.compiler-pkg-deps-list production-deps))
                producer-identity
                announce
                false
                validation))])])))

(define (build-package-emit
  [manifest-path : String]
  [manifest : load.CompilerPkgManifest]
  [graph-options : cli_option.CliCompileOptions]
  [resolved : load.ResolvedCompilerConfig]
  [producer-identity : String]
  [announce : bool])
  (:cold) : i64
  (build-package-emit-owned
    manifest-path
    manifest
    graph-options
    resolved
    producer-identity
    announce))

(define (build-package [config : BuildConfig] [producer-identity : String])
  (:cold) : i64
  (match config
    [(Package manifest-path has-manifest options)
      (match (load.compiler-load-select-manifest-path
        manifest-path
        has-manifest)
        [(CompilerLoadNoPath)
          (build_run_core.source-tool-report-package-diagnostic
            (load.compiler-load-missing-package-manifest-diagnostic
              "could not find typelisp.pkg from '.' or any parent directory"))
          1]
        [(CompilerLoadSomePath path)
          (match (build-load-manifest (string.copy (& path)))
            [(Err failure)
              (build-package-print-failure failure)
              1]
            [(Ok manifest)
              (let
                [graph-options : cli_option.CliCompileOptions
                  (build-package-graph-options
                    (& manifest)
                    (cli_option.clone-cli-compile-options (& options)))]
                [resolved : load.ResolvedCompilerConfig
                  (load.compiler-pkg-resolve-root-config
                    (& manifest.settings)
                    (& (load.compiler-load-dirname (& path)))
                    (& options))]
                (build-package-emit
                  path
                  manifest
                  graph-options
                  resolved
                  producer-identity
                  true))])])]
    [_ 1]))

(define (build-main-from [idx : i64] [producer-identity : String])
  (:cold) : i64
  (match (build-config-from idx (cli_option.cli-argv-count))
    [(Ok config)
      (match (owned_view.compiler-owned-shared-view config)
        [(Source) (build-source-direct-from idx (cli_option.cli-argv-count))]
        [(Package _ _ _) (build-package config producer-identity)])]
    [(Err message)
      (events.report-error message)
      1]))

(define (build-args-contain-manifest? [idx : i64] [count : i64])
  (:cold) : bool
  (if (>= idx count)
    false
    (if (string.eq (cli_option.cli-argv idx) "--manifest-path")
      true
      (build-args-contain-manifest? (+ idx 1) count))))

(define (build-message-cli-options)
  (:cold) : String
  (str_cat.str-cat
    (build_run_core.build-package-cli-options)
    " "
    (build_run_core.build-link-cli-options)
    " --direct --deps-only"))

;; Whether the arguments name a source file: the first argument that is neither
;; a build option, an option value, nor another flag.
(define (build-args-have-source? [idx : i64] [count : i64])
  (:cold) : bool
  (let
    [specs : String
      (str_cat.str-cat
        (build_run_core.build-package-cli-options)
        " "
        (build_run_core.build-link-cli-options)
        " --link-explain <file>")]
    [i : i64 idx]
    [found : bool false]
    (while (and (not found) (< i count))
      (let
        [current : String (cli_option.cli-argv i)]
        (match (cli_option.cli-option-lookup (& specs) (& current))
          [(Found _ arity) (+= i (+ arity 1))]
          [(None)
            (if (cli_option.cli-flag? (& current))
              (+= i 1)
              (set! found true))])))
    found))

(define (build-cli-config-from [idx : i64] [count : i64])
  (:cold) : ResultBuildCliConfig
  (let
    [args : cli_option.CliArgs
      (cli_option.cli-args
        "build"
        (str_cat.str-cat
          "--cfg <name> --stdlib-root <dir> --max-errors <n> --target <target> --opt-level <0|1|2|s> -Os
           --debug|-g|--backtrace -o <exe> --backend-mode <mode>
           --manifest-path <file> --profile --release --locked --update-lock "
          (tli_cli.tli-sysroot-cli-options)
          " "
          (build_run_core.build-link-cli-options)
          " --link-explain <file>")
        idx
        count)]
    [source : String ""]
    [has-source : bool false]
    [output : String ""]
    [has-output : bool false]
    [link-inputs : build_run_core.SourceToolLinkInputs
      (build_run_core.source-tool-link-inputs-empty)]
    [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(tli_cli.tli-sysroot-option! (&mut options.paths.sysroot) (&mut args))
          unit]
        [(cli_option.cli-compile-option! (&mut options) (&mut args)) unit]
        [(string.eq args.name "-o")
          (if has-output
            (cli_option.cli-args-fail!
              (&mut args)
              "build: -o was provided more than once")
            (begin
              (set! output (cli_option.cli-args-value (& args)))
              (set! has-output true)))]
        [(build_run_core.build-link-option! (&mut link-inputs) (& args)) unit]
        [(string.eq args.name "--manifest-path")
          (cli_option.cli-args-fail!
            (&mut args)
            "build: cannot combine a source file with --manifest-path")]
        ;; Package-only options.
        [(> (string.string-length args.name) 0)
          (let
            [message : String
              (string.concat3-borrowed
                "build: "
                (& args.name)
                " is only valid for package builds")]
            (cli_option.cli-args-fail! (&mut args) message))]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg! (&mut args) "build: unknown flag ")]
        [has-source
          (cli_option.cli-args-fail!
            (&mut args)
            "build: accepts only one source file")]
        [else
          (set! source (string.copy (& args.arg)))
          (set! has-source true)]))
    (unless
      args.failed
      (let
        [sysroot-error : String
          (tli_cli.tli-build-sysroot-error
            (& options.paths.sysroot)
            options.target)]
        (when
          (> (string.string-length (& sysroot-error)) 0)
          (cli_option.cli-args-fail! (&mut args) sysroot-error))))
    (cli_option.cli-option-validate-target-cfg! (&mut args) (& options) true)
    (compiler_driver_core.compiler-driver-use-error-limit!
      options.paths.max-errors)
    (cond
      [args.failed (Err args.error)]
      [has-source
        (let
          [resolved : load.ResolvedCompilerConfig
            (load.compiler-resolve-source-config (& options))]
          (set! options.paths.debug-info resolved.values.debug)
          (Ok
            (Config source resolved output has-output link-inputs options.paths)))]
      [has-output (Err "build: -o requires a source file argument")]
      [else (Err "build: expected source path")])))

;; Build a source file directly. Manifest builds go through the package parser
;; (`build-main-from`) so `typelisp build` discovers `typelisp.pkg` from the
;; working tree.
(define (build-source-direct-from [idx : i64] [count : i64])
  (:cold) : i64
  (match (build-cli-config-from idx count)
    [(Ok config)
      (match config
        [(Config source resolved output has-output link-inputs paths)
          (load.compiler-command-session-finish
            (load.compiler-command-session-enter (& paths))
            (build-doctest-build-source
              source
              output
              has-output
              resolved
              (& paths)
              link-inputs))])]
    [(Err message)
      (events.report-error message)
      1]))

(define (build-direct-from
  [start : i64]
  [count : i64]
  [producer-identity : String])
  (:cold) : i64
  (if (or
    (build-args-contain-manifest? start count)
    (not (build-args-have-source? start count)))
    (build-main-from start producer-identity)
    (build-source-direct-from start count)))

(define (build-package-deps-only-emit
  [manifest-path : String]
  [options : cli_option.CliCompileOptions]
  [producer-identity : String])
  (:cold) : i64
  (match (build-load-manifest (string.copy (& manifest-path)))
    [(Err failure)
      (build-package-print-failure failure)
      1]
    [(Ok manifest)
      (let
        [resolved : load.ResolvedCompilerConfig
          (load.compiler-pkg-resolve-root-config
            (& manifest.settings)
            (& (load.compiler-load-dirname (& manifest-path)))
            (& options))]
        [_validated : unit
          (unless
            (build_run_core.source-tool-validate-package-target-cfg
              (& manifest-path)
              (& resolved.values))
            (return 1))]
        [graph-options : cli_option.CliCompileOptions
          (build-package-graph-options (& manifest) options)]
        [tools : native_tools.SourceToolBindings
          (native_tools.bindings
            (& graph-options.paths.native-tools)
            (target_cfg.clone-compiler-target-cfg (& graph-options.target)))]
        (build-package-deps-only-emit-resolved
          manifest-path
          manifest
          graph-options
          (& tools)
          (package_dep_core.PackageDepContext.NormalContext)
          producer-identity))]))

(define (build-package-deps-only-emit-resolved
  [manifest-path : String]
  [manifest : load.CompilerPkgManifest]
  [graph-options : cli_option.CliCompileOptions]
  [tools : (& native_tools.SourceToolBindings)]
  [context : package_dep_core.PackageDepContext]
  [producer-identity : String]) : i64
  (let
    [sysroot-error : String
      (tli_cli.tli-build-sysroot-error
        (& graph-options.paths.sysroot)
        graph-options.target)]
    [target : be_state.CompilerBackendTarget
      (build_run_core.source-tool-backend-target graph-options.target)]
    [normalized-path : String
      (build-package-normalize-manifest-path manifest-path)]
    (unless
      (string.eq sysroot-error "")
      (events.report-error sysroot-error)
      (return 1))
    (match (build-package-resolve-manifest-deps
      (&mut graph-options.paths)
      (string.copy (& normalized-path))
      (& manifest)
      (package_dep_core.clone-package-dep-context (& context))
      (target_cfg.clone-compiler-target-cfg (& graph-options.target)))
      [(Err failure)
        (build-package-print-failure failure)
        1]
      [(Ok resolved-manifest)
        (match (build-package-dependency-graph
          (& graph-options.paths)
          (string.copy (& normalized-path))
          (&
            (build_run_core.source-tool-package-deps-view
              (& manifest.deps)
              context
              (target_cfg.clone-compiler-target-cfg (& graph-options.target))))
          (& resolved-manifest.deps))
          [(Err failure)
            (build-package-print-failure failure)
            1]
          [(Ok graph)
            (load.compiler-command-session-finish
              (build-package-graph-session
                (& graph-options.paths)
                (& normalized-path)
                (& resolved-manifest)
                (& graph.order))
              (build-package-deps-only-emit-guarded
                tools
                graph.order
                graph-options
                target
                producer-identity))])])))

(define (build-package-deps-only-emit-guarded
  [tools : (& native_tools.SourceToolBindings)]
  [nodes : BuildPackageGraphNodeVec]
  [graph-options : (& cli_option.CliCompileOptions)]
  [target : be_state.CompilerBackendTarget]
  [producer-identity : String])
  (:cold) : i64
  (match (build-package-graph-acquire-guards
    (& nodes)
    ""
    (& graph-options.profile))
    [(Err index error)
      (build-package-graph-locks-error
        index
        error
        (& nodes)
        ""
        ""
        (& graph-options.profile)
        target)]
    [(Ok locks)
      (let
        [status : i64
          (if (build-package-target-is-host? target)
            ;; Dependency builds for `lint`, `check`, `test` and `run`
            ;; publish no artifact lint.
            (build-package-emit-graph-nodes
              tools
              (& nodes)
              graph-options
              producer-identity
              false
              false)
            (build-package-emit-graph-nodes-serial-mode
              tools
              (& nodes)
              graph-options
              producer-identity
              false
              true
              false))]
        (build-package-graph-release-guards locks status))]))

(define (build-package-deps-worker-run-from
  [idx : i64]
  [count : i64]
  [producer : String]) : i64
  (match (build-package-worker-config-from idx count)
    [(Err message)
      (events.report-error message)
      1]
    [(Ok config)
      (load.compiler-command-session-finish
        (load.compiler-command-session-enter-with-manifests
          (& config.graph-options.paths)
          (load.compiler-package-manifest-input-array
            (& config.inputs)
            (& config.manifest-path)
            (& config.manifest)))
        (build-package-deps-only-emit-resolved
          config.manifest-path
          config.manifest
          config.graph-options
          (& config.tools)
          config.dependency-context
          producer))]))

(define (build-package-deps-only-run-from
  [idx : i64]
  [count : i64]
  [producer-identity : String])
  (:cold) : i64
  (match (build-config-from idx count)
    [(Err message)
      (events.report-error message)
      1]
    [(Ok config)
      (match config
        [(Package manifest-path has-manifest options)
          (match (load.compiler-load-select-manifest-path
            manifest-path
            has-manifest)
            [(CompilerLoadNoPath)
              (build_run_core.source-tool-report-package-diagnostic
                (load.compiler-load-missing-package-manifest-diagnostic
                  "could not find typelisp.pkg from '.' or any parent directory"))
              1]
            [(CompilerLoadSomePath path)
              (build-package-deps-only-emit path options producer-identity)])]
        [(Source)
          (events.report-error "build: --deps-only requires a package manifest")
          1])]))

;; Run the `build` command over arguments starting at `start` (the index of the
;; first argument after any subcommand name). `--direct` remains accepted as a
;; compatibility no-op; the bare form also builds in-process.
(define (build-run-from
  [start : i64]
  [count : i64]
  [producer-identity : String])
  (:cold) : i64
  (cond
    [(and
        (> count start)
        (string.eq (cli_option.cli-argv start) "--package-worker"))
      (build-package-worker-run-from (+ start 1) count producer-identity)]
    [(and
        (> count start)
        (string.eq (cli_option.cli-argv start) "--package-doctest-worker"))
      (build-package-doctest-worker-run-from (+ start 1) count)]
    [(and
        (> count start)
        (string.eq (cli_option.cli-argv start) "--package-deps-worker"))
      (build-package-deps-worker-run-from (+ start 1) count producer-identity)]
    [(and (> count start) (string.eq (cli_option.cli-argv start) "--deps-only"))
      (build-package-deps-only-run-from (+ start 1) count producer-identity)]
    [(and (> count start) (string.eq (cli_option.cli-argv start) "--direct"))
      (build-direct-from (+ start 1) count producer-identity)]
    [else (build-direct-from start count producer-identity)]))