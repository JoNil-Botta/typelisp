(import cli_event_core as events)

;; check_cli_core.tl - Self-hosted `check` (typecheck) command logic.
;;
;; Main-free, so the unified `main.tl` dispatcher runs the command without a
;; duplicate `main`.
(import stdlib.iterator)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.text_buf)
(import source_text_core as source_text)
(import cli_option_core as cli_option)
(import compiler_target_cfg_core as target_cfg)
(import compiler_check_core)
(import compiler_typecheck_core as tc)
(import compiler_driver_core)
(import tli_cli_core as tli_cli)
(import doc_test)
(import compiler_load)
(import compiler_ast_types as ast)
(import compiler_diagnostic as cdiag)
(import compiler_intern as ci)
(import package_source_core)
(import build_run_core)
(import test_cli_core)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import sym_i64_env)

(defenum SelfhostCheckConfig
  (File
    String
    compiler_load.ResolvedCompilerConfig
    cli_option.CompilerInvocationPaths)
  (Batch
    String
    compiler_load.ResolvedCompilerConfig
    cli_option.CompilerInvocationPaths)
  (Package String bool String cli_option.CliCompileOptions))

(defenum ResultSelfhostCheckConfig
  (Ok SelfhostCheckConfig)
  (Err String))

(defstruct SelfhostCheckOutcome
  (status i64)
  (stdout String)
  (stderr String))

;; Parse the `check` config from arguments starting at `start`. `count` is
;; `(arg-count)`.
(define (check-cli-options)
  (:cold) : String
  (str_cat.str-cat
    "--stdlib-root <dir> --cfg <name> --target <target> --backend-mode <mode> --opt-level <0|1|2|s> -Os --debug|-g|--backtrace --manifest-path <file> --batch <file> "
    (cli_option.cli-package-profile-options)
    (tli_cli.tli-sysroot-cli-options)))

(define (selfhost-check-config-from [start : i64] [count : i64])
  (:cold) : ResultSelfhostCheckConfig
  (let
    [args : cli_option.CliArgs
      (cli_option.cli-args "selfhost-check" (check-cli-options) start count)]
    [input-path : String ""]
    [has-input : bool false]
    [manifest-path : String ""]
    [has-manifest : bool false]
    [batch-path : String ""]
    [has-batch : bool false]
    [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(tli_cli.tli-sysroot-option! (&mut options.paths.sysroot) (&mut args))
          unit]
        [(cli_option.cli-package-profile-option! (&mut options) (&mut args))
          unit]
        [(cli_option.cli-compile-option! (&mut options) (&mut args)) unit]
        [(string.eq args.name "--manifest-path")
          (if has-manifest
            (cli_option.cli-args-fail!
              (&mut args)
              "selfhost-check: duplicate --manifest-path")
            (begin
              (set! manifest-path (cli_option.cli-args-value (& args)))
              (set! has-manifest true)))]
        [(string.eq args.name "--batch")
          (if has-batch
            (cli_option.cli-args-fail!
              (&mut args)
              "selfhost-check: duplicate --batch")
            (begin
              (set! batch-path (cli_option.cli-args-value (& args)))
              (set! has-batch true)))]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg!
            (&mut args)
            "selfhost-check: unknown flag ")]
        [has-input
          (cli_option.cli-args-fail-arg!
            (&mut args)
            "selfhost-check: unexpected argument ")]
        [else
          (set! input-path (string.copy (& args.arg)))
          (set! has-input true)]))
    ;; Use the same source membership policy as the editor for implicit
    ;; discovery. A scratch file in a package's target tree stays standalone.
    (when
      (and has-input (not has-batch) (not has-manifest) (not args.failed))
      (let
        [absolute : String
          (package_source_core.package-source-absolute-path
            (& options.paths.cwd)
            (& input-path))]
        (match (compiler_load.compiler-load-discover-manifest (& absolute))
          [(CompilerLoadNoPath) unit]
          [(CompilerLoadSomePath path)
            (when
              (package_source_core.package-source-path-location-eligible-for-root?
                (&
                  (package_source_core.package-source-manifest-dir
                    (string.copy (& path))))
                (& absolute))
              (set! manifest-path path)
              (set! has-manifest true))])))
    (when
      (or (and has-input (not has-manifest)) has-batch)
      (cli_option.cli-option-validate-target-cfg! (&mut args) (& options) true))
    (cond
      [args.failed (Err args.error)]
      [(and
          options.has-profile
          (or (and has-input (not has-manifest)) has-batch))
        (Err (string.copy (& cli_option.cli-package-profile-mode-error)))]
      [(and has-batch has-input)
        (Err "selfhost-check: cannot combine input path with --batch")]
      [(and has-batch has-manifest)
        (Err "selfhost-check: cannot combine --batch with --manifest-path")]
      [has-batch
        (let
          [config : compiler_load.ResolvedCompilerConfig
            (compiler_load.compiler-resolve-source-config (& options))]
          (Ok (Batch batch-path config options.paths)))]
      [(and has-input (not has-manifest))
        (let
          [config : compiler_load.ResolvedCompilerConfig
            (compiler_load.compiler-resolve-source-config (& options))]
          (Ok (File input-path config options.paths)))]
      [else (Ok (Package manifest-path has-manifest input-path options))])))

(define (selfhost-check-print-passed)
  (:cold) : i64
  (events.write-report "Type checking passed!\n")
  0)

(define (selfhost-check-report-diagnostics
  [diagnostics : cdiag.CompilerDiagnosticList])
  (:cold) : unit
  (when
    (events.machine?)
    (compiler_driver_core.compiler-driver-emit-diagnostics! (& diagnostics))
    (return unit))
  (let
    [count : i64 (cdiag.compiler-diagnostic-list-count diagnostics)]
    [sources : cdiag.CompilerDiagnosticSources
      (compiler_driver_core.compiler-driver-diagnostic-sources-new)]
    (for [index (iterator.range 0 count)]
      (events.report-error
        (compiler_driver_core.compiler-driver-render-source-diagnostic-from
          (&mut sources)
          (cdiag.compiler-diagnostic-list-get diagnostics index))))))

(define (selfhost-check-append-diagnostics
  [diagnostics : cdiag.CompilerDiagnosticList]
  [err-buf : text_buf.TextBuf])
  (:cold) : text_buf.TextBuf
  (when
    (events.machine?)
    (compiler_driver_core.compiler-driver-emit-diagnostics! (& diagnostics))
    (return err-buf))
  (let
    [count : i64 (cdiag.compiler-diagnostic-list-count diagnostics)]
    [sources : cdiag.CompilerDiagnosticSources
      (compiler_driver_core.compiler-driver-diagnostic-sources-new)]
    [out : text_buf.TextBuf err-buf]
    (for [index (iterator.range 0 count)]
      (text_buf.append!
        out
        (compiler_driver_core.compiler-driver-render-source-diagnostic-from
          (&mut sources)
          (cdiag.compiler-diagnostic-list-get diagnostics index))))
    out))

(define (selfhost-check-copy-target
  [target : (& target target_cfg.CompilerTargetCfg)])
  (:cold) : target_cfg.CompilerTargetCfg
  (match target
    [(Linux) (Linux)]
    [(Windows) (Windows)]))

(define (selfhost-check-outcome-from-doctest-report
  [err-buf : text_buf.TextBuf]
  [report : doc_test.DocTestRunReport])
  (:cold) : SelfhostCheckOutcome
  (let
    [advisories : String (doc_test.doc-test-run-report-advisories (& report))]
    [err-buf : text_buf.TextBuf
      (if (> (string.string-length (& advisories)) 0)
        (text_buf.append err-buf advisories)
        err-buf)]
    [failed? : bool (not (doc_test.doc-test-run-report-ok? (& report)))]
    [rendered : String (doc_test.doc-test-run-report-render report)]
    (if failed?
      (SelfhostCheckOutcome
        1
        ""
        (text_buf.render (text_buf.append err-buf rendered)))
      (SelfhostCheckOutcome
        0
        "Type checking passed!\n"
        (text_buf.render err-buf)))))

(define (selfhost-check-file-outcome
  [input-path : String]
  [options : (& options compiler_load.ResolvedCompilerConfig)])
  (:cold) : SelfhostCheckOutcome
  (let
    [target : target_cfg.CompilerTargetCfg
      (selfhost-check-copy-target (& options.values.target))]
    [check-cfgs : sym_i64_env.SymI64Env
      (target_cfg.compiler-target-cfgs-with-names
        target
        (svec.clone-vec (& options.values.cfgs)))]
    (match (compiler_check_core.compiler-check-file-with-roots-and-cfg
      (string.copy (& input-path))
      (svec.clone-vec (& options.stdlib-bindings))
      check-cfgs)
      [(Ok _ advisories)
        (let
          [err-buf : text_buf.TextBuf
            (compiler_driver_core.compiler-driver-append-advisories
              (& advisories)
              (text_buf.empty))]
          (match (test_cli_core.tltest-inline-typecheck-file-with-cfg-result
            (string.copy (& input-path))
            (svec.clone-vec (& options.stdlib-bindings))
            (target_cfg.compiler-target-cfgs-with-names
              target
              (svec.clone-vec (& options.values.cfgs)))
            "typecheck-prefix-inline-check")
            [(test_cli_core.ResultTlTestInlineCheck.Err message)
              (SelfhostCheckOutcome
                1
                ""
                (text_buf.render (text_buf.append err-buf message)))]
            [(test_cli_core.ResultTlTestInlineCheck.Ok)
              (selfhost-check-outcome-from-doctest-report
                err-buf
                (doc_test.doc-test-typecheck-file-with-roots-and-cfg
                  input-path
                  (svec.clone-vec (& options.stdlib-bindings))
                  (target_cfg.compiler-target-cfgs-with-names
                    target
                    (svec.clone-vec (& options.values.cfgs)))))]))]
      [(Err diag advisories)
        (let
          [err-buf : text_buf.TextBuf
            (selfhost-check-append-diagnostics
              (deref diag)
              (compiler_driver_core.compiler-driver-append-advisories
                (& advisories)
                (text_buf.empty)))]
          (SelfhostCheckOutcome 1 "" (text_buf.render err-buf)))])))

(define (selfhost-check-file
  [input-path : String]
  [options : compiler_load.ResolvedCompilerConfig])
  (:cold) : i64
  (let
    [outcome : SelfhostCheckOutcome
      (selfhost-check-file-outcome input-path (& options))]
    (when
      (> (string.string-length (& outcome.stderr)) 0)
      (events.report-error (& outcome.stderr)))
    (when
      (> (string.string-length (& outcome.stdout)) 0)
      (events.write-report (& outcome.stdout)))
    outcome.status))

(define (selfhost-check-batch-line-count [text : (& text str)])
  (:cold) : i64
  (let
    [n : i64 (string.string-length text)]
    (if (= n 0)
      0
      (let
        [lines : i64 0]
        (for [i (iterator.range 0 n)]
          (when (= (string.string-ref text i) '\n') (+= lines 1)))
        (if (= (string.string-ref text (- n 1)) '\n')
          lines
          (+ lines 1))))))

(define (selfhost-check-batch-append-stream
  [out : text_buf.TextBuf]
  [text : (& text str)])
  (:cold) : text_buf.TextBuf
  (let
    [n : i64 (string.string-length text)]
    (if (= n 0)
      out
      (let
        [out : text_buf.TextBuf (text_buf.append out (string.copy text))]
        (if (= (string.string-ref text (- n 1)) '\n')
          out
          (text_buf.append out "\n"))))))

(define (selfhost-check-batch-format-entry
  [index : i64]
  [input-path : (& input-path str)]
  [outcome : SelfhostCheckOutcome])
  (:cold) : String
  (let
    [out-lines : i64 (selfhost-check-batch-line-count (& outcome.stdout))]
    [err-lines : i64 (selfhost-check-batch-line-count (& outcome.stderr))]
    [buf : text_buf.TextBuf (text_buf.empty)]
    (text_buf.append! buf "CHECK_BATCH_ENTRY|")
    (text_buf.append-int! buf index)
    (text_buf.append! buf "|")
    (text_buf.append-int! buf outcome.status)
    (text_buf.append! buf "|")
    (text_buf.append-int! buf out-lines)
    (text_buf.append! buf "|")
    (text_buf.append-int! buf err-lines)
    (text_buf.append! buf "|")
    (text_buf.append! buf (string.copy input-path))
    (text_buf.append! buf "\n")
    (text_buf.render
      (selfhost-check-batch-append-stream
        (selfhost-check-batch-append-stream buf (& outcome.stdout))
        (& outcome.stderr)))))

(define (selfhost-check-batch-emit-entry
  [index : i64]
  [input-path : (& input-path str)]
  [outcome : SelfhostCheckOutcome])
  (:cold) : unit
  (if (events.machine?)
    (begin
      (events.report-error (& outcome.stderr))
      (when
        (events.enabled?)
        (with-scratch
          (let
            [out : events.EventRecord (events.begin-record "check-result")]
            (events.int-field (&mut out) "index" index)
            (events.string-field (&mut out) "path" input-path)
            (events.int-field (&mut out) "exit_code" outcome.status)
            (events.finish-record! out)))))
    (io.print-format
      "{}"
      (selfhost-check-batch-format-entry index input-path outcome))))

(define (selfhost-check-batch-paths-from-text [text : (& text str)])
  (:cold) : svec.Vec
  (let
    [n : i64 (string.string-length text)]
    [start : i64 0]
    [paths : svec.Vec (svec.new)]
    (while (< start n)
      (let
        [line-end : i64 (source_text.line-end text start)]
        [next-start : i64 (source_text.next-line-start text line-end)]
        (when
          (> line-end start)
          (svec.push-ref!
            (&mut paths)
            (string.substring text start (- line-end start))))
        (set! start next-start)))
    paths))

(define (selfhost-check-batch-run-entry
  [index : i64]
  [input-path : (& input-path str)]
  [options : (& options compiler_load.ResolvedCompilerConfig)])
  (:cold) : unit
  (let
    [entry : test_cli_core.TlTestEntry (test_cli_core.tltest-entry-new)]
    (in-arena
      entry.owner
      (let
        [outcome : SelfhostCheckOutcome
          (selfhost-check-file-outcome (string.copy input-path) options)]
        (selfhost-check-batch-emit-entry index input-path outcome)))
    (test_cli_core.tltest-entry-finish entry 0)
    unit))

(define (selfhost-check-batch
  [batch-path : String]
  [options : compiler_load.ResolvedCompilerConfig])
  (:cold) : i64
  (match (io.try-read-file (& batch-path))
    [(ErrIoBytes error)
      (events.report-error
        (str_cat.str-cat
          "selfhost-check: failed to read --batch list file: "
          (io.error-message error)
          "\n"))
      1]
    [(OkIoBytes contents)
      (let
        [text : String (byte_buf.to-string contents)]
        [paths : svec.Vec (selfhost-check-batch-paths-from-text (& text))]
        [count : i64 (svec.len (& paths))]
        (if (= count 0)
          (begin
            (events.report-error "selfhost-check: --batch list is empty\n")
            1)
          (begin
            (tli_cli.tli-batch-cache-begin!)
            (for [index (iterator.range 0 count)]
              (let
                [path : String (svec.get (& paths) index "")]
                (selfhost-check-batch-run-entry index (& path) (& options))))
            (tli_cli.tli-batch-cache-end!)
            (tc.tc-prefix-snapshot-cache-clear!)
            (unless
              (events.machine?)
              (io.print-format
                "{}"
                (str_cat.str-cat
                  "CHECK_BATCH_END|"
                  (string.int->string count)
                  "\n")))
            0)))]))

(define (selfhost-check-package-kind-entry?
  [kind : compiler_load.CompilerPkgKind])
  (:cold) : bool
  (match kind
    [(CompilerPkgKindBin) true]
    [(CompilerPkgKindLib) false]))

(define (selfhost-check-package-has-inline-tests? [sources : (& svec.Vec)])
  (:cold) : bool
  (for [index (iterator.range 0 (svec.len sources))]
    (when
      (test_cli_core.tltest-source-has-inline-tests?
        (svec.get sources index ""))
      (return true)))
  false)

(define (selfhost-check-package
  [manifest-path : String]
  [has-manifest : bool]
  [input-path : String]
  [cli-options : cli_option.CliCompileOptions])
  (:cold) : i64
  (match (package_source_core.package-source-resolve-manifest
    "check"
    manifest-path
    has-manifest)
    [(Err failure)
      (build_run_core.source-tool-report-package-source-failure failure false)
      1]
    [(Ok source-set)
      (compiler_load.compiler-command-session-finish
        (compiler_load.compiler-command-session-enter-with-manifests
          (& cli-options.paths)
          (compiler_load.compiler-package-acquire-local-manifests
            (& source-set.manifest-path)
            (& source-set.manifest)))
        (selfhost-check-package-sources source-set input-path cli-options))]))

(define (selfhost-check-package-sources
  [source-set : package_source_core.PackageSourceSet]
  [input-path : String]
  [cli-options : cli_option.CliCompileOptions]) : i64
  (let
    [manifest : compiler_load.CompilerPkgManifest source-set.manifest]
    [manifest-dir : String source-set.manifest-dir]
    [entry-path : String
      (if (string.eq input-path "")
        (compiler_load.compiler-load-normalize-path
          (compiler_load.compiler-load-join-root-path
            (string.copy (& manifest-dir))
            (string.copy (& manifest.entry))))
        (compiler_load.compiler-load-normalize-path (& input-path)))]
    [emit-entry : bool (selfhost-check-package-kind-entry? manifest.kind)]
    [resolved : compiler_load.ResolvedCompilerConfig
      (compiler_load.compiler-pkg-resolve-root-config
        (& manifest.settings)
        (& manifest-dir)
        (& cli-options))]
    [options : compiler_load.ResolvedCompilerConfig resolved]
    (when
      (and
        (not (string.eq input-path ""))
        (not
          (compiler_load.compiler-load-path-under-root?
            (& (compiler_load.compiler-load-canonical-path (& input-path)))
            (& (compiler_load.compiler-load-canonical-path (& manifest-dir))))))
      (cdiag.compiler-diagnostic-report-tool-error
        (ToolUsage)
        ""
        (str_cat.str-cat
          "check: "
          input-path
          " is outside the package selected by "
          (string.copy (& source-set.manifest-path))
          "\n"))
      (return 1))
    (unless
      (build_run_core.source-tool-validate-package-target-cfg
        (& source-set.manifest-path)
        (& options.values))
      (return 1))
    (match (build_run_core.source-tool-build-package-deps-only!
      (& source-set.manifest-path)
      (target_cfg.clone-compiler-target-cfg (& options.values.target))
      (& cli-options)
      (& manifest))
      [(Ok) unit]
      [(Err failure)
        (match failure
          [(ManifestFailure manifest)
            (build_run_core.source-tool-report-worker-manifest-failure manifest)]
          [(or (Reported message) (InvocationFailure message))
            (events.report-error message)])
        (return 1)])
    (let
      [_reset-file-state : unit
        (compiler_driver_core.compiler-driver-reset-file-state!)]
      [job : tc.TcJobState (tc.tc-serial-job-state)]
      [cfgs : sym_i64_env.SymI64Env
        (compiler_load.compiler-pkg-graph-cfgs
          options.values.target
          (& options.values.cfgs)
          options.values.debug)]
      [graph-cfgs : sym_i64_env.SymI64Env
        (compiler_load.compiler-pkg-graph-cfgs
          (target_cfg.clone-compiler-target-cfg (& options.values.target))
          (& cli-options.cfgs)
          cli-options.debug)]
      [_profile : unit
        (compiler_load.compiler-load-session-set-package-profile!
          (compiler_load.compiler-load-serial-test-session-state)
          options.values.profile)]
      [_begin-check : unit
        (compiler_check_core.compiler-check-package-begin! job)]
      (match (compiler_check_core.compiler-check-package-open-tli-and-deps!
        (& entry-path)
        options.values.target
        (& options.stdlib-bindings)
        (& manifest-dir)
        (& manifest.deps)
        cfgs
        graph-cfgs
        (& cli-options.stdlib-roots))
        [(Err diag)
          (compiler_check_core.compiler-check-package-finish-tli-and-deps!)
          (build_run_core.source-tool-report-package-diagnostic (deref diag))
          (return 1)]
        [(Ok) unit])
      (let
        [loaded : compiler_load.ResultCompilerLoadWithPaths
          (events.compiler-phase
            "load"
            (& entry-path)
            (compiler_load.compiler-load-package-file-with-runtime-cfg
              (& entry-path)
              (& options.stdlib-bindings)
              (& manifest-dir)
              (& manifest.deps)
              emit-entry
              cfgs))]
        ;; Reachable paths own their strings and carry no session-local ids.
        [reachable : ast.AstDeclPathList
          (match (& loaded)
            [(Ok _ paths _ seen)
              (compiler_load.compiler-load-package-reachable-paths
                (& entry-path)
                paths
                seen)]
            [(Err _) (ast.ast-decl-path-list-new)])]
        [sources : svec.Vec
          (package_source_core.package-source-reachable-owned-files
            (& reachable)
            (& manifest-dir)
            (& options.stdlib-bindings)
            (& cli-options.paths))]
        [checked : compiler_check_core.ResultCompilerCheckWithPaths
          (if (selfhost-check-package-has-inline-tests? (& sources))
            (begin
              (compiler_check_core.compiler-check-package-finish-tli-and-deps!)
              (let
                [status : i64
                  (test_cli_core.tltest-inline-typecheck-package-sources-with-cfg
                    sources
                    (svec.clone-vec (& options.stdlib-bindings))
                    (string.copy (& manifest-dir))
                    (string.copy (& manifest.name))
                    (compiler_load.clone-compiler-pkg-deps (& manifest.deps))
                    cfgs
                    graph-cfgs
                    (& cli-options.stdlib-roots)
                    "typecheck-prefix-inline-check-package")]
                (when (not (= status 0)) (return status))
                ;; Inline preflight resets the loader pools and interned cfg ids.
                (compiler_check_core.compiler-check-package-entry-file-with-roots-and-cfg
                  entry-path
                  (svec.clone-vec (& options.stdlib-bindings))
                  (string.copy (& manifest-dir))
                  (compiler_load.clone-compiler-pkg-deps (& manifest.deps))
                  emit-entry
                  (compiler_load.compiler-pkg-graph-cfgs
                    options.values.target
                    (& options.values.cfgs)
                    options.values.debug)
                  (compiler_load.compiler-pkg-graph-cfgs
                    (target_cfg.clone-compiler-target-cfg
                      (& options.values.target))
                    (& cli-options.cfgs)
                    cli-options.debug)
                  (& cli-options.stdlib-roots)
                  job)))
            (let
              [r : compiler_check_core.ResultCompilerCheckWithPaths
                (compiler_check_core.compiler-check-package-loaded
                  entry-path
                  loaded
                  (svec.clone-vec (& options.stdlib-bindings))
                  cfgs
                  job)]
              (compiler_check_core.compiler-check-package-finish-tli-and-deps!)
              r))]
        (match checked
          [(Ok _ _ advisories)
            (compiler_driver_core.compiler-driver-print-advisories
              (& advisories))
            (let
              [_reset-after-entry : unit
                (begin
                  (compiler_driver_core.compiler-driver-reset-file-state!)
                  (ci.intern-persistent-arena-reset!))]
              [doctest-status : i64
                (doc_test.doc-test-report-status
                  (doc_test.doc-test-typecheck-package-paths-with-roots-and-cfg
                    reachable
                    options.stdlib-bindings
                    manifest-dir
                    manifest.deps
                    (&
                      (compiler_check_core.compiler-check-package-config
                        (compiler_load.compiler-pkg-graph-cfgs
                          (target_cfg.clone-compiler-target-cfg
                            (& options.values.target))
                          (& options.values.cfgs)
                          options.values.debug)
                        (compiler_load.compiler-pkg-graph-cfgs
                          options.values.target
                          (& cli-options.cfgs)
                          cli-options.debug)
                        cli-options.stdlib-roots))))]
              (if (= doctest-status 0)
                (selfhost-check-print-passed)
                doctest-status))]
          [(Err diag advisories)
            (compiler_driver_core.compiler-driver-print-advisories
              (& advisories))
            (selfhost-check-report-diagnostics
              (cdiag.compiler-diagnostic-list-box-shared-view diag))
            1])))))

;; Run the `check` command over arguments starting at `start`.
(define (selfhost-check-run-from [start : i64] [count : i64])
  (:cold) : i64
  (match (selfhost-check-config-from start count)
    [(Ok config)
      (match config
        [(File input-path options paths)
          (compiler_load.compiler-command-session-finish
            (compiler_load.compiler-command-session-enter (& paths))
            (selfhost-check-file input-path options))]
        [(Batch batch-path options paths)
          (compiler_load.compiler-command-session-finish
            (compiler_load.compiler-command-session-enter (& paths))
            (selfhost-check-batch batch-path options))]
        [(Package manifest-path has-manifest input-path options)
          (compiler_load.compiler-command-session-finish
            (compiler_load.compiler-command-session-enter (& options.paths))
            (selfhost-check-package
              manifest-path
              has-manifest
              input-path
              options))])]
    [(Err message)
      (events.report-error message)
      1]))