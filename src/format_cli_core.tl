;; format_cli_core.tl - Self-hosted `fmt` command logic.
;;
;; The formatter CLI logic, main-free so the unified `main.tl` dispatcher and
;; the formatter tests can run the `fmt` command without duplicating a `main`.
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as fmt_svec)
(import cli_option_core as cli_option)
(import compiler_diagnostic as cdiag)
(import format_tokens as tokens)
(import format_rules)
(import unified_diff_core as unified_diff)
(import package_source_core)
(import compiler_load as load)
(import compiler_target_cfg_core as target_cfg)
(import rewrite_tx_core as rewrite_tx)
(import rewrite_tx_publish)
(import (vector.vector rewrite_tx.Candidate core) as fmt_cvec)

(defenum FmtConfig
  (File bool fmt_svec.Vec)
  (Package bool String bool cli_option.CliCompileOptions))

(defenum ResultFmtConfig
  (:must-use)
  (Ok FmtConfig)
  (Err String))

(defenum ResultFmtWrite
  (:must-use)
  (Ok)
  (Err String))

(define (fmt-write-error-message [path : String] [error : io.IoError])
  (:cold) : String
  (str_cat.str-cat "fmt: failed to write " path ": " (io.error-message error)))

(define (fmt-try-write-formatted-file [path : String] [formatted : String])
  (:cold) : ResultFmtWrite
  (match (io.try-write-file (& path) (byte_buf.str-as-bytes (& formatted)))
    [(OkIoUnit) Ok]
    [(ErrIoUnit error) (Err (fmt-write-error-message path error))]))

(define (fmt-write-formatted-file [path : String] [formatted : String])
  (:cold) : i64
  (match (fmt-try-write-formatted-file path formatted)
    [(Ok) 0]
    [(Err message)
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message
          (ToolWrite)
          (str_cat.str-cat message "\n")))
      1]))

(define (fmt-source-error-message
  [path : String]
  [err : tokens.FormatSourceError])
  (:cold) : String
  (let
    [span : tokens.FormatSourceSpan (tokens.format-source-error-span err)]
    (cdiag.compiler-diagnostic-render-tool-source
      (&
        (cdiag.compiler-diagnostic-tool
          (FmtParse)
          (cdiag.compiler-diagnostic-simple
            path
            (tokens.format-source-span-start-line span)
            (tokens.format-source-span-start-col span)
            (tokens.format-source-error-message err)))))))

(define (fmt-config-from [start : i64] [count : i64])
  (:cold) : ResultFmtConfig
  (let
    [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
    [args : cli_option.CliArgs
      (cli_option.cli-args
        "fmt"
        "--stdlib-root <dir> --cfg <name> --target <target> --check --manifest-path <file>"
        start
        count)]
    [check : bool false]
    [paths : fmt_svec.Vec (fmt_svec.new)]
    [manifest-path : String ""]
    [has-manifest : bool false]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        ;; Formatting retains every CST branch and does not load imports.
        [(cli_option.cli-compile-option! (&mut options) (&mut args)) unit]
        [(string.eq args.name "--check") (set! check true)]
        [(string.eq args.name "--manifest-path")
          (if has-manifest
            (cli_option.cli-args-fail!
              (&mut args)
              "fmt: duplicate --manifest-path")
            (begin
              (set! manifest-path (cli_option.cli-args-value (& args)))
              (set! has-manifest true)))]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg! (&mut args) "fmt: unknown flag ")]
        [else (fmt_svec.push-ref! (&mut paths) (string.copy (& args.arg)))]))
    (unless
      (fmt_svec.is-empty? (& paths))
      (cli_option.cli-option-validate-target-cfg! (&mut args) (& options) false))
    (cond
      [args.failed (Err args.error)]
      [(fmt_svec.is-empty? (& paths))
        (Ok (Package check manifest-path has-manifest options))]
      [has-manifest
        (Err "fmt: cannot combine input paths with --manifest-path")]
      [else (Ok (File check paths))])))

;; `io.stderr-write` exits 134 when stderr fails, as `io.print-error` does, so
;; this unbounded rendering either completes or ends the process.
(define (fmt-diff-stderr-sink [chunk : (& bytes)])
  (:cold) : i64
  (io.stderr-write chunk)
  0)

(define (fmt-check-diff [path : String] [source : String] [formatted : String])
  (:cold) : i64
  (match (unified_diff.render
    (& path)
    (& source)
    (& formatted)
    (unified_diff.unbounded)
    fmt-diff-stderr-sink).outcome
    [(Complete) 1]
    [_ (io.panic "fmt: unbounded stderr diff stopped early\n")]))

;; One file's status and, when write mode would change it, the bytes read and
;; their formatting.
(defstruct FmtFile
  (status i64)
  (changed bool)
  (source String)
  (formatted String))

(clone.gen-clone FmtFile)

(define (fmt-format-file [check : bool] [path : String])
  (:cold) : FmtFile
  (let
    [source : String (cli_option.cli-tool-read-source (& path))]
    (match (format_rules.format-rules-render-source-width-result
      (string.copy (& source))
      80)
      [(Ok formatted)
        (cond
          [(string.eq source formatted) (FmtFile 0 false "" "")]
          [check
            (io.print-error
              (cdiag.compiler-diagnostic-tool-message
                (FmtCheck)
                (str_cat.str-cat-scoped "fmt: would reformat " path "\n")))
            (FmtFile (fmt-check-diff path source formatted) false "" "")]
          [else (FmtFile 0 true source formatted)])]
      [(Err err)
        (io.print-error
          (str_cat.str-cat (fmt-source-error-message path err) "\n"))
        (FmtFile 1 false "" "")])))

;; Parsing and rendering retain a complete token stream and CST. Reclaim that
;; scratch state after each file so multi-file formatter invocations do not grow
;; the process-lifetime arena with the size of the whole corpus; only a changed
;; file's bytes are cloned out.
(define (fmt-format-file-scoped [check : bool] [path : String])
  (:cold) : FmtFile
  (with-scratch
    ;; The indirect-call union reaches optimizer globals only in some linked
    ;; programs (the Windows target links a different set), and the formatter
    ;; stores nothing into globals.
    ;; lint-allow: unused-unsafe
    (unsafe
      (fmt-format-file check path))))

(define (fmt-report [error : bool] [line : String])
  (:cold) : unit
  (io.print-error
    (if error
      (cdiag.compiler-diagnostic-tool-message
        (ToolWrite)
        (str_cat.str-cat line "\n"))
      (str_cat.str-cat line "\n"))))

;; Publish every changed file through one rewrite transaction: a crash or
;; failure leaves either all old or all new contents, and a file edited since
;; it was read is reported as stale with nothing written.
(define (fmt-publish
  [changes : (&mut changes-l fmt_cvec.Vec)]
  [fault : (-> i64 i64 rewrite_tx.Fault)])
  (:cold) : i64
  (match (rewrite_tx_publish.publish "fmt" changes fault fmt-report)
    [(Committed) 0]
    [(Unchanged) 0]
    [_ 1]))

(define (fmt-files [check : bool] [paths : fmt_svec.Vec] [status : i64])
  (:cold) : i64
  ;; Finish a rewrite an earlier fmt left interrupted before reading anything,
  ;; whichever of its files still need formatting now.
  (unless
    check
    (match (rewrite_tx_publish.recover-inputs "fmt" (& paths) fmt-report)
      [(Unchanged) unit]
      [(Recovered) unit]
      [_ (return 1)]))
  (let
    [changes : fmt_cvec.Vec (fmt_cvec.new)]
    (for [index (iterator.range 0 (fmt_svec.len (& paths)))]
      (let
        [path : String (fmt_svec.get (& paths) index "")]
        [file : FmtFile (fmt-format-file-scoped check (string.copy (& path)))]
        [file-status : i64
          (cond
            [(not file.changed) file.status]
            ;; Windows lacks the rooted file identity, attribute and guard
            ;; operations (#7560), durable namespace publication and owned
            ;; entry reopen/cleanup (#7410, #7109), and a directory reopen
            ;; (#10683) that rewrite_tx needs, so each file is still written
            ;; on its own there, without stale-input detection or rollback.
            [(cfg windows true false)
              (fmt-write-formatted-file path file.formatted)]
            [else
              (fmt_cvec.push-ref!
                (&mut changes)
                (rewrite_tx.Candidate path file.source file.formatted))
              0])]
        (set!
          status
          (if (= status 0)
            file-status
            status))))
    (let
      [published : i64 (fmt-publish (&mut changes) rewrite_tx.no-faults)]
      (if (= status 0)
        published
        status))))

(define (fmt-package
  [check : bool]
  [manifest-path : String]
  [has-manifest : bool]
  [options : (& cli_option.CliCompileOptions)])
  (:cold) : i64
  (match (package_source_core.package-source-discover-diagnostic-for
    "fmt"
    manifest-path
    has-manifest)
    [(Err failure)
      (io.print-error
        (package_source_core.package-source-render-tool-failure failure))
      1]
    [(Ok source-set)
      (match (target_cfg.compiler-target-cfg-conflict
        (load.compiler-pkg-graph-target
          (& source-set.manifest.settings)
          options)
        (& options.cfgs))
        [(None) (fmt-files check source-set.sources 0)]
        [(OpposingAlias alias target required-target)
          (io.print-error
            (load.compiler-load-render-package-diagnostic
              (load.compiler-package-target-cfg-diagnostic
                (& source-set.manifest-path)
                alias
                target
                required-target)))
          1])]))

;; Run the `fmt` command over arguments starting at `start` (the index of the
;; first argument after any subcommand name); `count` is `(arg-count)`.
(define (fmt-run-from [start : i64] [count : i64])
  (:cold) : i64
  (match (fmt-config-from start count)
    [(Ok config)
      (match config
        [(File check paths) (fmt-files check paths 0)]
        [(Package check manifest-path has-manifest options)
          (fmt-package check manifest-path has-manifest (& options))])]
    [(Err message)
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message
          (ToolUsage)
          (str_cat.str-cat message "\n")))
      1]))