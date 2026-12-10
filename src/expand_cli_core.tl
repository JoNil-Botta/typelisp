;; expand_cli_core.tl - Self-hosted `expand` command: inspect the checked
;; expansion of the macro invocation at a source position (#7067).
;;
;; Main-free, so the unified `main.tl` dispatcher runs the command without a
;; duplicate `main`. The query itself lives in `compiler_expand_query.tl` and
;; is shared with the language server's `tl/expandMacro`.
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.io)
(import stdlib.string)
(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.text_buf)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import cli_event_core as events)
(import cli_option_core as cli_option)
(import compiler_target_cfg_core as target_cfg)
(import compiler_driver_core)
(import compiler_load)
(import compiler_diagnostic as cdiag)
(import compiler_expand_query as expand)
(import compiler_check_core)
(import compiler_typecheck_core as tc)
(import package_source_core)
(import build_run_core)
(import package_dep_core)
(import sym_i64_env)

;; `line` and `col` are -1 without `--at`. `manifest-path` is "" for a source
;; file; with it, `input-path` is "" for the package entry. `options` resolves
;; `compile` for a source file.
(defstruct SelfhostExpandConfig
  (input-path String)
  (line i64)
  (col i64)
  (max-bytes i64)
  (max-depth i64)
  (declarations? bool)
  (types? bool)
  (manifest-path String)
  (compile cli_option.CliCompileOptions)
  (options compiler_load.ResolvedCompilerConfig)
  (paths cli_option.CompilerInvocationPaths))

(defenum ResultSelfhostExpandConfig
  (:must-use)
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
  "--at <line:column> --max-bytes <n> --max-depth <n> --generated-declarations --types --manifest-path <file> --dependency-macros-from-source --stdlib-root <dir> --cfg <name> --target <target> --backend-mode <mode> --opt-level <0|1|2|s> -Os --debug|-g|--backtrace")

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
    [max-depth : i64 expand.compiler-expand-default-max-depth]
    [has-max-depth : bool false]
    [declarations? : bool false]
    [types? : bool false]
    [manifest-path : String ""]
    [has-manifest : bool false]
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
        [(string.eq args.name "--max-depth")
          (cond
            [has-max-depth
              (cli_option.cli-args-fail!
                (&mut args)
                "expand: --max-depth was provided more than once")]
            [else
              (set!
                max-depth
                (selfhost-expand-positive-int
                  (cli_option.cli-args-value (& args))))
              (set! has-max-depth true)
              (when
                (< max-depth 0)
                (cli_option.cli-args-fail!
                  (&mut args)
                  "expand: --max-depth expects a positive nesting depth"))])]
        [(string.eq args.name "--generated-declarations")
          (set! declarations? true)]
        [(string.eq args.name "--manifest-path")
          (if has-manifest
            (cli_option.cli-args-fail!
              (&mut args)
              "expand: --manifest-path was provided more than once")
            (begin
              (set! manifest-path (cli_option.cli-args-value (& args)))
              (set! has-manifest true)))]
        [(string.eq args.name "--types")
          (set! declarations? true)
          (set! types? true)]
        ;; The package's dependencies are loaded from source, as the
        ;; dependency TLCI verification does, so their macros run in source
        ;; CTFE instead of their native TLCI images.
        [(string.eq args.name "--dependency-macros-from-source")
          (set! options.paths.force-dependency-source true)]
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
      [(and (not has-input) (not has-manifest))
        (Err "expand: expected a source file or --manifest-path")]
      [(and options.paths.force-dependency-source (not has-manifest))
        (Err "expand: --dependency-macros-from-source requires --manifest-path")]
      [else
        (let
          [resolved : compiler_load.ResolvedCompilerConfig
            (compiler_load.compiler-resolve-source-config (& options))]
          [paths : cli_option.CompilerInvocationPaths
            (cli_option.clone-compiler-invocation-paths (& options.paths))]
          (Ok
            (SelfhostExpandConfig
              input-path
              (if has-position
                (/ position 4294967296)
                -1)
              (if has-position
                (% position 4294967296)
                -1)
              max-bytes
              max-depth
              declarations?
              types?
              manifest-path
              options
              resolved
              paths)))])))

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

;; `path` relative to the invocation directory or the import root that holds
;; it, with `/` separators, so reports do not depend on how inputs are spelled.
(define (selfhost-expand-portable
  [config : (& config SelfhostExpandConfig)]
  [path : (& path str)])
  (:cold) : String
  (cli_option.cli-portable-path
    path
    (& config.paths.cwd)
    (& config.options.stdlib-bindings)))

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

;; A span of the inspected source (1-based, exclusive end).
(define (selfhost-expand-json-span
  [out : (&mut out events.EventRecord)]
  [path : (& path str)]
  [source : (& source cdiag.CompilerDiagnosticSource)]
  [start-line : i64]
  [start-col : i64]
  [end-line : i64]
  [end-col : i64])
  (:cold) : unit
  (events.append out "{\"path\":")
  (events.json-quote out path)
  (events.field out "start")
  (selfhost-expand-json-position out source start-line start-col)
  (events.field out "end")
  (selfhost-expand-json-position out source end-line end-col)
  (events.append out "}"))

;; An invocation: its macro, the path that defines it, its call-site span,
;; and the route that ran its transformer. A call site outside the inspected
;; source carries no byte offsets.
(define (selfhost-expand-json-frame
  [out : (&mut out events.EventRecord)]
  [config : (& config SelfhostExpandConfig)]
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
        (selfhost-expand-portable config (& frame.module-path)))))
  (events.field out "call_site")
  (let
    [elsewhere : cdiag.CompilerDiagnosticSource
      (cdiag.compiler-diagnostic-source-unavailable)]
    (selfhost-expand-json-span
      out
      (& (selfhost-expand-portable config (& frame.call-path)))
      (if (string.eq (& frame.call-path) (& config.input-path))
        source
        (& elsewhere))
      frame.start-line
      frame.start-col
      frame.end-line
      frame.end-col))
  (events.string-field out "route" (& frame.route)))

;; `frames` as an array under `key`, each with its depth.
(define (selfhost-expand-json-frames
  [out : (&mut out events.EventRecord)]
  [config : (& config SelfhostExpandConfig)]
  [source : (& source cdiag.CompilerDiagnosticSource)]
  [key : (& key str)]
  [frames : (& frames expand.CompilerExpandFrames)]
  [start : i64]
  [end : i64])
  (:cold) : unit
  (events.field out key)
  (events.append out "[")
  (for [index (iterator.range start end)]
    (let
      [frame : expand.CompilerExpandFrame
        (expand.compiler-expand-frame-ref frames index)]
      (when (> index start) (events.append out ","))
      (events.append out "{\"depth\":")
      (events.append out (string.int->string frame.depth))
      (selfhost-expand-json-frame out config source (& frame))
      (events.append out "}")))
  (events.append out "]"))

(define (selfhost-expand-json-bool
  [out : (&mut out events.EventRecord)]
  [key : (& key str)]
  [value : bool])
  (:cold) : unit
  (events.field out key)
  (events.append
    out
    (if value
      "true"
      "false")))

;; A record of `kind` opened with the query: the inspected path and the
;; position (null without `--at`).
(define (selfhost-expand-json-begin
  [kind : (& kind str)]
  [config : (& config SelfhostExpandConfig)]
  [path : (& path str)])
  (:cold) : events.EventRecord
  (let
    [out : events.EventRecord (events.begin-record kind)]
    (events.string-field (&mut out) "position_encoding" "utf-8")
    (events.field (&mut out) "query")
    (events.append (&mut out) "{\"path\":")
    (events.json-quote (&mut out) path)
    (events.field (&mut out) "line")
    (events.append
      (&mut out)
      (if (< config.line 0)
        "null"
        (string.int->string config.line)))
    (events.field (&mut out) "column")
    (events.append
      (&mut out)
      (if (< config.line 0)
        "null"
        (string.int->string config.col)))
    (events.append (&mut out) "}")
    out))

;; One provenance segment of the expansion text.
(define (selfhost-expand-json-segment
  [out : (&mut out events.EventRecord)]
  [start : i64]
  [end : i64]
  [origin : (& origin str)])
  (:cold) : unit
  (events.append out "{\"start\":")
  (events.append out (string.int->string start))
  (events.int-field out "end" end)
  (events.string-field out "origin" origin))

;; The expansion text cut into consecutive byte ranges, each written at the
;; call site (with that syntax's source span) or generated by the macro.
(define (selfhost-expand-json-segments
  [out : (&mut out events.EventRecord)]
  [path : (& path str)]
  [source : (& source cdiag.CompilerDiagnosticSource)]
  [segments : (& segments expand.CompilerExpandSegments)]
  [length : i64])
  (:cold) : unit
  (let
    [position : i64 0]
    [first? : bool true]
    (events.field out "segments")
    (events.append out "[")
    (for [index (iterator.range 0 (+ segments.len 1))]
      (let
        [start : i64
          (if (< index segments.len)
            (expand.compiler-expand-segment-word segments index 0)
            length)]
        (when
          (> start position)
          (unless first? (events.append out ","))
          (set! first? false)
          (selfhost-expand-json-segment out position start "generated")
          (events.append out ",\"source\":null}"))
        (when
          (< index segments.len)
          (unless first? (events.append out ","))
          (set! first? false)
          (set! position (expand.compiler-expand-segment-word segments index 1))
          (selfhost-expand-json-segment out start position "call-site")
          (events.field out "source")
          (selfhost-expand-json-span
            out
            path
            source
            (expand.compiler-expand-segment-word segments index 2)
            (expand.compiler-expand-segment-word segments index 3)
            (expand.compiler-expand-segment-word segments index 4)
            (expand.compiler-expand-segment-word segments index 5))
          (events.append out "}"))))
    (events.append out "]")))

;: The `macro-expansion` record: the query, the selected invocation, its
;: frames from the outermost invocation inward, the checked expansion with its
;: provenance segments, the names the macro introduced, and the bounds.
(define (selfhost-expand-record
  [config : (& config SelfhostExpandConfig)]
  [source : (& source cdiag.CompilerDiagnosticSource)]
  [selection : (& selection expand.CompilerExpandSelection)])
  (:cold) : events.EventRecord
  (let
    [path : String (selfhost-expand-portable config (& config.input-path))]
    [out : events.EventRecord
      (selfhost-expand-json-begin "macro-expansion" config (& path))]
    [frames : (& selection expand.CompilerExpandFrames) (& selection.frames)]
    (selfhost-expand-json-frame
      (&mut out)
      config
      source
      (& (expand.compiler-expand-frame-ref frames (- frames.len 1))))
    (selfhost-expand-json-frames
      (&mut out)
      config
      source
      "frames"
      frames
      0
      frames.len)
    (events.string-field (&mut out) "expansion" (& selection.text))
    (selfhost-expand-json-segments
      (&mut out)
      (& path)
      source
      (& selection.segments)
      (string.string-length (& selection.text)))
    (events.field (&mut out) "generated_names")
    (events.append (&mut out) "[")
    (for [index (iterator.range 0 (svec.len (& selection.generated-names)))]
      (when (> index 0) (events.append (&mut out) ","))
      (events.append (&mut out) "{\"name\":")
      (events.json-quote
        (&mut out)
        (& (svec.get (& selection.generated-names) index "")))
      (events.string-field
        (&mut out)
        "kind"
        (& (svec.get (& selection.generated-kinds) index "")))
      (events.append (&mut out) "}"))
    (events.append (&mut out) "]")
    (selfhost-expand-json-bool (&mut out) "truncated" selection.truncated)
    (events.int-field (&mut out) "max_bytes" config.max-bytes)
    (selfhost-expand-json-bool
      (&mut out)
      "depth_truncated"
      selection.depth-truncated)
    (events.int-field (&mut out) "max_depth" config.max-depth)
    out))

;: The `macro-invocations` record: every invocation of the source in walk
;: order, outer before inner, within the depth and count bounds.
(define (selfhost-expand-invocations-record
  [config : (& config SelfhostExpandConfig)]
  [source : (& source cdiag.CompilerDiagnosticSource)]
  [frames : (& frames expand.CompilerExpandFrames)]
  [truncated : bool])
  (:cold) : events.EventRecord
  (let
    [path : String (selfhost-expand-portable config (& config.input-path))]
    [out : events.EventRecord
      (selfhost-expand-json-begin "macro-invocations" config (& path))]
    (selfhost-expand-json-frames
      (&mut out)
      config
      source
      "invocations"
      frames
      0
      frames.len)
    (selfhost-expand-json-bool (&mut out) "truncated" truncated)
    (events.int-field (&mut out) "max_depth" config.max-depth)
    (events.int-field (&mut out) "limit" expand.compiler-expand-list-limit)
    out))

;; The row after the invocation chain of the declaration that starts at row
;; `start` of `frames`: the next depth-1 row, or the end.
(define (selfhost-expand-chain-end
  [frames : (& frames expand.CompilerExpandFrames)]
  [start : i64])
  (:cold) : i64
  (let
    [end : i64 (+ start 1)]
    [more : bool true]
    (while (and more (< end frames.len))
      (let
        [frame : expand.CompilerExpandFrame
          (expand.compiler-expand-frame-ref frames end)]
        (if (> frame.depth 1)
          (set! end (+ end 1))
          (set! more false))))
    end))

;: The `macro-declarations` record: the declarations the source's invocations
;: generated, each with its kind, name and invocation.
(define (selfhost-expand-declarations-record
  [config : (& config SelfhostExpandConfig)]
  [source : (& source cdiag.CompilerDiagnosticSource)]
  [decls : (& decls expand.CompilerExpandDecls)])
  (:cold) : events.EventRecord
  (let
    [path : String (selfhost-expand-portable config (& config.input-path))]
    [out : events.EventRecord
      (selfhost-expand-json-begin "macro-declarations" config (& path))]
    [row : i64 0]
    (events.field (&mut out) "declarations")
    (events.append (&mut out) "[")
    (for [index (iterator.range 0 (svec.len (& decls.kinds)))]
      (let
        [end : i64 (selfhost-expand-chain-end (& decls.frames) row)]
        (when (> index 0) (events.append (&mut out) ","))
        (events.append (&mut out) "{\"kind\":")
        (events.json-quote (&mut out) (& (svec.get (& decls.kinds) index "")))
        (events.nullable-string-field
          (&mut out)
          "name"
          (& (svec.get (& decls.names) index "")))
        (when
          config.types?
          (events.nullable-string-field
            (&mut out)
            "type"
            (& (svec.get (& decls.types) index ""))))
        (selfhost-expand-json-frame
          (&mut out)
          config
          source
          (& (expand.compiler-expand-frame-ref (& decls.frames) row)))
        (selfhost-expand-json-frames
          (&mut out)
          config
          source
          "frames"
          (& decls.frames)
          row
          end)
        (events.append (&mut out) "}")
        (set! row end)))
    (events.append (&mut out) "]")
    (selfhost-expand-json-bool (&mut out) "truncated" decls.truncated)
    (events.int-field (&mut out) "max_depth" config.max-depth)
    (events.int-field (&mut out) "limit" expand.compiler-expand-list-limit)
    out))

;; `buf` followed by `path:start-line:start-col-end-line:end-col` of `frame`.
(define (selfhost-expand-frame-span
  [buf : text_buf.TextBuf]
  [config : (& config SelfhostExpandConfig)]
  [frame : (& frame expand.CompilerExpandFrame)])
  (:cold) : text_buf.TextBuf
  (text_buf.append-int
    (text_buf.append
      (text_buf.append-int
        (text_buf.append
          (text_buf.append-int
            (text_buf.append
              (text_buf.append-int
                (text_buf.append
                  (text_buf.append
                    buf
                    (selfhost-expand-portable config (& frame.call-path)))
                  ":")
                frame.start-line)
              ":")
            frame.start-col)
          "-")
        frame.end-line)
      ":")
    frame.end-col))

;; `buf` followed by `macro at span (route)` and a newline.
(define (selfhost-expand-frame-line
  [buf : text_buf.TextBuf]
  [config : (& config SelfhostExpandConfig)]
  [frame : (& frame expand.CompilerExpandFrame)])
  (:cold) : text_buf.TextBuf
  (let
    [out : text_buf.TextBuf
      (selfhost-expand-frame-span
        (text_buf.append
          (text_buf.append buf (string.copy (& frame.macro-name)))
          " at ")
        config
        frame)]
    (text_buf.append! out " (")
    (text_buf.append! out (string.copy (& frame.route)))
    (text_buf.append! out ")\n")
    out))

;: The readable report: the selected invocation, its frames from the outermost
;: invocation inward, the names the macro introduced, and the checked
;: expansion.
(define (selfhost-expand-report
  [config : (& config SelfhostExpandConfig)]
  [selection : (& selection expand.CompilerExpandSelection)])
  (:cold) : String
  (let
    [frames : (& selection expand.CompilerExpandFrames) (& selection.frames)]
    [text : (& selection str) (& selection.text)]
    [length : i64 (string.string-length text)]
    [selected : expand.CompilerExpandFrame
      (expand.compiler-expand-frame-ref frames (- frames.len 1))]
    [out : text_buf.TextBuf (text_buf.empty)]
    [names : i64 (svec.len (& selection.generated-names))]
    (text_buf.append! out "macro: ")
    (text_buf.append! out (string.copy (& selected.macro-name)))
    (text_buf.append! out "\ndefined in: ")
    (text_buf.append!
      out
      (selfhost-expand-portable config (& selected.module-path)))
    (text_buf.append! out "\ninvoked at: ")
    (set! out (selfhost-expand-frame-span out config (& selected)))
    (text_buf.append! out "\nroute: ")
    (text_buf.append! out (string.copy (& selected.route)))
    (text_buf.append! out "\nframes:\n")
    (for [index (iterator.range 0 frames.len)]
      (let
        [frame : expand.CompilerExpandFrame
          (expand.compiler-expand-frame-ref frames index)]
        (text_buf.append! out "  ")
        (text_buf.append-int! out frame.depth)
        (text_buf.append! out ". ")
        (set! out (selfhost-expand-frame-line out config (& frame)))))
    (when
      (> names 0)
      (text_buf.append! out "generated names:\n")
      (for [index (iterator.range 0 names)]
        (text_buf.append! out "  ")
        (text_buf.append! out (svec.get (& selection.generated-names) index ""))
        (text_buf.append! out " (")
        (text_buf.append! out (svec.get (& selection.generated-kinds) index ""))
        (text_buf.append! out ")\n")))
    (text_buf.append! out "expansion:\n")
    (text_buf.append! out (string.copy text))
    (unless
      (and (> length 0) (= (string.char-at text (- length 1)) '\n'))
      (text_buf.append! out "\n"))
    (when
      selection.truncated
      (text_buf.append! out "; truncated: the expansion is longer than ")
      (text_buf.append-int! out config.max-bytes)
      (text_buf.append! out " bytes\n"))
    (when
      selection.depth-truncated
      (text_buf.append! out "; truncated: forms nested deeper than ")
      (text_buf.append-int! out config.max-depth)
      (text_buf.append! out " levels are shown as ...\n"))
    (text_buf.render out)))

;; Every invocation, indented by depth.
(define (selfhost-expand-invocations-report
  [config : (& config SelfhostExpandConfig)]
  [frames : (& frames expand.CompilerExpandFrames)]
  [truncated : bool])
  (:cold) : String
  (let
    [out : text_buf.TextBuf
      (text_buf.append
        (text_buf.empty)
        (if (= frames.len 0)
          "invocations: none\n"
          "invocations:\n"))]
    (for [index (iterator.range 0 frames.len)]
      (let
        [frame : expand.CompilerExpandFrame
          (expand.compiler-expand-frame-ref frames index)]
        (for [_ (iterator.range 0 frame.depth)]
          (text_buf.append! out "  "))
        (set! out (selfhost-expand-frame-line out config (& frame)))))
    (when
      truncated
      (text_buf.append! out "; truncated: more than ")
      (text_buf.append-int! out expand.compiler-expand-list-limit)
      (text_buf.append! out " invocations, or invocations nested deeper than ")
      (text_buf.append-int! out config.max-depth)
      (text_buf.append! out " levels\n"))
    (text_buf.render out)))

;; The generated declarations, each with its invocation and the invocations
;; nested inside it.
(define (selfhost-expand-declarations-report
  [config : (& config SelfhostExpandConfig)]
  [decls : (& decls expand.CompilerExpandDecls)])
  (:cold) : String
  (let
    [count : i64 (svec.len (& decls.kinds))]
    [out : text_buf.TextBuf
      (text_buf.append
        (text_buf.empty)
        (if (= count 0)
          "generated declarations: none\n"
          "generated declarations:\n"))]
    [row : i64 0]
    (for [index (iterator.range 0 count)]
      (let
        [end : i64 (selfhost-expand-chain-end (& decls.frames) row)]
        [name : String (svec.get (& decls.names) index "")]
        (text_buf.append! out "  ")
        (text_buf.append! out (svec.get (& decls.kinds) index ""))
        (unless (string.eq (& name) "") (text_buf.append! out " "))
        (text_buf.append! out name)
        (text_buf.append! out " from ")
        (set!
          out
          (selfhost-expand-frame-line
            out
            config
            (& (expand.compiler-expand-frame-ref (& decls.frames) row))))
        (when
          config.types?
          (text_buf.append! out "    type: ")
          (text_buf.append! out (svec.get (& decls.types) index ""))
          (text_buf.append! out "\n"))
        (for [nested (iterator.range (+ row 1) end)]
          (let
            [frame : expand.CompilerExpandFrame
              (expand.compiler-expand-frame-ref (& decls.frames) nested)]
            (text_buf.append! out "    ")
            (text_buf.append-int! out frame.depth)
            (text_buf.append! out ". ")
            (set! out (selfhost-expand-frame-line out config (& frame)))))
        (set! row end)))
    (when
      decls.truncated
      (text_buf.append! out "; truncated: more than ")
      (text_buf.append-int! out expand.compiler-expand-list-limit)
      (text_buf.append! out " declarations, or invocations nested deeper than ")
      (text_buf.append-int! out config.max-depth)
      (text_buf.append! out " levels\n"))
    (text_buf.render out)))

;; Report `answer` on stdout, as records in machine mode.
(define (selfhost-expand-answer!
  [config : (& config SelfhostExpandConfig)]
  [source : (& source cdiag.CompilerDiagnosticSource)]
  [answer : (& answer expand.CompilerExpandReport)])
  (:cold) : unit
  (let
    [machine? : bool (events.machine?)]
    (match answer
      [(Selection selection _)
        (if machine?
          (when
            (events.enabled?)
            (events.finish-record!
              (selfhost-expand-record config source selection)))
          (io.print-format "{}" (selfhost-expand-report config selection)))]
      [(Invocations frames truncated _)
        (if machine?
          (when
            (events.enabled?)
            (events.finish-record!
              (selfhost-expand-invocations-record
                config
                source
                frames
                truncated)))
          (io.print-format
            "{}"
            (selfhost-expand-invocations-report config frames truncated)))]
      [(Declarations decls _)
        (if machine?
          (when
            (events.enabled?)
            (events.finish-record!
              (selfhost-expand-declarations-record config source decls)))
          (io.print-format
            "{}"
            (selfhost-expand-declarations-report config decls)))]
      [_ unit])))

(define (selfhost-expand-request [config : (& config SelfhostExpandConfig)])
  (:cold) : expand.CompilerExpandRequest
  (expand.CompilerExpandRequest
    (cond
      [config.declarations? expand.GeneratedDeclarations]
      [(< config.line 0) expand.ListAll]
      [else expand.SelectAt])
    config.line
    config.col
    config.max-bytes
    config.max-depth
    true
    config.types?))

;; Report `answer` for the inspected source `text`; the exit status.
(define (selfhost-expand-conclude
  [config : (& config SelfhostExpandConfig)]
  [text : String]
  [answer : expand.CompilerExpandReport])
  (:cold) : i64
  (let
    [source : cdiag.CompilerDiagnosticSource
      (if (events.machine?)
        (cdiag.compiler-diagnostic-source-index text)
        (cdiag.compiler-diagnostic-source-unavailable))]
    (selfhost-expand-answer! config (& source) (& answer))
    (match answer
      [(or (Selection _ diagnostics) (Invocations _ _ diagnostics)
           (Declarations _ diagnostics))
        (if (> (cdiag.compiler-diagnostic-list-count diagnostics) 0)
          (begin
            (selfhost-expand-report-diagnostics diagnostics)
            1)
          0)]
      [(NoInvocation diagnostics)
        (selfhost-expand-report-diagnostics diagnostics)
        (events.report-error
          (&
            (str_cat.str-cat
              "expand: no macro invocation at "
              (selfhost-expand-portable config (& config.input-path))
              ":"
              (string.int->string config.line)
              ":"
              (string.int->string config.col)
              "\n")))
        1]
      [(QueryFailed diagnostics)
        (selfhost-expand-report-diagnostics diagnostics)
        1])))

(define (selfhost-expand-report-unreadable
  [config : (& config SelfhostExpandConfig)]
  [error : io.IoError])
  (:cold) : unit
  (events.report-error
    (&
      (str_cat.str-cat
        "expand: cannot read '"
        (selfhost-expand-portable config (& config.input-path))
        "': "
        (io.error-message error)
        "\n"))))

;; The text of the inspected source, or "" after reporting why it is unreadable.
(define (selfhost-expand-read [config : (& config SelfhostExpandConfig)])
  (:cold) : String
  (match (io.try-read-file (& config.input-path))
    [(ErrIoBytes error)
      (selfhost-expand-report-unreadable config error)
      ""]
    [(OkIoBytes contents) (byte_buf.to-string contents)]))

(define (selfhost-expand-run [config : SelfhostExpandConfig])
  (:cold) : i64
  (if (string.eq (& config.manifest-path) "")
    (match (io.try-read-file (& config.input-path))
      [(ErrIoBytes error)
        (selfhost-expand-report-unreadable (& config) error)
        1]
      [(OkIoBytes contents)
        (let
          [text : String (byte_buf.to-string contents)]
          [answer : expand.CompilerExpandReport
            (expand.compiler-expand-source-query
              (string.copy (& config.input-path))
              (string.copy (& text))
              (svec.clone-vec (& config.options.stdlib-bindings))
              (target_cfg.compiler-target-cfgs-with-names
                (target_cfg.clone-compiler-target-cfg
                  (& config.options.values.target))
                (svec.clone-vec (& config.options.values.cfgs)))
              (selfhost-expand-request (& config)))]
          (selfhost-expand-conclude (& config) text answer))])
    (match (package_source_core.package-source-resolve-manifest
      "expand"
      (string.copy (& config.manifest-path))
      true)
      [(Err failure)
        (build_run_core.source-tool-report-package-source-failure failure false)
        1]
      [(Ok source-set)
        (compiler_load.compiler-command-session-finish
          (compiler_load.compiler-command-session-enter-with-manifests
            (& config.compile.paths)
            (compiler_load.compiler-package-acquire-local-manifests
              (& source-set.manifest-path)
              (& source-set.manifest)))
          (selfhost-expand-package config source-set))])))

;; Check the package as `typelisp check` does, its dependencies built and
;; their interfaces open, and inspect the given source of it or its entry.
(define (selfhost-expand-package
  [config : SelfhostExpandConfig]
  [source-set : package_source_core.PackageSourceSet])
  (:cold) : i64
  (let
    [manifest : compiler_load.CompilerPkgManifest source-set.manifest]
    ;; Both the manifest directory and the inspected source are absolute, so
    ;; they name one file however the two are spelled.
    [manifest-dir : String
      (cli_option.compiler-invocation-path
        (& source-set.manifest-dir)
        (& config.paths.cwd))]
    [entry-path : String
      (compiler_load.compiler-load-normalize-path
        (&
          (compiler_load.compiler-load-join-root-path
            (string.copy (& manifest-dir))
            (string.copy (& manifest.entry)))))]
    [options : compiler_load.ResolvedCompilerConfig
      (compiler_load.compiler-pkg-resolve-root-config
        (& manifest.settings)
        (& manifest-dir)
        (& config.compile))]
    [deps : compiler_load.CompilerPkgDeps
      (build_run_core.source-tool-package-deps-view
        (& manifest.deps)
        (package_dep_core.PackageDepContext.NormalContext)
        (target_cfg.clone-compiler-target-cfg (& options.values.target)))]
    (unless
      (build_run_core.source-tool-validate-package-target-cfg
        (& source-set.manifest-path)
        (& options.values))
      (return 1))
    (match (build_run_core.source-tool-build-package-deps-only!
      (& source-set.manifest-path)
      (target_cfg.clone-compiler-target-cfg (& options.values.target))
      (package_dep_core.PackageDepContext.NormalContext)
      (& config.compile)
      (& manifest))
      [(Ok) unit]
      [(Err failure)
        (match failure
          [(ManifestFailure manifest)
            (build_run_core.source-tool-report-worker-manifest-failure manifest)]
          [(or (Reported message) (InvocationFailure message))
            (events.report-error message)])
        (return 1)])
    (compiler_driver_core.compiler-driver-reset-file-state!)
    (let
      [cfgs : sym_i64_env.SymI64Env
        (compiler_load.compiler-pkg-graph-cfgs
          (target_cfg.clone-compiler-target-cfg (& options.values.target))
          (& options.values.cfgs)
          options.values.debug)]
      [graph-cfgs : sym_i64_env.SymI64Env
        (compiler_load.compiler-pkg-graph-cfgs
          (target_cfg.clone-compiler-target-cfg (& options.values.target))
          (& config.compile.cfgs)
          config.compile.debug)]
      [target : target_cfg.CompilerTargetCfg
        (target_cfg.clone-compiler-target-cfg (& options.values.target))]
      [bindings : svec.Vec (svec.clone-vec (& options.stdlib-bindings))]
      [profile options.values.profile]
      [inspected : SelfhostExpandConfig
        (SelfhostExpandConfig
          (if (string.eq (& config.input-path) "")
            (string.copy (& entry-path))
            (cli_option.compiler-invocation-path
              (& config.input-path)
              (& config.paths.cwd)))
          config.line
          config.col
          config.max-bytes
          config.max-depth
          config.declarations?
          config.types?
          (string.copy (& config.manifest-path))
          (cli_option.clone-cli-compile-options (& config.compile))
          options
          (cli_option.clone-compiler-invocation-paths (& config.paths)))]
      (compiler_load.compiler-load-session-set-package-profile!
        (compiler_load.compiler-load-serial-test-session-state)
        profile)
      (compiler_check_core.compiler-check-package-begin!
        (tc.tc-serial-job-state))
      (match (compiler_check_core.compiler-check-package-open-tli-and-deps!
        (& entry-path)
        target
        (& bindings)
        (& manifest-dir)
        (& deps)
        cfgs
        graph-cfgs
        (& config.compile.stdlib-roots))
        [(Err diag)
          (compiler_check_core.compiler-check-package-finish-tli-and-deps!)
          (build_run_core.source-tool-report-package-diagnostic (deref diag))
          1]
        [(Ok)
          (let
            [answer : expand.CompilerExpandReport
              (expand.compiler-expand-package-query
                (string.copy (& inspected.input-path))
                (& entry-path)
                (svec.clone-vec (& bindings))
                (& manifest-dir)
                (& deps)
                (match manifest.kind
                  [(CompilerPkgKindBin) true]
                  [(CompilerPkgKindLib) false])
                cfgs
                (selfhost-expand-request (& inspected)))]
            (compiler_check_core.compiler-check-package-finish-tli-and-deps!)
            (selfhost-expand-conclude
              (& inspected)
              (selfhost-expand-read (& inspected))
              answer))]))))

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