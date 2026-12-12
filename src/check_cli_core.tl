(import cli_event_core as events)

;; check_cli_core.tl - Self-hosted `check` (typecheck) command logic.
;;
;; Main-free, so the unified `main.tl` dispatcher runs the command without a
;; duplicate `main`.
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.text_buf)
(import source_text_core as source_text)
(import cli_option_core as cli_option)
(import compiler_target_cfg_core as target_cfg)
(import compiler_cfg_core as cfg_core)
(import compiler_check_core)
(import package_profile_core as pkg_profile)
(import stdlib.clone as clone_gen)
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
(import package_dep_core)
(import test_cli_core)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import sym_i64_env)
(import stdlib.arena)
(import lint_driver_core)
(import lint_core)
(import lint_config_core as lint_config)
(import lint_policy_core as lint_policy)
(import lint_result_core as lint_result)
(import lint_baseline_cli as lint_baseline)

(defenum SelfhostCheckConfig
  (File
    String
    compiler_load.ResolvedCompilerConfig
    cli_option.CompilerInvocationPaths)
  (Batch
    String
    compiler_load.ResolvedCompilerConfig
    cli_option.CompilerInvocationPaths)
  (Package String bool cli_option.CliCompileOptions))

(defenum ResultSelfhostCheckConfig
  (:must-use)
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
    "--stdlib-root <dir> --max-errors <n> --cfg <name> --target <target> --backend-mode <mode> --opt-level <0|1|2|s> -Os --debug|-g|--backtrace --manifest-path <file> --batch <file> "
    (cli_option.cli-package-options)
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
        [(cli_option.cli-package-option! (&mut options) (&mut args)) unit]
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
    (when
      (or has-input has-batch)
      (cli_option.cli-option-validate-target-cfg! (&mut args) (& options) true))
    (compiler_driver_core.compiler-driver-use-error-limit!
      options.paths.max-errors)
    (cond
      [args.failed (Err args.error)]
      [(and
          (cli_option.cli-package-mode-options? (& options))
          (or has-input has-batch))
        (Err (string.copy (& cli_option.cli-package-mode-error)))]
      [(and has-batch has-input)
        (Err "selfhost-check: cannot combine input path with --batch")]
      [(and has-batch has-manifest)
        (Err "selfhost-check: cannot combine --batch with --manifest-path")]
      [(and has-input has-manifest)
        (Err "selfhost-check: cannot combine input path with --manifest-path")]
      [has-batch
        (let
          [config : compiler_load.ResolvedCompilerConfig
            (compiler_load.compiler-resolve-source-config (& options))]
          (Ok (Batch batch-path config options.paths)))]
      [has-input
        (let
          [config : compiler_load.ResolvedCompilerConfig
            (compiler_load.compiler-resolve-source-config (& options))]
          (Ok (File input-path config options.paths)))]
      [else (Ok (Package manifest-path has-manifest options))])))

(define (selfhost-check-print-lint [rendered : String])
  (:cold) : unit
  (when
    (> (string.string-length (& rendered)) 0)
    (events.report-error (& rendered))))

(define (selfhost-check-print-passed)
  (:cold) : i64
  (events.write-report "Type checking passed!\n")
  0)

(define (selfhost-check-report-diagnostics
  [diagnostics : cdiag.CompilerDiagnosticList])
  (:cold) : unit
  (when
    (events.machine?)
    (compiler_driver_core.compiler-driver-emit-checked-diagnostics!
      (& diagnostics)
      (tc.tc-job-state-error-budget (tc.tc-serial-job-state)))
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
    (compiler_driver_core.compiler-driver-emit-checked-diagnostics!
      (& diagnostics)
      (tc.tc-job-state-error-budget (tc.tc-serial-job-state)))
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

;; The configured lint a check publishes from its own check: the resolved
;; policy and prepared baseline run (or 0), or none for the internal batch mode.
(defenum SelfhostCheckLint
  (Disabled)
  (Enabled lint_policy.LintPolicyResolution i64))

;; Whether a project policy or baseline configures the lint: a check then
;; publishes lint's whole result, otherwise only its must-use findings.
(define (selfhost-check-lint-configured? [lint : (& SelfhostCheckLint)])
  (:cold) : bool
  (match lint
    [(Enabled policy run)
      (or (lint_policy.lint-policy-configured? policy) (!= run 0))]
    [(Disabled) false]))

;; Start the baseline `resolved` configures, reporting its configuration
;; problems as `typelisp lint` does.
(define (selfhost-check-start-lint
  [resolved : (& lint_config.ResolvedLintConfig)]
  [cwd : (& str)]
  [root : (& str)]
  [storage : (&mut (__tl_dyn-array lint_baseline.Run))])
  (:cold) : lint_driver_core.LintBaselineStart
  (lint_driver_core.selfhost-lint-start-baseline
    resolved
    (lint_baseline.options)
    cwd
    root
    storage))

(define (selfhost-check-must-use-collector
  [lint : (& SelfhostCheckLint)]
  [path : (& str)]
  [source : (& str)])
  (:cold) : lint_driver_core.SelfhostLintMustUseCollector
  (match lint
    [(Enabled _ run)
      (lint_driver_core.selfhost-lint-must-use-baseline-collector
        path
        run
        source)]
    [(Disabled) (lint_driver_core.selfhost-lint-must-use-collector path)]))

(define (selfhost-check-must-use-observer
  [lint : (& SelfhostCheckLint)]
  [collector : (& lint_driver_core.SelfhostLintMustUseCollector)]
  [facts-arena : i64])
  (:cold) : compiler_check_core.CompilerCheckObserver
  (selfhost-check-source-observer lint collector facts-arena ""))

;: The observer of a check whose facts count for the collected source `only`,
;: or for every collected source when it is empty.
(define (selfhost-check-source-observer
  [lint : (& SelfhostCheckLint)]
  [collector : (& lint_driver_core.SelfhostLintMustUseCollector)]
  [facts-arena : i64]
  [only : (& str)])
  (:cold) : compiler_check_core.CompilerCheckObserver
  (match lint
    [(Enabled policy _)
      (if (and
        (or
          (lint_policy.lint-policy-rule-enabled? policy "unused-must-use-value")
          (lint_driver_core.selfhost-lint-collector-scanning? collector))
        (lint_driver_core.selfhost-lint-collector-collects? collector only))
        (compiler_check_core.CompilerCheckObserver.Observed
          (lint_driver_core.selfhost-lint-must-use-observation-of
            collector
            facts-arena
            only))
        compiler_check_core.CompilerCheckObserver.Unobserved)]
    [(Disabled) compiler_check_core.CompilerCheckObserver.Unobserved]))

;; A check's composed lint findings, rendered, their count, and whether
;; policy denies them. Machine output emits the findings as events and
;; renders none.
(defstruct SelfhostCheckLintReport
  (rendered String)
  (findings i64)
  (denied bool))

(define (selfhost-check-lint-report
  [lint : (& SelfhostCheckLint)]
  [collector : lint_driver_core.SelfhostLintMustUseCollector]
  [path : (& str)]
  [source : (& str)])
  (:cold) : SelfhostCheckLintReport
  (match lint
    [(Enabled policy _)
      (selfhost-check-lint-result-report
        path
        source
        (!= collector.baseline 0)
        (lint_driver_core.selfhost-lint-must-use-collector-result
          collector
          policy))]
    [(Disabled) (SelfhostCheckLintReport "" 0 false)]))

(define (selfhost-check-lint-result-report
  [path : (& str)]
  [source : (& str)]
  [baselined : bool]
  [result : lint_result.LintResult])
  (:cold) : SelfhostCheckLintReport
  (SelfhostCheckLintReport
    (lint_driver_core.selfhost-lint-render-result
      path
      source
      (& result)
      baselined)
    result.len
    result.denied))

(define (selfhost-check-file-outcome
  [input-path : String]
  [options : (& options compiler_load.ResolvedCompilerConfig)]
  [lint : (& SelfhostCheckLint)])
  (:cold) : SelfhostCheckOutcome
  (let
    [target : target_cfg.CompilerTargetCfg
      (selfhost-check-copy-target (& options.values.target))]
    [check-cfgs : sym_i64_env.SymI64Env
      (target_cfg.compiler-target-cfgs-with-names
        target
        (svec.clone-vec (& options.values.cfgs)))]
    [source : String
      (match (events.compiler-phase
        "read"
        (& input-path)
        (compiler_load.compiler-load-try-read-file-text (& input-path)))
        [(OkIoString text) text]
        [(ErrIoString _)
          (return
            (SelfhostCheckOutcome
              1
              ""
              (text_buf.render
                (selfhost-check-append-diagnostics
                  (deref
                    (cdiag.compiler-diagnostic-list-box-single
                      (compiler_load.compiler-load-source-read-diagnostic
                        (& input-path))))
                  (text_buf.empty)))))])]
    [collector : lint_driver_core.SelfhostLintMustUseCollector
      (selfhost-check-must-use-collector lint (& input-path) (& source))]
    [facts-arena : arena.Arena (arena.make)]
    [checked : compiler_check_core.ResultCompilerCheck
      (compiler_check_core.compiler-check-source-observed
        (string.copy (& input-path))
        (string.copy (& source))
        (svec.clone-vec (& options.stdlib-bindings))
        check-cfgs
        (selfhost-check-must-use-observer
          lint
          (& collector)
          (arena.raw-handle facts-arena)))]
    [_facts : unit (arena.destroy-safe! facts-arena)]
    ;; Lint findings follow the check's advisories and primary diagnostics;
    ;; a denied finding fails the command after its remaining preflights.
    (match checked
      [(Ok _ advisories)
        (let
          ;; The inline-test phase must not see this check's interns: it
          ;; re-expands the same generated modules, and names resolved
          ;; against this phase's ids go unbound. Its cfgs are interned below.
          [_fresh-interns : unit
            (compiler_check_core.compiler-check-reset-interns!)]
          ;; As lint checks a source's tests, the test phase adds its own
          ;; findings, those inside test code among them.
          [_test-phase : unit
            (lint_driver_core.selfhost-lint-collector-begin-test-phase!
              (&mut collector))]
          [test-facts : arena.Arena (arena.make)]
          [inline : test_cli_core.ResultTlTestInlineCheck
            (test_cli_core.tltest-inline-typecheck-file-with-cfg-result
              (string.copy (& input-path))
              (svec.clone-vec (& options.stdlib-bindings))
              (target_cfg.compiler-target-cfgs-with-names
                target
                (svec.clone-vec (& options.values.cfgs)))
              "typecheck-prefix-inline-check"
              (selfhost-check-must-use-observer
                lint
                (& collector)
                (arena.raw-handle test-facts)))]
          [_test-facts : unit (arena.destroy-safe! test-facts)]
          [_test-phase-end : unit
            (lint_driver_core.selfhost-lint-collector-finish-test-phase!
              (&mut collector))]
          [report : SelfhostCheckLintReport
            (selfhost-check-lint-report
              lint
              collector
              (& input-path)
              (& source))]
          [err-buf : text_buf.TextBuf
            (text_buf.append
              (compiler_driver_core.compiler-driver-append-advisories
                (& advisories)
                (text_buf.empty))
              report.rendered)]
          [outcome : SelfhostCheckOutcome
            (match inline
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
                      (svec.clone-vec (& options.values.cfgs)))))])]
          (if report.denied
            (SelfhostCheckOutcome 1 "" outcome.stderr)
            outcome))]
      [(Err diag advisories)
        (let
          [report : SelfhostCheckLintReport
            (selfhost-check-lint-report
              lint
              collector
              (& input-path)
              (& source))]
          [err-buf : text_buf.TextBuf
            (selfhost-check-append-diagnostics
              (deref diag)
              (compiler_driver_core.compiler-driver-append-advisories
                (& advisories)
                (text_buf.empty)))]
          (SelfhostCheckOutcome
            1
            ""
            (text_buf.render (text_buf.append err-buf report.rendered))))])))

(define (selfhost-check-file
  [input-path : String]
  [options : compiler_load.ResolvedCompilerConfig]
  [paths : (& cli_option.CompilerInvocationPaths)])
  (:cold) : i64
  (let
    ;; The lint policy `typelisp lint` resolves for this one source.
    [resolved : lint_config.ResolvedLintConfig
      (lint_config.resolve-lint-config
        (& (compiler_load.compiler-pkg-settings-empty))
        options
        "sources"
        ""
        (string.copy (& input-path))
        (& paths.cwd)
        (& paths.debug-path-remap)
        true
        (& (lint_config.lint-compatibility)))]
    [storage (__tl_make-array lint_baseline.Run 1)]
    [run : i64
      (match (selfhost-check-start-lint
        (& resolved)
        (& paths.cwd)
        "."
        (&mut storage))
        [(Ready value) value]
        [(Failed status) (return status)])]
    [lint : SelfhostCheckLint (Enabled resolved.policy run)]
    [outcome : SelfhostCheckOutcome
      (selfhost-check-file-outcome input-path (& resolved.compiler) (& lint))]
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
            ;; The process's peak so far: flat from the first job to the last
            ;; when no job retains another's state.
            (when
              (events.compiler-telemetry?)
              (events.int-field
                (&mut out)
                "peak_rss_kib"
                (events.peak-rss-kib 0)))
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
          (selfhost-check-file-outcome
            (string.copy input-path)
            options
            (& SelfhostCheckLint.Disabled))]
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

(define (selfhost-check-package-entry-path
  [manifest-dir : String]
  [manifest : compiler_load.CompilerPkgManifest])
  (:cold) : String
  (compiler_load.compiler-load-normalize-path
    (compiler_load.compiler-load-join-root-path manifest-dir manifest.entry)))

;; The collector of a package check's lint. A configured lint collects lint's
;; production sources of the package, each seeded with the syntax lint of a
;; parse-only pass and the scans its check reads, so the one check's facts
;; cover them; otherwise the entry's must-use findings. Each parse-only pass
;; is a `lint-scan` telemetry phase.
(define (selfhost-check-package-lint-collector
  [lint : (& SelfhostCheckLint)]
  [entry-path : (& str)]
  [manifest-path : (& str)]
  [manifest-dir : (& str)]
  [manifest : (& compiler_load.CompilerPkgManifest)]
  [values : (& compiler_load.ResolvedCompilerValues)]
  [roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env])
  (:cold) : lint_driver_core.SelfhostLintMustUseCollector
  (match lint
    [(Enabled policy run)
      (when
        (selfhost-check-lint-configured? lint)
        (let
          ;; The closure walk resets the interns `cfgs` was built with, so
          ;; each source's pass rebuilds its cfgs from their names.
          [cfg-names : cfg_core.CompilerCfgSnapshot
            (cfg_core.compiler-cfg-snapshot-from-env cfgs)]
          [paths : svec.Vec
            (events.compiler-phase
              "lint-scan"
              manifest-path
              (lint_driver_core.selfhost-lint-package-closure
                manifest-path
                manifest-dir
                manifest
                roots
                values))]
          [count : i64 (svec.len (& paths))]
          [sources : (__tl_dyn-array
            lint_driver_core.SelfhostLintCollectedSource)
            (__tl_make-array lint_driver_core.SelfhostLintCollectedSource count)]
          (for [index (iterator.range 0 count)]
            (let
              [path : String (svec.get (& paths) index "")]
              [text : String (selfhost-check-read-source (& path))]
              (set!
                (array-ref sources index)
                (lint_driver_core.SelfhostLintCollectedSource
                  (string.copy (& path))
                  (string.copy (& text))
                  (events.compiler-phase
                    "lint-scan"
                    (& path)
                    (lint_driver_core.selfhost-lint-source-syntax
                      (& path)
                      (& text)
                      roots
                      (cfg_core.compiler-cfg-snapshot-to-env (& cfg-names))
                      policy))))))
          (return
            (lint_driver_core.selfhost-lint-sources-collector sources run))))]
    [(Disabled) unit])
  (selfhost-check-must-use-collector
    lint
    entry-path
    (& (selfhost-check-read-source entry-path))))

(define (selfhost-check-read-source [path : (& str)])
  (:cold) : String
  (match (compiler_load.compiler-load-session-try-read-source-text path)
    [(OkIoString text) text]
    [(ErrIoString _) ""]))

;; A package check's lint report: a configured lint's findings in every
;; collected source, even when the check failed before reaching it (syntax
;; findings are reliable on their own); otherwise the entry's must-use
;; findings.
(define (selfhost-check-package-lint-report
  [lint : (& SelfhostCheckLint)]
  [collector : lint_driver_core.SelfhostLintMustUseCollector])
  (:cold) : SelfhostCheckLintReport
  (let
    [owned : lint_driver_core.SelfhostLintMustUseCollector collector]
    [out : SelfhostCheckLintReport (SelfhostCheckLintReport "" 0 false)]
    (match lint
      [(Enabled policy _)
        (when
          (selfhost-check-lint-configured? lint)
          (for [index
            (iterator.range
              0
              (lint_driver_core.selfhost-lint-collector-count (& owned)))]
            (let
              [path : String
                (lint_driver_core.selfhost-lint-collector-path (& owned) index)]
              [text : String
                (lint_driver_core.selfhost-lint-collector-text (& owned) index)]
              [report : SelfhostCheckLintReport
                (selfhost-check-lint-result-report
                  (& path)
                  (& text)
                  (!= owned.baseline 0)
                  (lint_driver_core.selfhost-lint-collector-source-result
                    (&mut owned)
                    index
                    (lint_core.lint-findings-empty)
                    policy))]
              (set!
                out
                (SelfhostCheckLintReport
                  (str_cat.str-cat out.rendered report.rendered)
                  (+ out.findings report.findings)
                  (or out.denied report.denied)))))
          (return out))]
      [(Disabled) unit])
    (let
      [path : String
        (lint_driver_core.selfhost-lint-collector-path (& owned) 0)]
      [text : String
        (lint_driver_core.selfhost-lint-collector-text (& owned) 0)]
      (selfhost-check-lint-report lint owned (& path) (& text)))))

;: The test-phase checks of `sources`, the package's with inline tests, whose
;: findings join `collector`. Each counts facts for its own source alone, as
;: lint's test phase does. `cfgs` and `graph-cfgs` carry no `test`.
(define (selfhost-check-package-test-phase!
  [lint : (& SelfhostCheckLint)]
  [collector : (&mut lint_driver_core.SelfhostLintMustUseCollector)]
  [sources : (& svec.Vec)]
  [stdlib-roots : (& svec.Vec)]
  [manifest-dir : (& str)]
  [package-name : (& str)]
  [deps : (& compiler_load.CompilerPkgDeps)]
  [cfgs : sym_i64_env.SymI64Env]
  [graph-cfgs : sym_i64_env.SymI64Env]
  [graph-roots : (& svec.Vec)]
  [cache-scope-prefix : (& str)])
  (:cold) : i64
  (lint_driver_core.selfhost-lint-collector-begin-test-phase! collector)
  (let
    [facts-arena : arena.Arena (arena.make)]
    [inline : (__tl_dyn-array test_cli_core.TlTestInlineSource)
      (__tl_make-array test_cli_core.TlTestInlineSource 0)]
    (for [index (iterator.range 0 (svec.len sources))]
      (let
        [source : String (svec.get sources index "")]
        [path : String (compiler_load.compiler-load-normalize-path (& source))]
        (__tl_array-push!
          inline
          (test_cli_core.TlTestInlineSource
            source
            (selfhost-check-source-observer
              lint
              collector
              (arena.raw-handle facts-arena)
              (& path))
            (lint_driver_core.selfhost-lint-collector-tracks-unsafe?
              collector
              (& path))
            (__tl_make-array ast.AstSourceSpan 0)))))
    (let
      [status : i64
        (test_cli_core.tltest-inline-typecheck-package-sources-with-cfg
          (&mut inline)
          (svec.clone-vec stdlib-roots)
          (string.copy manifest-dir)
          (string.copy package-name)
          (compiler_load.clone-compiler-pkg-deps deps)
          cfgs
          graph-cfgs
          graph-roots
          (string.copy cache-scope-prefix))]
      (arena.destroy-safe! facts-arena)
      (for [index (iterator.range 0 (array-length inline))]
        (when
          (array-ref inline index).track-unsafe
          (lint_driver_core.selfhost-lint-collector-test-phase-unsafe!
            collector
            (&
              (compiler_load.compiler-load-normalize-path
                (& (array-ref inline index).path)))
            (& (array-ref inline index).unused-unsafe))))
      (lint_driver_core.selfhost-lint-collector-finish-test-phase! collector)
      status)))

;; What a package's production check leaves its preflights, owned by the
;; command's arena: whether it passed, and the paths and package sources it
;; reached.
(defstruct SelfhostCheckPackageProduction
  (passed bool)
  (reachable ast.AstDeclPathList)
  (sources svec.Vec))

(clone_gen.gen-clone SelfhostCheckPackageProduction)

;: The one production check of a package's entry: its TLI, dependencies, load
;: and typecheck live in a scratch arena that retires, with the session, before
;: the inline-test and doctest preflights run. Advisories and diagnostics are
;: printed; lint findings land in `collector`.
(define (selfhost-check-package-production
  [entry-path : (& str)]
  [manifest-dir : (& str)]
  [normal-deps : (& compiler_load.CompilerPkgDeps)]
  [emit-entry : bool]
  [options : (& compiler_load.ResolvedCompilerConfig)]
  [cli-options : (& cli_option.CliCompileOptions)]
  [lint : (& SelfhostCheckLint)]
  [collector : (&mut lint_driver_core.SelfhostLintMustUseCollector)])
  (:cold) : SelfhostCheckPackageProduction
  (let
    [home : arena.Arena (arena.current)]
    (with-scratch
      (let
        [production : SelfhostCheckPackageProduction
          (unsafe
            ;; unsafe: the session installs scratch-owned state; it is reset below
            (selfhost-check-package-production-in
              home
              entry-path
              manifest-dir
              normal-deps
              emit-entry
              options
              cli-options
              lint
              collector))]
        (unsafe
          ;; unsafe: drops the scratch-owned global load session as this arena's
          ;; last act, so no global outlives the state it points into
          (compiler_driver_core.compiler-driver-reset-file-state!))
        (unsafe
          ;; unsafe: resets the global persistent intern arena
          (ci.intern-persistent-arena-reset!))
        production))))

(define (selfhost-check-package-production-in
  [home : arena.Arena]
  [entry-path : (& str)]
  [manifest-dir : (& str)]
  [normal-deps : (& compiler_load.CompilerPkgDeps)]
  [emit-entry : bool]
  [options : (& compiler_load.ResolvedCompilerConfig)]
  [cli-options : (& cli_option.CliCompileOptions)]
  [lint : (& SelfhostCheckLint)]
  [collector : (&mut lint_driver_core.SelfhostLintMustUseCollector)])
  (:cold) : SelfhostCheckPackageProduction
  (compiler_driver_core.compiler-driver-reset-file-state!)
  (let
    [job : tc.TcJobState (tc.tc-serial-job-state)]
    [cfgs : sym_i64_env.SymI64Env
      (compiler_load.compiler-pkg-graph-cfgs
        (target_cfg.clone-compiler-target-cfg (& options.values.target))
        (& options.values.cfgs)
        options.values.debug)]
    [graph-cfgs : sym_i64_env.SymI64Env
      (compiler_load.compiler-pkg-graph-cfgs
        (target_cfg.clone-compiler-target-cfg (& options.values.target))
        (& cli-options.cfgs)
        cli-options.debug)]
    (compiler_load.compiler-load-session-set-package-profile!
      (compiler_load.compiler-load-serial-test-session-state)
      (pkg_profile.clone-package-profile (& options.values.profile)))
    (compiler_check_core.compiler-check-package-begin! job)
    (match (compiler_check_core.compiler-check-package-open-tli-and-deps!
      entry-path
      (target_cfg.clone-compiler-target-cfg (& options.values.target))
      (& options.stdlib-bindings)
      manifest-dir
      normal-deps
      cfgs
      graph-cfgs
      (& cli-options.stdlib-roots))
      [(Err diag)
        (compiler_check_core.compiler-check-package-finish-tli-and-deps!)
        (build_run_core.source-tool-report-package-diagnostic (deref diag))
        (return
          (SelfhostCheckPackageProduction
            false
            (ast.ast-decl-path-list-new)
            (svec.new)))]
      [(Ok) unit])
    (let
      [facts-arena : arena.Arena (arena.make)]
      [observing : compiler_check_core.CompilerCheckObserverState
        (compiler_check_core.compiler-check-observer-begin!
          job
          (selfhost-check-must-use-observer
            lint
            collector
            (arena.raw-handle facts-arena)))]
      [loaded : compiler_load.ResultCompilerLoadWithPaths
        (events.compiler-phase
          "load"
          entry-path
          (compiler_load.compiler-load-package-file-with-runtime-cfg
            entry-path
            (& options.stdlib-bindings)
            manifest-dir
            normal-deps
            emit-entry
            (compiler_check_core.compiler-check-observer-cfgs
              (& observing)
              cfgs)))]
      ;; Reachable paths own their strings and carry no session-local ids.
      [reachable : ast.AstDeclPathList
        (match (& loaded)
          [(Ok _ paths _ seen)
            (compiler_load.compiler-load-package-reachable-paths
              entry-path
              paths
              seen)]
          [(Err _) (ast.ast-decl-path-list-new)])]
      [sources : svec.Vec
        (package_source_core.package-source-reachable-owned-files
          (& reachable)
          manifest-dir
          (& options.stdlib-bindings)
          (& cli-options.paths))]
      [_track : unit
        (lint_driver_core.selfhost-lint-collector-track-unsafe!
          collector
          (tc.tc-job-state-unused-unsafe job))]
      [checked : compiler_check_core.ResultCompilerCheckWithPaths
        (compiler_check_core.compiler-check-package-loaded
          (string.copy entry-path)
          loaded
          (svec.clone-vec (& options.stdlib-bindings))
          (compiler_check_core.compiler-check-observer-cfgs (& observing) cfgs)
          job)]
      [passed : bool
        (match (& checked)
          [(Ok _ _ _) true]
          [(Err _ _) false])]
      (compiler_check_core.compiler-check-observer-finish! observing)
      (compiler_check_core.compiler-check-package-finish-tli-and-deps!)
      (arena.destroy-safe! facts-arena)
      (unsafe
        ;; unsafe: the tracked findings are allocated in the command arena
        (in-arena
          home
          (lint_driver_core.selfhost-lint-collector-finish-unsafe!
            collector
            passed)))
      ;; Advisories, then the check's diagnostics; lint follows them.
      (match checked
        [(Ok _ _ advisories)
          (compiler_driver_core.compiler-driver-print-advisories (& advisories))]
        [(Err diag advisories)
          (compiler_driver_core.compiler-driver-print-advisories (& advisories))
          (selfhost-check-report-diagnostics
            (cdiag.compiler-diagnostic-list-box-shared-view diag))])
      (SelfhostCheckPackageProduction passed reachable sources))))

(defenum SelfhostCheckInlineSources
  (:must-use)
  (Readable svec.Vec)
  (Unreadable (Box cdiag.CompilerDiagnostic)))

(define (selfhost-check-package-inline-sources [sources : (& svec.Vec)])
  (:cold) : SelfhostCheckInlineSources
  (let
    [out : svec.Vec (svec.new)]
    (for [index (iterator.range 0 (svec.len sources))]
      (let
        [source : String (svec.get sources index "")]
        (match (test_cli_core.tltest-discover-inline-tests (& source))
          [(Readable found) (when found (svec.push-ref! (&mut out) source))]
          [(Unreadable)
            (return
              (Unreadable
                (compiler_load.compiler-load-source-read-diagnostic (& source))))])))
    (Readable out)))

(define (selfhost-check-package
  [manifest-path : String]
  [has-manifest : bool]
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
        (selfhost-check-package-sources source-set cli-options))]))

(define (selfhost-check-package-sources
  [source-set : package_source_core.PackageSourceSet]
  [cli-options : cli_option.CliCompileOptions]) : i64
  (let
    [manifest : compiler_load.CompilerPkgManifest source-set.manifest]
    [manifest-dir : String source-set.manifest-dir]
    [entry-path : String
      (selfhost-check-package-entry-path
        (owned_view.compiler-owned-shared-view manifest-dir)
        (owned_view.compiler-owned-shared-view manifest))]
    [emit-entry : bool (selfhost-check-package-kind-entry? manifest.kind)]
    ;; The lint policy `typelisp lint` resolves for this package.
    [lint-config : lint_config.ResolvedLintConfig
      (lint_config.resolve-lint-config
        (& manifest.settings)
        (compiler_load.compiler-pkg-resolve-root-config
          (& manifest.settings)
          (& manifest-dir)
          (& cli-options))
        (string.copy (& manifest.name))
        (string.copy (& source-set.manifest-path))
        ""
        (& cli-options.paths.cwd)
        (& cli-options.paths.debug-path-remap)
        true
        (& (lint_config.lint-compatibility)))]
    [storage (__tl_make-array lint_baseline.Run 1)]
    [run : i64
      (match (selfhost-check-start-lint
        (& lint-config)
        (& cli-options.paths.cwd)
        (& manifest-dir)
        (&mut storage))
        [(Ready value) value]
        [(Failed status) (return status)])]
    [options : compiler_load.ResolvedCompilerConfig lint-config.compiler]
    [lint : SelfhostCheckLint (Enabled lint-config.policy run)]
    ;; The entry and public surface check against normal dependencies; inline
    ;; tests and doctests add the test-only ones.
    [normal-deps : compiler_load.CompilerPkgDeps
      (build_run_core.source-tool-package-deps-view
        (& manifest.deps)
        (package_dep_core.PackageDepContext.NormalContext)
        (target_cfg.clone-compiler-target-cfg (& options.values.target)))]
    [test-deps : compiler_load.CompilerPkgDeps
      (build_run_core.source-tool-package-deps-view
        (& manifest.deps)
        (package_dep_core.PackageDepContext.TestContext)
        (target_cfg.clone-compiler-target-cfg (& options.values.target)))]
    (unless
      (build_run_core.source-tool-validate-package-target-cfg
        (& source-set.manifest-path)
        (& options.values))
      (return 1))
    (match (build_run_core.source-tool-build-package-deps-only!
      (& source-set.manifest-path)
      (target_cfg.clone-compiler-target-cfg (& options.values.target))
      (package_dep_core.PackageDepContext.TestContext)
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
      ;; Must-use facts come from the one entry check; the observation covers
      ;; its parse so macro origins match `typelisp lint`. A configured lint
      ;; observes every package source the check reaches, seeded with the
      ;; syntax lint of a parse-only pass taken before the check loads them.
      [collector : lint_driver_core.SelfhostLintMustUseCollector
        (selfhost-check-package-lint-collector
          (& lint)
          (& entry-path)
          (& source-set.manifest-path)
          (& manifest-dir)
          (& manifest)
          (& options.values)
          (&
            (lint_driver_core.selfhost-lint-package-import-roots
              (& entry-path)
              (& manifest-dir)
              (& options.stdlib-bindings)))
          (compiler_load.compiler-pkg-graph-cfgs
            (target_cfg.clone-compiler-target-cfg (& options.values.target))
            (& options.values.cfgs)
            options.values.debug))]
      [production : SelfhostCheckPackageProduction
        (selfhost-check-package-production
          (& entry-path)
          (& manifest-dir)
          (& normal-deps)
          emit-entry
          (& options)
          (& cli-options)
          (& lint)
          (&mut collector))]
      [reachable : ast.AstDeclPathList production.reachable]
      [sources : svec.Vec production.sources]
      (if production.passed
        (let
          ;; Each test-bearing source's test-phase check adds its own
          ;; findings, as lint's does.
          [inline-sources : svec.Vec
            (match (selfhost-check-package-inline-sources (& sources))
              [(Readable files) files]
              [(Unreadable diag)
                (compiler_driver_core.compiler-driver-report-source-diagnostic
                  (deref diag))
                (return 1)])]
          [inline-status : i64
            (if (> (svec.len (& inline-sources)) 0)
              (selfhost-check-package-test-phase!
                (& lint)
                (&mut collector)
                (& inline-sources)
                (& options.stdlib-bindings)
                (& manifest-dir)
                (& manifest.name)
                (& test-deps)
                (compiler_load.compiler-pkg-graph-cfgs
                  (target_cfg.clone-compiler-target-cfg
                    (& options.values.target))
                  (& options.values.cfgs)
                  options.values.debug)
                (compiler_load.compiler-pkg-graph-cfgs
                  (target_cfg.clone-compiler-target-cfg
                    (& options.values.target))
                  (& cli-options.cfgs)
                  cli-options.debug)
                (& cli-options.stdlib-roots)
                "typecheck-prefix-inline-check-package")
              0)]
          (when (!= inline-status 0) (return inline-status))
          (let
            ;; Lint findings follow the entry check's advisories; a
            ;; denied finding fails the command after the doctest
            ;; preflight.
            [report : SelfhostCheckLintReport
              (selfhost-check-package-lint-report (& lint) collector)]
            [_printed : unit (selfhost-check-print-lint report.rendered)]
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
                  test-deps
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
                    cli-options.stdlib-roots)))]
            (cond
              [(!= doctest-status 0) doctest-status]
              [report.denied 1]
              [else (selfhost-check-print-passed)])))
        ;; The check's diagnostics are printed; reliable lint follows.
        (let
          [report : SelfhostCheckLintReport
            (selfhost-check-package-lint-report (& lint) collector)]
          (selfhost-check-print-lint report.rendered)
          1)))))

;; Run the `check` command over arguments starting at `start`.
(define (selfhost-check-run-from [start : i64] [count : i64])
  (:cold) : i64
  (match (selfhost-check-config-from start count)
    [(Ok config)
      (match config
        [(File input-path options paths)
          (compiler_load.compiler-command-session-finish
            (compiler_load.compiler-command-session-enter (& paths))
            (selfhost-check-file input-path options (& paths)))]
        [(Batch batch-path options paths)
          (compiler_load.compiler-command-session-finish
            (compiler_load.compiler-command-session-enter (& paths))
            (selfhost-check-batch batch-path options))]
        [(Package manifest-path has-manifest options)
          (compiler_load.compiler-command-session-finish
            (compiler_load.compiler-command-session-enter (& options.paths))
            (selfhost-check-package manifest-path has-manifest options))])]
    [(Err message)
      (events.report-error message)
      1]))