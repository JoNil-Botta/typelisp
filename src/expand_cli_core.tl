;; expand_cli_core.tl - Self-hosted `expand` command: inspect the checked
;; expansion of the macro invocation at a source position (#7067).
;;
;; Main-free, so the unified `main.tl` dispatcher runs the command without a
;; duplicate `main`. The query itself lives in `compiler_expand_query.tl` and
;; is shared with the language server's `tl/expandMacro`.
(import compiler_owned_view as owned_view)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.io)
(import stdlib.string)
(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import cli_event_core as events)
(import cli_option_core as cli_option)
(import compiler_target_cfg_core as target_cfg)
(import compiler_driver_core)
(import compiler_load)
(import compiler_diagnostic as cdiag)
(import compiler_expand_query as expand)

(defstruct SelfhostExpandConfig
  (input-path String)
  (line i64)
  (col i64)
  (max-bytes i64)
  (options compiler_load.ResolvedCompilerConfig)
  (paths cli_option.CompilerInvocationPaths))

(defenum ResultSelfhostExpandConfig
  (Ok SelfhostExpandConfig)
  (Err String))

;; The decimal value of `text`, or -1 unless it is 1-9 digits.
(define (selfhost-expand-positive-int [text : String])
  (:cold) : i64
  (let
    [count : i64 (string.string-length (& text))]
    [index : i64 0]
    [value : i64 0]
    [ok : bool (and (> count 0) (<= count 9))]
    (while (and ok (< index count))
      (let
        [c : char (string.char-at (& text) index)]
        (if (and (>= c '0') (<= c '9'))
          (set! value (+ (* value 10) (- (cast c : i64) (cast '0' : i64))))
          (set! ok false)))
      (set! index (+ index 1)))
    (if (and ok (> value 0))
      value
      -1)))

;; `line:column`, both 1-based, as a two-element pair packed into one value:
;; line * 2^32 + column, or -1 when malformed.
(define (selfhost-expand-position [text : String])
  (:cold) : i64
  (let
    [count : i64 (string.string-length (& text))]
    [colon : i64 -1]
    [index : i64 0]
    (while (< index count)
      (when
        (and (= colon -1) (= (string.char-at (& text) index) ':'))
        (set! colon index))
      (set! index (+ index 1)))
    (if (< colon 0)
      -1
      (let
        [line : i64
          (selfhost-expand-positive-int (string.substring text 0 colon))]
        [col : i64
          (selfhost-expand-positive-int
            (string.substring text (+ colon 1) (- count (+ colon 1))))]
        (if (or (< line 0) (< col 0))
          -1
          (+ (* line 4294967296) col))))))

;; The option table, shared with the dispatcher's `--message-format` scan.
(define (selfhost-expand-cli-options)
  (:cold) : String
  "--at <line:column> --max-bytes <n> --stdlib-root <dir> --cfg <name> --target <target> --backend-mode <mode> --opt-level <0|1|2|s> -Os --debug|-g|--backtrace")

;; Parse the `expand` config from arguments starting at `start`. `count` is
;; `(arg-count)`.
(define (selfhost-expand-config-from [start : i64] [count : i64])
  (:cold) : ResultSelfhostExpandConfig
  (let
    [args : cli_option.CliArgs
      (cli_option.cli-args "expand" (selfhost-expand-cli-options) start count)]
    [input-path : String ""]
    [has-input : bool false]
    [position : i64 -1]
    [has-position : bool false]
    [max-bytes : i64 expand.compiler-expand-default-max-bytes]
    [has-max-bytes : bool false]
    [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(cli_option.cli-compile-option! (&mut options) (&mut args)) unit]
        [(string.eq args.name "--at")
          (cond
            [has-position
              (cli_option.cli-args-fail!
                (&mut args)
                "expand: --at was provided more than once")]
            [else
              (set!
                position
                (selfhost-expand-position (cli_option.cli-args-value (& args))))
              (set! has-position true)
              (when
                (< position 0)
                (cli_option.cli-args-fail!
                  (&mut args)
                  "expand: --at expects <line>:<column> with positive line and column numbers"))])]
        [(string.eq args.name "--max-bytes")
          (cond
            [has-max-bytes
              (cli_option.cli-args-fail!
                (&mut args)
                "expand: --max-bytes was provided more than once")]
            [else
              (set!
                max-bytes
                (selfhost-expand-positive-int
                  (cli_option.cli-args-value (& args))))
              (set! has-max-bytes true)
              (when
                (< max-bytes 0)
                (cli_option.cli-args-fail!
                  (&mut args)
                  "expand: --max-bytes expects a positive byte count"))])]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg! (&mut args) "expand: unknown flag ")]
        [has-input
          (cli_option.cli-args-fail-arg!
            (&mut args)
            "expand: unexpected argument ")]
        [else
          (set! input-path (string.copy (& args.arg)))
          (set! has-input true)]))
    (cli_option.cli-option-validate-target-cfg! (&mut args) (& options) true)
    (cond
      [args.failed (Err args.error)]
      [(not has-input) (Err "expand: expected a source file")]
      [(not has-position) (Err "expand: --at <line>:<column> is required")]
      [else
        (let
          [resolved : compiler_load.ResolvedCompilerConfig
            (compiler_load.compiler-resolve-source-config (& options))]
          (Ok
            (SelfhostExpandConfig
              input-path
              (/ position 4294967296)
              (% position 4294967296)
              max-bytes
              resolved
              options.paths)))])))

(define (selfhost-expand-span-text
  [path : String]
  [frame : expand.CompilerExpandFrame])
  (:cold) : String
  (str_cat.str-cat
    path
    ":"
    (string.int->string frame.start-line)
    ":"
    (string.int->string frame.start-col)
    "-"
    (string.int->string frame.end-line)
    ":"
    (string.int->string frame.end-col)))

(define (selfhost-expand-report-diagnostics
  [diagnostics : cdiag.CompilerDiagnosticList])
  (:cold) : unit
  (if (events.machine?)
    (compiler_driver_core.compiler-driver-emit-diagnostics! (& diagnostics))
    (let
      [count : i64 (cdiag.compiler-diagnostic-list-count diagnostics)]
      [index : i64 0]
      [sources : cdiag.CompilerDiagnosticSources
        (compiler_driver_core.compiler-driver-diagnostic-sources-new)]
      (while (< index count)
        (io.print-error
          (compiler_driver_core.compiler-driver-render-source-diagnostic-from
            (&mut sources)
            (cdiag.compiler-diagnostic-list-get diagnostics index)))
        (set! index (+ index 1))))))

;; --- machine output ----------------------------------------------------------
(define (selfhost-expand-json-position
  [out : (&mut out events.EventRecord)]
  [source : (& source cdiag.CompilerDiagnosticSource)]
  [line : i64]
  [col : i64])
  (:cold) : unit
  (cdiag.diagnostic-json-position
    out
    line
    col
    (cdiag.diagnostic-json-byte-offset source line col)))

;; The selected macro, the path that defines it, and its call-site span in
;; the inspected source (1-based, exclusive end).
(define (selfhost-expand-json-frame
  [out : (&mut out events.EventRecord)]
  [cwd : (& cwd str)]
  [roots : (& roots svec.Vec)]
  [path : (& path str)]
  [source : (& source cdiag.CompilerDiagnosticSource)]
  [frame : (& frame expand.CompilerExpandFrame)])
  (:cold) : unit
  (events.string-field out "macro" (& frame.macro-name))
  (events.nullable-string-field
    out
    "defined_in"
    (&
      (if (string.eq (& frame.module-path) "")
        ""
        (cli_option.cli-portable-path (& frame.module-path) cwd roots))))
  (events.field out "call_site")
  (events.append out "{\"path\":")
  (events.json-quote out path)
  (events.field out "start")
  (selfhost-expand-json-position out source frame.start-line frame.start-col)
  (events.field out "end")
  (selfhost-expand-json-position out source frame.end-line frame.end-col)
  (events.append out "}"))

;: The `macro-expansion` record: the query, the selected invocation, its
;: frames from the outermost invocation inward, and the checked expansion.
(define (selfhost-expand-record
  [config : (& config SelfhostExpandConfig)]
  [source : (& source cdiag.CompilerDiagnosticSource)]
  [frames : (& frames expand.CompilerExpandFrames)]
  [text : (& text str)]
  [truncated : bool])
  (:cold) : events.EventRecord
  (let
    [cwd : (& config str) (& config.paths.cwd)]
    [roots : (& config svec.Vec) (& config.options.stdlib-bindings)]
    [path : String
      (cli_option.cli-portable-path (& config.input-path) cwd roots)]
    [out : events.EventRecord (events.begin-record "macro-expansion")]
    (events.string-field (&mut out) "position_encoding" "utf-8")
    (events.field (&mut out) "query")
    (events.append (&mut out) "{\"path\":")
    (events.json-quote (&mut out) (& path))
    (events.int-field (&mut out) "line" config.line)
    (events.int-field (&mut out) "column" config.col)
    (events.append (&mut out) "}")
    (selfhost-expand-json-frame
      (&mut out)
      cwd
      roots
      (& path)
      source
      (& (expand.compiler-expand-frame-ref frames (- frames.len 1))))
    (events.field (&mut out) "frames")
    (events.append (&mut out) "[")
    (for [index (iterator.range 0 frames.len)]
      (when (> index 0) (events.append (&mut out) ","))
      (events.append (&mut out) "{\"depth\":")
      (events.append (&mut out) (string.int->string (+ index 1)))
      (selfhost-expand-json-frame
        (&mut out)
        cwd
        roots
        (& path)
        source
        (& (expand.compiler-expand-frame-ref frames index)))
      (events.append (&mut out) "}"))
    (events.append (&mut out) "]")
    (events.string-field (&mut out) "expansion" text)
    (events.field (&mut out) "truncated")
    (events.append
      (&mut out)
      (if truncated
        "true"
        "false"))
    (events.int-field (&mut out) "max_bytes" config.max-bytes)
    out))

;: The readable report: the selected invocation, its frames from the outermost
;: invocation inward, and the checked expansion.
(define (selfhost-expand-report
  [path : String]
  [frames : expand.CompilerExpandFrames]
  [text : String]
  [truncated : bool]
  [max-bytes : i64])
  (:cold) : String
  (let
    [count : i64 frames.len]
    [ends-newline? : bool
      (and
        (> (string.string-length (& text)) 0)
        (= (string.char-at (& text) (- (string.string-length (& text)) 1)) '\n'))]
    [selected : expand.CompilerExpandFrame
      (expand.compiler-expand-frame-ref (& frames) (- count 1))]
    [out : String
      (str_cat.str-cat
        "macro: "
        selected.macro-name
        "\ndefined in: "
        selected.module-path
        "\ninvoked at: "
        (selfhost-expand-span-text
          (owned_view.compiler-owned-shared-view path)
          (expand.compiler-expand-frame-ref (& frames) (- count 1)))
        "\nframes:\n")]
    [index : i64 0]
    (while (< index count)
      (let
        [frame : expand.CompilerExpandFrame
          (expand.compiler-expand-frame-ref (& frames) index)]
        (set!
          out
          (str_cat.str-cat
            out
            "  "
            (string.int->string (+ index 1))
            ". "
            frame.macro-name
            " at "
            (selfhost-expand-span-text
              (owned_view.compiler-owned-shared-view path)
              (expand.compiler-expand-frame-ref (& frames) index))
            "\n")))
      (set! index (+ index 1)))
    (str_cat.str-cat
      out
      "expansion:\n"
      text
      (if ends-newline?
        ""
        "\n")
      (if truncated
        (str_cat.str-cat
          "; truncated: the expansion is longer than "
          (string.int->string max-bytes)
          " bytes\n")
        ""))))

(define (selfhost-expand-run [config : SelfhostExpandConfig])
  (:cold) : i64
  (match (io.try-read-file (& config.input-path))
    [(ErrIoBytes error)
      (events.report-error
        (&
          (str_cat.str-cat
            "expand: cannot read '"
            config.input-path
            "': "
            (io.error-message error)
            "\n")))
      1]
    [(OkIoBytes contents)
      (let
        [text : String (byte_buf.to-string contents)]
        [source : cdiag.CompilerDiagnosticSource
          (if (events.machine?)
            (cdiag.compiler-diagnostic-source-index (string.copy (& text)))
            (cdiag.compiler-diagnostic-source-unavailable))]
        (match (expand.compiler-expand-source-at
          (owned_view.compiler-owned-shared-view config.input-path)
          text
          (owned_view.compiler-owned-shared-view config.options.stdlib-bindings)
          (target_cfg.compiler-target-cfgs-with-names
            config.options.values.target
            (owned_view.compiler-owned-shared-view config.options.values.cfgs))
          config.line
          config.col
          config.max-bytes)
          [(Expanded frames expansion truncated diagnostics)
            (if (events.machine?)
              (when
                (events.enabled?)
                (events.finish-record!
                  (selfhost-expand-record
                    (& config)
                    (& source)
                    (& frames)
                    (& expansion)
                    truncated)))
              (io.print-format
                "{}"
                (selfhost-expand-report
                  (owned_view.compiler-owned-shared-view config.input-path)
                  frames
                  expansion
                  truncated
                  config.max-bytes)))
            (if (> (cdiag.compiler-diagnostic-list-count diagnostics) 0)
              (begin
                (selfhost-expand-report-diagnostics diagnostics)
                1)
              0)]
          [(NotFound diagnostics)
            (selfhost-expand-report-diagnostics diagnostics)
            (events.report-error
              (&
                (str_cat.str-cat
                  "expand: no macro invocation at "
                  config.input-path
                  ":"
                  (string.int->string config.line)
                  ":"
                  (string.int->string config.col)
                  "\n")))
            1]
          [(Failed diagnostics)
            (selfhost-expand-report-diagnostics diagnostics)
            1]))]))

(define (selfhost-expand-run-from [start : i64] [count : i64])
  (:cold) : i64
  (match (selfhost-expand-config-from start count)
    [(Ok config)
      (compiler_load.compiler-command-session-finish
        (compiler_load.compiler-command-session-enter (& config.paths))
        (selfhost-expand-run config))]
    [(Err message)
      (events.report-error (& (str_cat.str-cat message "\n")))
      1]))