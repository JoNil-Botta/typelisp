(import package_profile_core as pkg_profile)

;; run_cli_core.tl - Selfhost run command logic.
;;
;; Source-file runs build and execute in-process through stdlib fs/process
;; helpers. Package runs reuse the package build path, then execute the emitted
;; binary artifact. `--direct` remains accepted as a compatibility no-op.
(import compiler_backend_state as be_state)
(import stdlib.io)
(import stdlib.process)
(import cli_event_core as events)
(import stdlib.vector)
(import (vector.vector String) as cli_svec)
(import cli_option_core as cli_option)
(import compiler_target_cfg_core as target_cfg)
(import build_run_core)
(import compiler_driver_core as driver)
(import tli_cli_core as tli_cli)
(import compiler_load as load)
(import build_cli_core)
(import doc_test)
(import test_cli_core)
(import stdlib.string)
(import source_text_core as source_text)
(import stdlib.str_cat_runtime as str_cat)

(defenum RunCliConfig
  (Config
    String
    be_state.CompilerBackendTarget
    be_state.CompilerBackendMode
    cli_svec.Vec
    cli_svec.Vec
    process.ProcessStringList
    i64
    build_run_core.SourceToolLinkInputs
    cli_option.CompilerInvocationPaths)
  (Package build_cli_core.BuildConfig process.ProcessStringList))

(defenum ResultRunCliConfig
  (Ok RunCliConfig)
  (Err String))

(define (run-cli-rewrite-build-error [message : String])
  (:cold) : String
  (let
    [prefix : String "build: "]
    [prefix-len : i64 (string.string-length prefix)]
    (if (source_text.starts-with? message prefix)
      (str_cat.str-cat
        "run: "
        (string.substring
          message
          prefix-len
          (- (string.string-length message) prefix-len)))
      message)))

(define (run-cli-source-options)
  (:cold) : String
  (str_cat.str-cat
    "--stdlib-root <dir> --cfg <name> --target <target> --opt-level <0|1|2|s> -Os
     --debug|-g|--backtrace --backend-mode <mode> --link-lib <name>
     --link-search <dir> --link-arg <arg> "
    (tli_cli.tli-sysroot-cli-options)))

(define (run-cli-package-options-end
  [arg-at : (-> i64 String)]
  [idx : i64]
  [count : i64])
  (:cold) : i64
  (while (and (< idx count) (not (string.eq (arg-at idx) "--")))
    (+= idx 1))
  (if (< idx count)
    idx
    count))

;; For a source run, the first unmatched token starts program argv.
(define (run-cli-source-options-end [idx : i64] [count : i64])
  (:cold) : i64
  (let
    [specs : String
      (str_cat.str-cat
        (run-cli-source-options)
        " --message-format <human|json>")]
    (while (< idx count)
      (match (cli_option.cli-option-lookup (& specs) (& (io.arg idx)))
        [(Found _ arity) (+= idx (+ arity 1))]
        [(None) (return idx)]))
    count))

(define (run-cli-message-arguments! [start : i64] [count : i64])
  (:cold) : bool
  (let
    [idx : i64 start]
    [direct? : bool false]
    ;; Leading format pairs disappear before the parser decides whether the
    ;; first argument is a source path. Allow the legacy leading --direct too.
    (while (< idx count)
      (let
        [arg : String (io.arg idx)]
        (cond
          [(string.eq arg "--message-format") (+= idx 2)]
          [(and (not direct?) (string.eq arg "--direct"))
            (set! direct? true)
            (+= idx 1)]
          [else (break)])))
    (if (and (< idx count) (not (cli_option.cli-flag? (& (io.arg idx)))))
      (cli_option.cli-message-arguments!
        run-cli-source-options
        start
        (run-cli-source-options-end (+ idx 1) count)
        false)
      (cli_option.cli-message-arguments!
        build_cli_core.build-package-cli-options
        start
        (run-cli-package-options-end io.arg idx count)
        false))))

(define (run-cli-package-config-from [idx : i64] [count : i64])
  (:cold) : ResultRunCliConfig
  (let
    [separator : i64
      (run-cli-package-options-end cli_option.cli-argv idx count)]
    [runtime-args : process.ProcessStringList
      (if (< separator count)
        (build_run_core.source-tool-args-from-argv
          (+ separator 1)
          count
          (process.args-empty))
        (process.args-empty))]
    (match (build_cli_core.build-config-from idx separator)
      [(Err message) (Err (run-cli-rewrite-build-error message))]
      [(Ok config)
        (match config
          [(Package _ _ _ _) (Ok (Package config runtime-args))]
          [(Source)
            (Err
              "run: source file arguments must appear before run options; use -- before package runtime args")])])))

(define (run-cli-config-from [idx : i64] [count : i64])
  (:cold) : ResultRunCliConfig
  (if (or (<= count idx) (cli_option.cli-flag? (cli_option.cli-argv idx)))
    (run-cli-package-config-from idx count)
    (let
      [source : String (cli_option.cli-argv idx)]
      [args : cli_option.CliArgs
        (cli_option.cli-args "run" (run-cli-source-options) (+ idx 1) count)]
      [runtime-args : process.ProcessStringList (process.args-empty)]
      [link-inputs : build_run_core.SourceToolLinkInputs
        (build_run_core.source-tool-link-inputs-empty)]
      [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
      (while (cli_option.cli-args-next! (&mut args))
        (cond
          [(tli_cli.tli-sysroot-option!
              (&mut options.paths.sysroot)
              (&mut args))
            unit]
          [(cli_option.cli-compile-option! (&mut options) (&mut args)) unit]
          [(string.eq args.name "--link-lib")
            (set!
              link-inputs
              (build_run_core.source-tool-link-inputs-add-lib
                link-inputs
                (cli_option.cli-args-value (& args))))]
          [(string.eq args.name "--link-search")
            (set!
              link-inputs
              (build_run_core.source-tool-link-inputs-add-search-dir
                link-inputs
                (cli_option.cli-args-value (& args))))]
          [(string.eq args.name "--link-arg")
            (set!
              link-inputs
              (build_run_core.source-tool-link-inputs-add-raw-arg
                link-inputs
                (cli_option.cli-args-value (& args))))]
          ;; `--`, or the first argument that is no run option, starts the
          ;; program's own arguments.
          [else
            (set!
              runtime-args
              (build_run_core.source-tool-args-from-argv
                (if (string.eq args.arg "--")
                  args.next
                  args.index)
                count
                runtime-args))
            (cli_option.cli-args-stop! (&mut args))]))
      (cli_option.cli-option-validate-target-cfg! (&mut args) (& options) true)
      (if args.failed
        (Err args.error)
        (let
          [resolved : load.ResolvedCompilerConfig
            (load.compiler-resolve-source-config (& options))]
          [values : load.ResolvedCompilerValues resolved.values]
          (set! options.paths.debug-info values.debug)
          (Ok
            (Config
              source
              (build_run_core.source-tool-backend-target values.target)
              (build_run_core.source-tool-backend-mode values.backend-mode)
              resolved.stdlib-bindings
              values.cfgs
              runtime-args
              values.opt-level
              link-inputs
              options.paths)))))))

(define (run-cli-run-source-with-doctests
  [source : String]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [cfgs : cli_svec.Vec]
  [runtime-args : process.ProcessStringList]
  [opt-level : i64]
  [mode : be_state.CompilerBackendMode]
  [link-inputs : build_run_core.SourceToolLinkInputs])
  (:cold) : i64
  (let
    [doctest-status : i64
      (doc_test.doc-test-typecheck-file-status
        (string.copy (& source))
        (cli_svec.from-slice (cli_svec.view (& stdlib-roots)))
        (driver.compiler-driver-target-cfg-from-backend target)
        (& cfgs))]
    (if (= doctest-status 0)
      (let
        [inline-test-status : i64
          (test_cli_core.tltest-inline-typecheck-file-with-cfg
            (string.copy (& source))
            (cli_svec.from-slice (cli_svec.view (& stdlib-roots)))
            (driver.compiler-driver-target-cfgs
              target
              (target_cfg.compiler-target-user-cfgs (& cfgs)))
            "typecheck-prefix-inline-run")]
        (if (= inline-test-status 0)
          (begin
            (driver.compiler-driver-reset-file-state!)
            (build_run_core.source-tool-run-source
              source
              target
              stdlib-roots
              cfgs
              runtime-args
              opt-level
              mode
              link-inputs
              true))
          inline-test-status))
      doctest-status)))

(define (run-cli-run-package-artifact
  [bin-path : String]
  [target : be_state.CompilerBackendTarget]
  [runtime-args : process.ProcessStringList])
  (:cold) : i64
  (match (build_run_core.source-tool-run-executable-inherit
    (string.copy (& bin-path))
    target
    runtime-args)
    [(OkProcessOutput output)
      (let
        [status : i64 (process.output-status output)]
        status)]
    [(ErrProcessOutput error)
      (events.report-error
        (str_cat.str-cat
          "Error: failed to run executable '"
          bin-path
          "' for target "
          (build_run_core.source-tool-target-name target)
          ": "
          (process.error-message error)))
      1]))

(define (run-cli-package-artifact-path
  [manifest-path : String]
  [manifest : (& load.CompilerPkgManifest)]
  [profile : pkg_profile.PackageProfile]
  [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (let
    [normalized-path : String
      (build_cli_core.build-package-normalize-manifest-path manifest-path)]
    [manifest-dir : String (load.compiler-load-dirname normalized-path)]
    [artifacts : build_cli_core.BuildPackageArtifactPaths
      (build_cli_core.build-package-artifact-paths
        manifest-dir
        (string.copy (& manifest.name))
        (load.clone-compiler-pkg-kind (& manifest.kind))
        profile
        target)]
    (build_cli_core.build-package-runtime-artifact-path artifacts)))

(define (run-cli-run-package-from-path
  [manifest-path : String]
  [options : cli_option.CliCompileOptions]
  [lock-policy : build_cli_core.BuildPackageLockPolicy]
  [producer-identity : String]
  [runtime-args : process.ProcessStringList])
  (:cold) : i64
  (match (build_cli_core.build-load-manifest (string.copy (& manifest-path)))
    [(Err failure)
      (build_cli_core.build-package-print-failure failure)
      1]
    [(Ok manifest)
      (unless
        (build_cli_core.build-package-kind-entry? manifest.kind)
        (events.report-error
          "run: package manifest kind must be bin to execute")
        (return 1))
      (let
        [graph-options : cli_option.CliCompileOptions
          (build_cli_core.build-package-graph-options
            (& manifest)
            (cli_option.clone-cli-compile-options (& options)))]
        [resolved : load.ResolvedCompilerConfig
          (load.compiler-pkg-resolve-root-config
            (& manifest.settings)
            (& (load.compiler-load-dirname (& manifest-path)))
            (& options))]
        [target : be_state.CompilerBackendTarget
          (build_run_core.source-tool-backend-target
            (target_cfg.clone-compiler-target-cfg (& resolved.values.target)))]
        [artifact-path : String
          (run-cli-package-artifact-path
            (string.copy (& manifest-path))
            (& manifest)
            (pkg_profile.clone-package-profile (& resolved.values.profile))
            target)]
        [build-status : i64
          (build_cli_core.build-package-emit
            (string.copy (& manifest-path))
            manifest
            (& graph-options)
            resolved
            lock-policy
            producer-identity
            false)]
        (if (= build-status 0)
          (run-cli-run-package-artifact artifact-path target runtime-args)
          build-status))]))

(define (run-cli-run-package
  [config : build_cli_core.BuildConfig]
  [producer-identity : String]
  [runtime-args : process.ProcessStringList])
  (:cold) : i64
  (match config
    [(Package manifest-path has-manifest options lock-policy)
      (match (load.compiler-load-select-manifest-path
        manifest-path
        has-manifest)
        [(CompilerLoadNoPath)
          (build_run_core.source-tool-report-package-diagnostic
            (load.compiler-load-missing-package-manifest-diagnostic
              "could not find typelisp.pkg from '.' or any parent directory"))
          1]
        [(CompilerLoadSomePath path)
          (run-cli-run-package-from-path
            path
            options
            lock-policy
            producer-identity
            runtime-args)])]
    [_ 1]))

(define (run-direct-from [idx : i64] [count : i64] [producer-identity : String])
  (:cold) : i64
  (match (run-cli-config-from idx count)
    [(Ok config)
      (match config
        [(Config
            source
            target
            mode
            stdlib-roots
            cfgs
            runtime-args
            opt-level
            link-inputs
            paths)
          (load.compiler-command-session-finish
            (load.compiler-command-session-enter (& paths))
            (run-cli-run-source-with-doctests
              source
              target
              stdlib-roots
              cfgs
              runtime-args
              opt-level
              mode
              link-inputs))]
        [(Package package-config runtime-args)
          (run-cli-run-package package-config producer-identity runtime-args)])]
    [(Err message)
      (events.report-error message)
      1]))

;; Run the `run` command over arguments starting at `start` (the index of the
;; first argument after any subcommand name). The bare form builds and executes
;; in-process.
(define (run-run-from [start : i64] [count : i64] [producer-identity : String])
  (:cold) : i64
  (if (and (> count start) (string.eq (cli_option.cli-argv start) "--direct"))
    (run-direct-from (+ start 1) count producer-identity)
    (run-direct-from start count producer-identity)))