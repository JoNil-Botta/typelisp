;; package_fetch_cli_core.tl - `typelisp fetch`: resolve the root package's
;; active direct dependencies for one target and dependency context under the
;; package policy (`package_policy_core`), publish verified exact sources to
;; the package cache, and maintain typelisp.lock as the policy permits.
;;
;; It shares the resolution path of every package consumer and stops there:
;; nothing is compiled, assembled, linked, or run, and no runtime or TLCI
;; artifact is produced. The default context is `test`, the superset.
(import cli_option_core as cli_option)
(import cli_event_core as events)
(import build_cli_core)
(import build_run_core)
(import compiler_load as load)
(import package_dep_core)
(import package_policy_core as pkg_policy)
(import compiler_target_cfg_core as target_cfg)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)

(define (fetch-cli-options) : String
  (str_cat.str-cat-scoped
    "--manifest-path <file> --target <target> --dependency-context <normal|test>"
    (pkg_policy.package-policy-cli-options)))

(defstruct FetchConfig
  (manifest-path String)
  (has-manifest bool)
  (context package_dep_core.PackageDepContext)
  (options cli_option.CliCompileOptions))

(defenum ResultFetchConfig
  (:must-use)
  (Ok FetchConfig)
  (Err String))

(define (fetch-config-from [idx : i64] [count : i64]) : ResultFetchConfig
  (let
    [args : cli_option.CliArgs
      (cli_option.cli-args "fetch" (fetch-cli-options) idx count)]
    [config : FetchConfig
      (FetchConfig
        ""
        false
        (package_dep_core.PackageDepContext.TestContext)
        (cli_option.cli-compile-options))]
    [has-context : bool false]
    [has-target : bool false]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(pkg_policy.package-policy-flag? (& args.name))
          (let
            [error : String
              (pkg_policy.package-policy-option!
                (&mut config.options.paths.package-policy)
                (& args.name))]
            (unless
              (string.eq (& error) "")
              (cli_option.cli-args-fail! (&mut args) error)))]
        [(string.eq args.name "--target")
          (if has-target
            (cli_option.cli-args-fail!
              (&mut args)
              "fetch: --target was provided more than once")
            (begin
              (set! has-target true)
              (cli_option.cli-compile-option! (&mut config.options) (&mut args))
              unit))]
        [(string.eq args.name "--manifest-path")
          (if config.has-manifest
            (cli_option.cli-args-fail!
              (&mut args)
              "fetch: --manifest-path was provided more than once")
            (begin
              (set! config.manifest-path (cli_option.cli-args-value (& args)))
              (set! config.has-manifest true)))]
        [(string.eq args.name "--dependency-context")
          (if has-context
            (cli_option.cli-args-fail!
              (&mut args)
              "fetch: --dependency-context was provided more than once")
            (match (package_dep_core.package-dep-context-parse
              (& (cli_option.cli-args-value (& args))))
              [(Ok context)
                (set! config.context context)
                (set! has-context true)]
              [(Err message) (cli_option.cli-args-fail! (&mut args) message)]))]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg! (&mut args) "fetch: unknown flag ")]
        [else
          (cli_option.cli-args-fail!
            (&mut args)
            "fetch: accepts no source file; use --manifest-path")]))
    (if args.failed
      (Err args.error)
      (Ok config))))

;; Resolve and verify the active direct dependencies and their manifests.
(define (fetch-package [manifest-path : String] [config : FetchConfig]) : i64
  (match (build_cli_core.build-load-manifest (string.copy (& manifest-path)))
    [(Err failure)
      (build_cli_core.build-package-print-failure failure)
      1]
    [(Ok manifest)
      (let
        [options : cli_option.CliCompileOptions
          (build_cli_core.build-package-graph-options
            (& manifest)
            config.options)]
        [path : String
          (build_cli_core.build-package-normalize-manifest-path manifest-path)]
        (match (build_cli_core.build-package-resolve-manifest-deps
          (&mut options.paths)
          (string.copy (& path))
          (& manifest)
          (package_dep_core.clone-package-dep-context (& config.context))
          (target_cfg.clone-compiler-target-cfg (& options.target)))
          [(Err failure)
            (build_cli_core.build-package-print-failure failure)
            1]
          [(Ok resolved)
            (match (build_cli_core.build-package-dependency-graph
              (& options.paths)
              path
              (&
                (build_run_core.source-tool-package-deps-view
                  (& manifest.deps)
                  (package_dep_core.clone-package-dep-context
                    (& config.context))
                  (target_cfg.clone-compiler-target-cfg (& options.target))))
              (& resolved.deps))
              [(Err failure)
                (build_cli_core.build-package-print-failure failure)
                1]
              [(Ok _) 0])]))]))

;: Run `typelisp fetch` over arguments starting at `idx`.
(define (fetch-run-from [idx : i64] [count : i64]) : i64
  (match (fetch-config-from idx count)
    [(Err message)
      (events.report-error message)
      1]
    [(Ok config)
      (match (load.compiler-load-select-manifest-path
        (string.copy (& config.manifest-path))
        config.has-manifest)
        [(CompilerLoadNoPath)
          (build_run_core.source-tool-report-package-diagnostic
            (load.compiler-load-missing-package-manifest-diagnostic
              "could not find typelisp.pkg from '.' or any parent directory"))
          1]
        [(CompilerLoadSomePath path) (fetch-package path config)])]))