;; repl_cli_core.tl - Selfhost REPL session command logic.
;;
;; Shared by the unified `main.tl` dispatcher and `cli_core_tests.tl`.
;;
;; Owns the REPL line loop and the dot-commands. It reads lines with
;; `read-stdin-line` until `.exit` or end of input, printing a flushed `tl> `
;; prompt (or a `... ` continuation marker while a multiline form is pending)
;; before each read so the prompt is visible in an interactive session, and
;; dispatches the dot commands:
;;
;;   - `.exit`            ends the session.
;;   - `.help`            prints the command help to stdout.
;;   - `.type <expr>`     prints the inferred type without running code.
;;   - `.load <file>`     loads declarations into the current session.
;;   - blank line         is skipped at the top level, and cancels a pending
;;                        multiline form (discarding the buffered input).
;;   - any other `.cmd`   reports an unknown command (to stderr).
;;   - declarations       are checked and persisted for later inputs.
;;   - expressions         are checked, compiled as scratch source, and run.
;;
;; Multiline input is accumulated until its delimiters are complete; while a form
;; is pending the prompt shows a `... ` continuation marker and a blank line
;; abandons it. Parse, macro expansion, and type errors report diagnostics, discard only the
;; failing input, and return to the prompt with previously accepted declarations
;; intact.
(import stdlib.arena)
(cfg compile-profile (import stdlib.profile))
(cfg compile-profile (import compiler_profile_state as profile_state))
(import stdlib.clone as clone_gen)
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.fs)
(import stdlib.process)
(import compiler_typecheck_api)
(import compiler_ast_types as ast)
(import compiler_diagnostic as cdiag)
(import compiler_driver_core as driver)
(import compiler_intern as ci)
(import compiler_load)
(import cli_option_core as cli_option)
(import compiler_check_core)
(import compiler_parse_core as parser)
(import compiler_typecheck_core as tc)
(import build_run_core)
(import stdlib.string)
(import source_text_core as source_text)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import sym_i64_env)

;; Command recognizers carry neither a failure nor a session transition.
(defenum ReplTypeCommand
  (No)
  (Expr String))

(defenum ReplLoadCommand
  (No)
  (Path String))

(defenum ReplLineResult
  (:must-use)
  (Accepted String)
  (Pending String)
  (Idle)
  (Exit))

(clone_gen.gen-clone ReplLineResult)

(defenum ResultReplString
  (:must-use)
  (Ok String)
  (Err String))

(defenum ResultReplDeclList
  (:must-use)
  (Ok ast.AstDeclList ast.AstDeclPathList)
  (Err (Box cdiag.CompilerDiagnostic)))

(define (repl-banner)
  (:cold) : String
  "TypeLisp REPL. Type .help for commands.\n")

(define (repl-help-text)
  (:cold) : String
  "TypeLisp REPL commands:\n  .help         Show this help\n  .type <expr>  Print the inferred type without running code\n  .load <file>  Load declarations from a source file\n  .exit         Exit the REPL\n")

(define (repl-stdout-write [text : String])
  (:cold) : unit
  (io.stdout-write (byte_buf.str-as-bytes (& text))))

(define (repl-stdout-write-line [text : String])
  (:cold) : unit
  (io.stdout-write-line (byte_buf.str-as-bytes (& text))))

(define (repl-stderr-write [text : String])
  (:cold) : unit
  (io.stderr-write (byte_buf.str-as-bytes (& text))))

(define (repl-stderr-write-line [text : String])
  (:cold) : unit
  (io.stderr-write-line (byte_buf.str-as-bytes (& text))))

(define (repl-path-join [left : (& left str)] [right : String])
  (:cold) : String
  (fs.path-join left (& right)))

(define (repl-try-remove-file-if-exists [path : String])
  (:cold) : io.ResultIoUnit
  (fs.try-remove-file-if-exists (& path)))

(define (repl-try-remove-dir-if-exists [path : String])
  (:cold) : io.ResultIoUnit
  (fs.try-remove-dir-if-exists (& path)))

;; Print the prompt and flush stdout so it is visible before the blocking read.
;; A pending multiline form shows a `... ` continuation marker (aligned to the
;; 4-column `tl> ` prompt) so it is clear the previous input was not yet complete.
(define (repl-prompt [continuation? : bool])
  (:cold) : unit
  (repl-stdout-write
    (if continuation?
      "... "
      "tl> "))
  (io.stdout-flush))

;; `line` begins with `.` (a dot command). Empty lines are handled safely.
(define (repl-dot-command? [line : (& line str)])
  (:cold) : bool
  (if (> (string.string-length line) 0)
    (= (string.string-ref line 0) '.')
    false))

(define (repl-trim-left-from [text : (& text str)] [start : i64])
  (:cold) : String
  (let
    [i : i64 start]
    [len : i64 (string.string-length text)]
    (while (and
      (< i len)
      (source_text.source-text-space? (string.string-ref text i)))
      (+= i 1))
    (if (< i len)
      (string.substring text i (- len i))
      "")))

(define (repl-line-ending? [c : char])
  (:cold) : bool
  (or (= c '\r') (= c '\n')))

(define (repl-leading-utf8-bom? [text : (& text str)])
  (:cold) : bool
  (if (< (string.string-length text) 3)
    false
    (and
      (= (cast (string.string-ref text 0) : i64) 239)
      (= (cast (string.string-ref text 1) : i64) 187)
      (= (cast (string.string-ref text 2) : i64) 191))))

(define (repl-trim-leading-utf8-bom [text : String])
  (:cold) : String
  (if (repl-leading-utf8-bom? text)
    (string.substring text 3 (- (string.string-length text) 3))
    text))

(define (repl-trim-right-line-ending [text : String])
  (:cold) : String
  (let
    [len : i64 (string.string-length text)]
    [end : i64 (string.string-length text)]
    [done : bool false]
    (while (> len 0)
      (if done
        (set! len 0)
        (if (repl-line-ending? (string.string-ref text (- len 1)))
          (begin
            (set! end (- len 1))
            (-= len 1))
          (set! done true))))
    (string.substring text 0 end)))

(define (repl-normalize-input-line [text : String])
  (:cold) : String
  (repl-trim-right-line-ending (repl-trim-leading-utf8-bom text)))

(define (repl-type-command [line : (& line str)])
  (:cold) : ReplTypeCommand
  (if (source_text.starts-with? line ".type")
    (if (= (string.string-length line) 5)
      (Expr "")
      (if (source_text.source-text-space? (string.string-ref line 5))
        (Expr (repl-trim-left-from line 5))
        (No)))
    (No)))

(define (repl-load-command [line : (& line str)])
  (:cold) : ReplLoadCommand
  (if (source_text.starts-with? line ".load")
    (if (= (string.string-length line) 5)
      (Path "")
      (if (source_text.source-text-space? (string.string-ref line 5))
        (Path (repl-trim-left-from line 5))
        (No)))
    (No)))

(define (repl-type-list-render-spaced-at
  [types : (& types ast.AstTypeList)]
  [index : i64])
  (:cold) : String
  (if (>= index (ast.ast-type-list-len types))
    ""
    (str_cat.str-cat
      " "
      (repl-type-render
        (ast.ty-node-get
          (ast.ast-type-list-get types index (ast.ast-type-id-fallback))))
      (repl-type-list-render-spaced-at types (+ index 1)))))

(define (repl-type-list-render-spaced [types : ast.AstTypeList])
  (:cold) : String
  (repl-type-list-render-spaced-at (& types) 0))

(define (repl-lifetime-list-render-spaced-at
  [lifetimes : (& lifetimes ast.AstLifetimeList)]
  [index : i64])
  (:cold) : String
  (if (>= index (ast.ast-lifetime-list-len lifetimes))
    ""
    (str_cat.str-cat
      " "
      (tc.tc-hygiene-name-text-id
        (ast.ast-lifetime-list-get lifetimes index (ast.ast-lifetime-fallback)))
      (repl-lifetime-list-render-spaced-at lifetimes (+ index 1)))))

(define (repl-lifetime-list-render-spaced [lifetimes : ast.AstLifetimeList])
  (:cold) : String
  (repl-lifetime-list-render-spaced-at (& lifetimes) 0))

(define (repl-type-render [ty : ast.AstType])
  (:cold) : String
  (match ty
    [(I64) "i64"]
    [(I32) "i32"]
    [(I16) "i16"]
    [(I8) "i8"]
    [(U64) "u64"]
    [(U32) "u32"]
    [(U16) "u16"]
    [(U8) "u8"]
    [(F64) "f64"]
    [(F32) "f32"]
    [(Bool) "bool"]
    [(Char) "char"]
    [(String) "String"]
    [(Str) "str"]
    [(Bytes) "bytes"]
    [(Unit) "unit"]
    [(Never) "never"]
    [(Expr) "Expr"]
    [(ExprList) "ExprList"]
    [(Func args ret)
      (str_cat.str-cat
        "(->"
        (repl-type-list-render-spaced (deref args))
        " "
        (repl-type-render (ast.ty-node-get ret))
        ")")]
    [(CFunc signature mode)
      (str_cat.str-cat
        "(CFunc "
        (ast.ast-c-function-mode-name mode)
        " "
        (repl-type-render (ast.ty-node-get signature))
        ")")]
    [(Tuple elems)
      (str_cat.str-cat
        "(Tuple"
        (repl-type-list-render-spaced (deref elems))
        ")")]
    [(Array elem count)
      (str_cat.str-cat
        "(Array "
        (repl-type-render (ast.ty-node-get elem))
        " "
        (string.int->string count)
        ")")]
    [(DynArray elem)
      (str_cat.str-cat
        "(__tl_dyn-array "
        (repl-type-render (ast.ty-node-get elem))
        ")")]
    [(Slice elem)
      (str_cat.str-cat "(Slice " (repl-type-render (ast.ty-node-get elem)) ")")]
    [(Box elem)
      (str_cat.str-cat "(Box " (repl-type-render (ast.ty-node-get elem)) ")")]
    [(Ptr elem)
      (str_cat.str-cat "(Ptr " (repl-type-render (ast.ty-node-get elem)) ")")]
    [(MutPtr elem)
      (str_cat.str-cat "(MutPtr " (repl-type-render (ast.ty-node-get elem)) ")")]
    [(Ref region inner)
      (str_cat.str-cat
        "(& "
        (tc.tc-hygiene-name-text-id region)
        " "
        (repl-type-render (ast.ty-node-get inner))
        ")")]
    [(MutRef region inner)
      (str_cat.str-cat
        "(&mut "
        (tc.tc-hygiene-name-text-id region)
        " "
        (repl-type-render (ast.ty-node-get inner))
        ")")]
    [(Region region inner)
      (str_cat.str-cat
        "(in "
        (tc.tc-hygiene-name-text-id region)
        " "
        (repl-type-render (ast.ty-node-get inner))
        ")")]
    [(Invalidate lifetime inner)
      (str_cat.str-cat
        "(:invalidate "
        (tc.tc-hygiene-name-text-id lifetime)
        " "
        (repl-type-render (ast.ty-node-get inner))
        ")")]
    [(or (Enum name) (Struct name)) (ast.ast-nominal-name-id-display name)]
    [(or (EnumArgs name lifetimes) (StructArgs name lifetimes))
      (str_cat.str-cat
        "("
        (ast.ast-nominal-name-id-display name)
        (repl-lifetime-list-render-spaced (deref lifetimes))
        ")")]
    [(Var name) (str_cat.str-cat "'" (ci.intern-str name) "'")]
    [(VarArgs name lifetimes)
      (str_cat.str-cat
        "("
        (ci.intern-str name)
        (repl-lifetime-list-render-spaced (deref lifetimes))
        ")")]))

(define (repl-print-error-line [message : String])
  (:cold) : unit
  (repl-stderr-write-line message))

(define (repl-input-path)
  (:cold) : String
  "<repl>")

;; A parse or type error in the input just read is located in that input: the
;; report names it `<repl>` and quotes the offending line.
(define (repl-report-input-diagnostic
  [diag : cdiag.CompilerDiagnostic]
  [input : String])
  (:cold) : unit
  (repl-stderr-write
    (cdiag.compiler-diagnostic-render-source
      (cdiag.compiler-diagnostic-with-path (& diag) (& (repl-input-path)))
      input)))

(define (repl-session-line-count [source : (& str)])
  (:cold) : i64
  (let
    [end : source_text.SourceTextLineCol
      (source_text.source-text-line-col-at-offset
        source
        (string.string-length source)
        false)]
    (- end.line 1)))

;; A candidate is the accepted session followed by new source: typed input,
;; named `<repl>`, or a loaded file, named by its path. The session already
;; typechecked on its own, so a candidate error normally lies in the new source
;; and is reported there, counted from its first line with that line quoted. A
;; location inside the session stays there, as `<repl-session>`, quoting the
;; session's own line.
(define (repl-report-candidate-diagnostics
  [diagnostics : cdiag.CompilerDiagnosticList]
  [session-source : (& str)]
  [source-path : (& str)]
  [source : (& str)]
  [expression-span : tc.TcMaybeAstSourceSpan])
  (:cold) : unit
  (let
    [session-lines : i64 (repl-session-line-count session-source)]
    [count : i64 (cdiag.compiler-diagnostic-list-count diagnostics)]
    (for [index (iterator.range 0 count)]
      (let
        [session-adjusted : cdiag.CompilerDiagnostic
          (cdiag.compiler-diagnostic-split-at-line
            (& (cdiag.compiler-diagnostic-list-get diagnostics index))
            (& (repl-session-source-path))
            session-lines
            "<repl-session>"
            source-path)]
        [diag : cdiag.CompilerDiagnostic
          (match expression-span
            [(No) session-adjusted]
            [(Some input-span)
              (let
                [span : cdiag.CompilerDiagnosticSpan
                  (cdiag.compiler-diagnostic-primary-span (& session-adjusted))]
                (if (and
                  (string.eq span.path source-path)
                  (<= span.start-line 1))
                  (cdiag.compiler-diagnostic-with-primary-span
                    (& session-adjusted)
                    (cdiag.CompilerDiagnosticSpan
                      (string.copy source-path)
                      (cast input-span.start-line : i64)
                      (cast input-span.start-col : i64)
                      (cast input-span.end-line : i64)
                      (cast input-span.end-col : i64)))
                  (cdiag.compiler-diagnostic-split-at-line
                    (& session-adjusted)
                    source-path
                    1
                    source-path
                    source-path)))])]
        [in-source : bool
          (string.eq (cdiag.compiler-diagnostic-path diag) source-path)]
        (repl-stderr-write
          (cdiag.compiler-diagnostic-render-source
            diag
            (if in-source
              (string.copy source)
              (string.copy session-source))))))))

(define (repl-char-display-helpers-source)
  (:cold) : String
  "(define __tl_repl_ascii_printable_table : String
  \" !\\\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\\\]^_`abcdefghijklmnopqrstuvwxyz{|}~\")

(define (__tl_repl_char_string [c : char]) : String
  (let
    [code : i64 (cast c : i64)]
    (if (= code 9)
      \"\t\"
      (if (= code 10)
        \"
\"
        (if (= code 13)
          \"\r\"
          (if (and (>= code 32) (<= code 126))
            (string.substring __tl_repl_ascii_printable_table (- code 32) 1)
            \"?\"))))))

(define (__tl_repl_print_char [c : char]) : unit
  (begin
    (io.print-format \"{}\" (__tl_repl_char_string c))
    (io.println \"\")))

")

(define (repl-f64-display-helpers-source)
  (:cold) : String
  "(define (__tl_repl_trim_fraction_value [value : i64]) : i64
  (if (and (> value 0) (= (% value 10) 0))
    (__tl_repl_trim_fraction_value (/ value 10))
    value))

(define (__tl_repl_trim_fraction_divisor [value : i64] [divisor : i64]) : i64
  (if (and (> value 0) (= (% value 10) 0))
    (__tl_repl_trim_fraction_divisor (/ value 10) (/ divisor 10))
    divisor))

(define (__tl_repl_print_fraction_digits [value : i64] [divisor : i64]) : unit
  (if (= divisor 0)
    unit
    (begin
      (io.print-format \"{}\" (string.int->string (/ value divisor)))
      (__tl_repl_print_fraction_digits (% value divisor) (/ divisor 10)))))

(define (__tl_repl_print_f64_positive [x : f64]) : unit
  (let
    [whole : i64 (cast x : i64)]
    [fraction : f64 (- x (cast whole : f64))]
    [raw-scaled : i64 (cast (+ (* fraction 1000000.0) 0.5) : i64)]
    [carry : bool (= raw-scaled 1000000)]
    [shown-whole : i64 (if carry (+ whole 1) whole)]
    [scaled : i64 (if carry 0 raw-scaled)]
    (begin
      (io.print-format \"{}\" (string.int->string shown-whole))
      (if (= scaled 0)
        unit
        (let
          [trimmed : i64 (__tl_repl_trim_fraction_value scaled)]
          [divisor : i64 (__tl_repl_trim_fraction_divisor scaled 100000)]
          (begin
            (io.print-format \"{}\" \".\")
            (__tl_repl_print_fraction_digits trimmed divisor))))
      (io.println \"\"))))

(define (__tl_repl_print_f64 [x : f64]) : unit
  (if (< x 0.0)
    (begin
      (io.print-format \"{}\" \"-\")
      (__tl_repl_print_f64_positive (- 0.0 x)))
    (__tl_repl_print_f64_positive x)))

")

(define (repl-display-helpers-source [ty : ast.AstType])
  (:cold) : String
  (match ty
    [(or (F64) (F32)) (repl-f64-display-helpers-source)]
    [(Char) (repl-char-display-helpers-source)]
    [_ ""]))

(define (repl-aggregate-display-body [ty : ast.AstType] [expr-source : String])
  (:cold) : String
  (str_cat.str-cat
    "(begin\n  "
    expr-source
    "\n  (io.print-format \"{}\" \"<value: "
    (repl-type-render ty)
    ">\")\n  (io.println \"\"))"))

(define (repl-display-body [ty : ast.AstType] [expr-source : String])
  (:cold) : ResultReplString
  (match (& ty)
    [(or (I64) (Bool))
      (Ok (str_cat.str-cat "(io.println \"{}\"\n" expr-source "\n)"))]
    [(I32)
      (Ok
        (str_cat.str-cat
          "(io.println \"{}\"\n(cast\n"
          expr-source
          "\n: i64)\n)"))]
    [(F64) (Ok (str_cat.str-cat "(__tl_repl_print_f64\n" expr-source "\n)"))]
    [(F32)
      (Ok
        (str_cat.str-cat
          "(__tl_repl_print_f64\n(cast\n"
          expr-source
          "\n: f64)\n)"))]
    [(Char) (Ok (str_cat.str-cat "(__tl_repl_print_char\n" expr-source "\n)"))]
    [(String)
      (Ok
        (str_cat.str-cat
          "(begin\n  (io.print-format \"{}\"\n"
          expr-source
          "\n  )\n  (io.println \"\"))"))]
    [(Unit) (Ok expr-source)]
    [(or (Tuple _) (Array _ _) (Enum _) (EnumArgs _ _) (Struct _)
         (StructArgs _ _))
      (Ok (repl-aggregate-display-body ty expr-source))]
    [_
      (Err
        (str_cat.str-cat
          "Error: cannot display a value of type "
          (repl-type-render ty)))]))

(define (repl-scratch-main-source [body : String])
  (:cold) : String
  (str_cat.str-cat "(define (main) : i64\n  (begin\n    " body "\n    0))\n"))

(define (repl-scratch-source
  [session-source : String]
  [expr-source : String]
  [ty : ast.AstType])
  (:cold) : ResultReplString
  (let
    [body
      (try
        (repl-display-body
          (owned_view.compiler-owned-shared-view ty)
          expr-source))]
    (Ok
      (str_cat.str-cat
        "(import stdlib.io)\n(import stdlib.string)\n"
        session-source
        "\n"
        (repl-display-helpers-source ty)
        (repl-scratch-main-source body)))))

(define (repl-scratch-cleanup-error-class [error : io.IoError])
  (:cold) : String
  (match error
    [(IoNotFound _) "not-found"]
    [(IoPermissionDenied _) "permission-denied"]
    [(IoInvalidPath _) "invalid-path"]
    [(IoUnsupported _) "unsupported"]
    [(IoInterrupted _) "interrupted"]
    [(IoSystemCode _ _) "system-error"]
    [(IoUnknown _) "unknown"]))

;; Error payloads can contain the randomized scratch path. Only fixed class
;; names and caller-owned component labels may reach the REPL diagnostic.
(define (repl-scratch-cleanup-message
  [component : String]
  [result : io.ResultIoUnit])
  (:cold) : String
  (match result
    [(OkIoUnit) ""]
    [(ErrIoUnit error)
      (str_cat.str-cat
        "repl: scratch "
        component
        " cleanup failed ("
        (repl-scratch-cleanup-error-class error)
        ")")]))

(define (repl-scratch-cleanup-report-text
  [file-result : io.ResultIoUnit]
  [dir-result : io.ResultIoUnit])
  (:cold) : String
  (let
    [file-message : String (repl-scratch-cleanup-message "file" file-result)]
    [dir-message : String (repl-scratch-cleanup-message "directory" dir-result)]
    (str_cat.str-cat
      (if (string.eq file-message "")
        ""
        (str_cat.str-cat file-message "\n"))
      (if (string.eq dir-message "")
        ""
        (str_cat.str-cat dir-message "\n")))))

(define (repl-report-scratch-cleanup-results
  [file-result : io.ResultIoUnit]
  [dir-result : io.ResultIoUnit])
  (:cold) : unit
  (let
    [report : String (repl-scratch-cleanup-report-text file-result dir-result)]
    (if (string.eq report "")
      unit
      (repl-stderr-write report))))

(define (repl-session-source-path)
  (:cold) : String
  "repl-session.tl")

(define (repl-load-session-decls
  [session-source : (& str)]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env])
  (:cold) : ResultReplDeclList
  (compiler_check_core.compiler-check-reset-pools!)
  (match (compiler_load.compiler-load-core-macro-prelude-with-roots-cfg
    (sym_i64_env.sym-i64-empty)
    stdlib-roots
    cfgs)
    [(Ok prelude-decls prelude-paths prelude-modules prelude-seen)
      (match (compiler_load.compiler-load-source-with-paths-and-roots-cfg
        (& (repl-session-source-path))
        session-source
        prelude-seen
        stdlib-roots
        cfgs)
        [(Ok decls paths modules _)
          (Ok
            (compiler_load.compiler-load-decl-list-append
              (& prelude-decls)
              (& decls))
            (compiler_load.compiler-load-decl-path-list-append
              (&
                (ast.ast-decl-path-list-with-modules
                  prelude-paths
                  (& prelude-modules)))
              (& (ast.ast-decl-path-list-with-modules paths (& modules)))))]
        [(Err diag) (Err diag)])]
    [(Err diag) (Err diag)]))

;; For a query, give the final parser-produced wrapper an opaque identity
;; in the active loader intern pool before expansion and symbol collection.
(define (repl-typecheck-source
  [session-source : (& str)]
  [probe-id : (&mut i64)])
  (:cold) : tc.ResultCompilerTypecheckChecked
  (let
    [stdlib-roots : svec.Vec (svec.new)]
    [cfgs : sym_i64_env.SymI64Env
      (compiler_check_core.compiler-check-language-cfgs)]
    (match (repl-load-session-decls session-source (& stdlib-roots) cfgs)
      [(Ok decls paths)
        (when
          (>= (deref probe-id) 0)
          (let
            [last : i64 (- (ast.ast-decl-list-len (& decls)) 1)]
            (match (ast.ast-decl-list-ref (& decls) last)
              [(Def meta _ ty body)
                (set!
                  (deref probe-id)
                  (ci.intern-generated-name "__tl_repl_probe"))
                (set!
                  (array-ref decls.slots (+ decls.offset last))
                  (Def meta (deref probe-id) ty body))]
              [_ unit])))
        (compiler_typecheck_api.typecheck-compiler-program-with-paths-checked-cache
          (ast.ast-program decls)
          paths
          stdlib-roots
          cfgs
          "typecheck-prefix-repl")]
      [(Err diag) (Err (cdiag.compiler-diagnostic-list-box-single diag))])))

(define (repl-typecheck-session-source [session-source : (& str)])
  (:cold) : tc.ResultCompilerTypecheckChecked
  (let
    [probe-id : i64 -1]
    (repl-typecheck-source session-source (&mut probe-id))))

(define (repl-run-status-report-text [status : i64])
  (:cold) : String
  (if (= status 0)
    ""
    (str_cat.str-cat
      "\nREPL evaluation exited with status "
      (string.int->string status)
      "\n")))

(define (repl-run-and-scratch-cleanup-report-text
  [status : i64]
  [file-result : io.ResultIoUnit]
  [dir-result : io.ResultIoUnit])
  (:cold) : String
  (str_cat.str-cat
    (repl-run-status-report-text status)
    (repl-scratch-cleanup-report-text file-result dir-result)))

(define (repl-report-run-and-scratch-cleanup-results
  [status : i64]
  [file-result : io.ResultIoUnit]
  [dir-result : io.ResultIoUnit])
  (:cold) : unit
  (let
    [report : String
      (repl-run-and-scratch-cleanup-report-text status file-result dir-result)]
    (if (string.eq report "")
      unit
      (repl-stderr-write report))))

(define (repl-run-scratch-source [source : String])
  (:cold) : unit
  (match (build_run_core.source-tool-create-temp-dir "typelisp-repl")
    [(Ok temp-dir)
      (let
        [source-path : String (repl-path-join temp-dir "repl_expr.tl")]
        (match (build_run_core.source-tool-write-file
          source-path
          source
          "repl: failed to write scratch source")
          [(Err message)
            (repl-print-error-line message)
            (let
              [file-result : io.ResultIoUnit
                (repl-try-remove-file-if-exists source-path)]
              [dir-result : io.ResultIoUnit
                (repl-try-remove-dir-if-exists temp-dir)]
              (repl-report-scratch-cleanup-results file-result dir-result))]
          [(Ok)
            (let
              [options : cli_option.CliCompileOptions
                (cli_option.cli-compile-options)]
              ;; The run owns its own temp dir; this one holds only the source.
              [status : i64
                (build_run_core.source-tool-run-source
                  (owned_view.compiler-owned-shared-view source-path)
                  (build_run_core.source-tool-backend-target options.target)
                  options.stdlib-roots
                  options.cfgs
                  (process.args-empty)
                  options.opt-level
                  (Scalar)
                  (build_run_core.source-tool-link-inputs-empty)
                  options.debug)]
              [file-result : io.ResultIoUnit
                (repl-try-remove-file-if-exists source-path)]
              [dir-result : io.ResultIoUnit
                (repl-try-remove-dir-if-exists temp-dir)]
              (repl-report-run-and-scratch-cleanup-results
                status
                file-result
                dir-result))]))]
    [(Err message)
      (repl-print-error-line
        (str_cat.str-cat "repl: failed to create scratch temp dir: " message))]))

(define (repl-expression-candidate
  [session-source : (& str)]
  [expr-source : (& str)])
  (:cold) : String
  (string.concat4-borrowed
    session-source
    "(define __tl_repl_probe : unit (let [_value\n"
    expr-source
    "\n] unit))\n"))

(define (repl-probe-type
  [ctx : tc.TcContext]
  [facts : tc.TcCheckedLetBindingFactState]
  [probe-id : i64])
  (:cold) : ast.AstMaybeType
  (match (tc.tc-context-program ctx)
    [(Program decls-box)
      (let
        [decls (& (__tl-box-place decls-box))]
        [bases : i64 (tc.tc-context-expr-bases ctx)]
        [index : i64 (- (ast.ast-decl-list-len decls) 1)]
        (while (>= index 0)
          (match (ast.ast-decl-list-ref-borrowed decls index)
            [(Def _ name _ body)
              (when
                (= name probe-id)
                (match (ast.ast-expr-unspan-with-segment-bases
                  bases
                  (& (ast.ast-expr-segment-bases-get bases body)))
                  [(Let payload)
                    (match (__tl-box-place payload)
                      [(Let bindings let-body)
                        (match (ast.ast-let-binding-list-get
                          (& bindings)
                          0
                          (ast.ast-let-binding-fallback))
                          [(Binding binder _ init)
                            (match (tc.tc-checked-let-binding-fact-lookup
                              facts
                              (+ decls.offset index)
                              let-body
                              0
                              binder
                              init)
                              [(Hit ty _)
                                (return (Some (ast.ty-node-persist (& ty))))]
                              [_ unit])])])]
                  [_ unit]))]
            [_ unit])
          (set! index (- index 1)))
        (No))]))

(define (repl-session-module-context
  [ctx : tc.TcContext]
  [paths : (& ast.AstDeclPathList)])
  (:cold) : tc.TcContext
  (let
    [index : i64 (- (ast.ast-decl-path-list-len paths) 1)]
    (while (>= index 0)
      (when
        (string.eq
          (ast.ast-decl-path-list-get paths index "")
          (repl-session-source-path))
        (let
          [id : i64 (ast.ast-decl-path-list-owner-id paths index -1)]
          (when
            (>= id 0)
            (return (tc.tc-context-with-module-id ctx (ci.intern-str id) id)))))
      (set! index (- index 1)))
    ctx))

;; Resolve the source call with the same macro namespace and return-kind
;; predicate as the module expander. Looking up the declaration leaves the
;; transformer untouched until the candidate takes its actual expansion path.
(define (repl-declarations-call? [session-source : (& str)] [input : (& str)])
  (:cold) : bool
  (match (repl-typecheck-session-source session-source)
    [(Ok _ ctx _ paths)
      (match (parser.parse-ast-repl-source
        input
        (compiler_check_core.compiler-check-language-cfgs))
        [(Ok (AstReplExpr expr))
          (let
            [call : ast.AstExpr (ast.ast-node-get expr)]
            (match (ast.ast-expr-unspan (& call))
              [(Call head _)
                (match (tc.tc-context-program ctx)
                  [(Program decls)
                    (match (tc.macro-call-decl
                      (repl-session-module-context ctx (& paths))
                      (ast.ast-node-get head)
                      (deref decls)
                      call)
                      [(Ok (Some _ _ _ _ ret _))
                        (tc.tc-macro-result-decls? (& ret))]
                      [_ false])])]
              [_ false]))]
        [_ false])]
    [_ false]))

(define (repl-check-expression
  [session-source : (& str)]
  [expr-source : (& str)]
  [expr-span : tc.TcMaybeAstSourceSpan])
  (:cold) : ast.AstMaybeType
  (let
    [probe-id : i64 0]
    [candidate : String (repl-expression-candidate session-source expr-source)]
    ;; Fact retirement drops payloads and recreates the empty carriers in
    ;; the job owner, so the probe's job belongs to this line's scratch.
    [parent-job : tc.TcJobState (tc.tc-serial-job-state)]
    [job : tc.TcJobState (tc.tc-job-state-new)]
    [_select : unit (tc.tc-serial-job-state-set! job)]
    [facts : tc.TcCheckedLetBindingFactState
      (tc.tc-job-state-checked-let-binding-facts job)]
    [_begin : unit (tc.tc-checked-let-binding-facts-begin! facts true)]
    [result : ast.AstMaybeType
      (match (repl-typecheck-source (& candidate) (&mut probe-id))
        [(Ok _ ctx _ _)
          (match (repl-probe-type ctx facts probe-id)
            [(Some ty) (Some ty)]
            [(No)
              (repl-print-error-line
                "Error: could not infer REPL expression type")
              (No)])]
        [(or (Partial diag _ _ _) (Err diag))
          (repl-report-candidate-diagnostics
            (deref diag)
            session-source
            (& (repl-input-path))
            expr-source
            expr-span)
          (No)])]
    (tc.tc-job-state-retire-owned-storage! job)
    (tc.tc-serial-job-state-set! parent-job)
    result))

(define (repl-handle-type-command
  [session-source : (& str)]
  [expr-source : String])
  (:cold) : unit
  (if (string.eq expr-source "")
    (repl-print-error-line "Error: .type expects an expression")
    (match (parser.parse-ast-repl-source
      (& expr-source)
      (compiler_check_core.compiler-check-language-cfgs))
      [(Ok item)
        (match item
          [(AstReplDecl _)
            (repl-print-error-line
              "Error: .type expects an expression, got a declaration")]
          [(AstReplExpr expr)
            (match (repl-check-expression
              session-source
              (& expr-source)
              (tc.tc-expr-id-maybe-span-installed expr))
              [(Some ty) (repl-stdout-write-line (repl-type-render ty))]
              [(No) unit])])]
      [(Err diag) (repl-report-input-diagnostic (deref diag) expr-source)])))

(define (repl-session-candidate [session-source : (& str)] [input : (& str)])
  (:cold) : String
  (string.concat3-borrowed session-source input "\n"))

(define (repl-handle-load-command [session-source : (& str)] [path : String])
  (:cold) : String
  (if (string.eq path "")
    (begin
      (repl-print-error-line "Error: .load expects a file path")
      "")
    (match (io.try-read-file (& path))
      [(OkIoBytes contents)
        (let
          [source : String (byte_buf.to-string contents)]
          [candidate : String
            (repl-session-candidate session-source (& source))]
          (match (repl-typecheck-session-source (& candidate))
            [(Ok _ _ _ _)
              (repl-stdout-write-line (str_cat.str-cat "Loaded " path))
              (str_cat.str-cat-scoped source "\n")]
            [(or (Partial diag _ _ _) (Err diag))
              (repl-report-candidate-diagnostics
                (deref diag)
                session-source
                (& path)
                (& source)
                (No))
              ""]))]
      [(ErrIoBytes error)
        (repl-print-error-line
          (str_cat.str-cat "Error: .load failed: " (io.error-message error)))
        ""])))

(define (repl-commit-input [session-source : (& str)] [input : String])
  (:cold) : String
  (let
    [candidate : String (repl-session-candidate session-source (& input))]
    (match (repl-typecheck-session-source (& candidate))
      [(Ok _ _ _ _) (str_cat.str-cat-scoped input "\n")]
      [(or (Partial diag _ _ _) (Err diag))
        (repl-report-candidate-diagnostics
          (deref diag)
          session-source
          (& (repl-input-path))
          (& input)
          (No))
        ""])))

(define (repl-handle-input [session-source : (& str)] [input : String])
  (:cold) : String
  (match (parser.parse-ast-repl-source
    (& input)
    (compiler_check_core.compiler-check-language-cfgs))
    [(Ok item)
      (match item
        [(AstReplDecl _) (repl-commit-input session-source input)]
        [(AstReplExpr expr)
          (let
            [expr-span : tc.TcMaybeAstSourceSpan
              (tc.tc-expr-id-maybe-span-installed expr)]
            [named-call? : bool
              (match (ast.ast-expr-unspan (& (ast.ast-node-get expr)))
                [(Call head _)
                  (match (ast.ast-expr-unspan (& (ast.ast-node-get head)))
                    [(Var _) true]
                    [_ false])]
                [_ false])]
            (if (and
              named-call?
              (repl-declarations-call? session-source (& input)))
              (repl-commit-input session-source input)
              (begin
                (match (repl-check-expression
                  session-source
                  (& input)
                  expr-span)
                  [(Some ty)
                    (match (repl-scratch-source
                      (string.copy session-source)
                      input
                      ty)
                      [(Ok scratch-source)
                        (repl-run-scratch-source scratch-source)]
                      [(Err message) (repl-print-error-line message)])]
                  [(No) unit])
                "")))])]
    [(Err diag)
      (repl-report-input-diagnostic (deref diag) input)
      ""]))

;; Completeness tracking is a delimiter check: strings, comments, and char
;; literals do not count delimiters; unmatched closing delimiters are considered
;; complete so parsing can report the real error and the session can recover.
(define (repl-skip-comment [text : (& text str)] [idx : i64] [len : i64])
  (:cold) : i64
  (if (>= idx len)
    idx
    (if (= (string.string-ref text idx) '\n')
      (+ idx 1)
      (repl-skip-comment text (+ idx 1) len))))

(define (repl-skip-char-literal [text : (& text str)] [idx : i64] [len : i64])
  (:cold) : i64
  (if (>= idx len)
    idx
    (if (= (string.string-ref text idx) '\'')
      (+ idx 1)
      (repl-skip-char-literal text (+ idx 1) len))))

(define (repl-input-complete-loop
  [text : (& text str)]
  [idx : i64]
  [len : i64]
  [parens : i64]
  [brackets : i64]
  [in-string : bool]
  [escaped : bool])
  (:cold) : bool
  (if (>= idx len)
    (and (not in-string) (= parens 0) (= brackets 0))
    (let
      [c : char (string.string-ref text idx)]
      (cond
        [in-string
          (cond
            [escaped
              (repl-input-complete-loop
                text
                (+ idx 1)
                len
                parens
                brackets
                true
                false)]
            [(= c '\\')
              (repl-input-complete-loop
                text
                (+ idx 1)
                len
                parens
                brackets
                true
                true)]
            [(= c '"')
              (repl-input-complete-loop
                text
                (+ idx 1)
                len
                parens
                brackets
                false
                false)]
            [else
              (repl-input-complete-loop
                text
                (+ idx 1)
                len
                parens
                brackets
                true
                false)])]
        [(= c ';')
          (repl-input-complete-loop
            text
            (repl-skip-comment text (+ idx 1) len)
            len
            parens
            brackets
            false
            false)]
        [(= c '"')
          (repl-input-complete-loop
            text
            (+ idx 1)
            len
            parens
            brackets
            true
            false)]
        [(= c '\'')
          (repl-input-complete-loop
            text
            (source_text.source-text-skip-char-literal text idx len)
            len
            parens
            brackets
            false
            false)]
        [(= c '#')
          (repl-input-complete-loop
            text
            (repl-skip-char-literal text (+ idx 1) len)
            len
            parens
            brackets
            false
            false)]
        [(= c '(')
          (repl-input-complete-loop
            text
            (+ idx 1)
            len
            (+ parens 1)
            brackets
            false
            false)]
        [(= c '[')
          (repl-input-complete-loop
            text
            (+ idx 1)
            len
            parens
            (+ brackets 1)
            false
            false)]
        [(= c ')')
          (if (= parens 0)
            true
            (repl-input-complete-loop
              text
              (+ idx 1)
              len
              (- parens 1)
              brackets
              false
              false))]
        [(= c ']')
          (if (= brackets 0)
            true
            (repl-input-complete-loop
              text
              (+ idx 1)
              len
              parens
              (- brackets 1)
              false
              false))]
        [else
          (repl-input-complete-loop
            text
            (+ idx 1)
            len
            parens
            brackets
            false
            false)]))))

(define (repl-input-complete? [input : (& input str)])
  (:cold) : bool
  (repl-input-complete-loop
    input
    0
    (string.string-length input)
    0
    0
    false
    false))

(define (repl-accepted-result [addition : String])
  (:cold) : ReplLineResult
  (if (string.eq addition "")
    (Idle)
    (Accepted addition)))

(define (repl-handle-source-line
  [session-source : (& str)]
  [pending : (& str)]
  [line : String])
  (:cold) : ReplLineResult
  (let
    [input : String (str_cat.str-cat-scoped pending line)]
    (if (repl-input-complete? input)
      (repl-accepted-result (repl-handle-input session-source input))
      (Pending (str_cat.str-cat-scoped line "\n")))))

;; Handle one non-`.exit` command line. When a multiline input is pending, all
;; following lines are treated as source until the form is complete.
(define (repl-handle-line
  [session-source : (& str)]
  [pending : (& str)]
  [line : String])
  (:cold) : ReplLineResult
  (if (string.eq pending "")
    (if (string.eq line "")
      (Idle)
      (match (repl-type-command line)
        [(Expr expr-source)
          (repl-handle-type-command session-source expr-source)
          (Idle)]
        [(No)
          (match (repl-load-command line)
            [(Path path)
              (repl-accepted-result
                (repl-handle-load-command session-source path))]
            [(No)
              (if (string.eq line ".help")
                (begin
                  (repl-stdout-write (repl-help-text))
                  (Idle))
                (if (repl-dot-command? line)
                  (begin
                    (repl-stderr-write
                      (str_cat.str-cat "Unknown REPL command: " line))
                    (repl-stderr-write "\nType .help for commands.\n")
                    (Idle))
                  (repl-handle-source-line session-source pending line)))])]))
    (repl-handle-source-line session-source pending line)))

(define (repl-read-line [session-source : (& str)] [pending : (& str)])
  (:cold) : ReplLineResult
  (let
    [pending? : bool (not (string.eq pending ""))]
    (repl-prompt pending?)
    (if (io.stdin-at-eof?)
      (begin
        (when
          pending?
          (repl-stderr-write "Error: incomplete REPL input at EOF\n"))
        (Exit))
      (let
        [line-read : io.StdinRead (io.stdin-read-line)]
        [line-eof? : bool (io.stdin-read-eof? (& line-read))]
        [line : String
          (repl-normalize-input-line
            (byte_buf.to-string (io.stdin-read-buffer line-read)))]
        (cond
          [(and (not pending?) (string.eq line ".exit")) (Exit)]
          [(and pending? (string.eq line "") (not line-eof?)) (Idle)]
          [else (repl-handle-line session-source pending line)])))))

(define (repl-read-line-scoped
  [scope : (&mut driver.CompilerDriverPackageRuntimeScope)]
  [session-source : (& str)]
  [lines : (& svec.Vec)])
  (:cold) : ReplLineResult
  (with-scratch
    (let
      [pending : String (string.concat-all (svec.view lines))]
      [result : ReplLineResult
        (unsafe
          (repl-read-line session-source (& pending)))]
      (unsafe
        (driver.compiler-driver-package-runtime-release-entry! scope))
      result)))

(defmacro (repl-with-source-scratch
  [_profile : Expr]
  [_owner : Expr]
  [_lifetime : Expr]
  [body : Expr]) : Expr
  (cfg
    compile-profile
    `(with-scratch
      (let
        [profile-owner : profile_state.CompilerProfileState ,_profile]
        [start-total : i64 (profile.alloc-total)]
        [start-peak : i64
          (profile_state.compiler-profile-state-peak-current profile-owner)]
        [result ,body]
        (io.print-error
          (driver.compiler-driver-profile-lifetime-line
            "repl-source-release"
            ,_owner
            ,_lifetime
            (- (profile.alloc-total) start-total)
            (driver.compiler-driver-profile-arena-bytes
              (arena.tl_arena_current))
            (-
              (profile_state.compiler-profile-state-peak-current profile-owner)
              start-peak)))
        result))
    `(with-scratch ,body)))

;; Only the new line crosses the line scratch. The command scratch owns the
;; pieces until completion, cancellation or EOF.
(define (repl-read-command
  [scope : (&mut driver.CompilerDriverPackageRuntimeScope)]
  [session-source : (& str)])
  (:cold) : ReplLineResult
  (repl-with-source-scratch
    (driver.compiler-driver-state-profile (& scope.state))
    "repl-pending"
    "command"
    (let
      [lines : svec.Vec (svec.new)]
      [result : ReplLineResult
        (unsafe
          (repl-read-line-scoped scope session-source (& lines)))]
      (while (match (& result)
        [(Pending _) true]
        [_ false])
        (match result
          [(Pending piece) (svec.push-ref! (&mut lines) piece)]
          [_ unit])
        (set!
          result
          (unsafe
            (repl-read-line-scoped scope session-source (& lines)))))
      result)))

;; Materialize accepted chunks once per successful change. Queries and
;; failures reuse this flat view; the next commit releases the entire view.
(define (repl-read-until-commit
  [scope : (&mut driver.CompilerDriverPackageRuntimeScope)]
  [chunks : (& svec.Vec)])
  (:cold) : ReplLineResult
  (repl-with-source-scratch
    (driver.compiler-driver-state-profile (& scope.state))
    "repl-accepted-view"
    "until-commit"
    (let
      [source : String (string.concat-all (svec.view chunks))]
      [result : ReplLineResult
        (unsafe
          (repl-read-command scope (& source)))]
      (while (match (& result)
        [(Idle) true]
        [_ false])
        (set!
          result
          (unsafe
            (repl-read-command scope (& source)))))
      result)))

(define (repl-loop [scope : (&mut driver.CompilerDriverPackageRuntimeScope)])
  (:cold) : unit
  (let
    [chunks : svec.Vec (svec.new)]
    [done? : bool false]
    (while (not done?)
      (match (repl-read-until-commit scope (& chunks))
        [(Accepted addition) (svec.push-ref! (&mut chunks) addition)]
        [(Exit) (set! done? true)]
        [_ unit]))))

(define (repl-run)
  (:cold) : i64
  (repl-stdout-write (repl-banner))
  (let
    [home : arena.Arena (arena.current)]
    [previous-job : tc.TcJobState (tc.tc-serial-job-state)]
    (with-scratch
      (let
        [scope : driver.CompilerDriverPackageRuntimeScope
          (unsafe
            (driver.compiler-driver-package-runtime-scope-new home))]
        (tc.tc-serial-job-state-set!
          (driver.compiler-driver-state-typecheck (& scope.state)))
        (repl-with-source-scratch
          (driver.compiler-driver-state-profile (& scope.state))
          "repl-accepted-chunks"
          "session"
          (unsafe
            (repl-loop (&mut scope))))
        (tc.tc-serial-job-state-set! previous-job)
        (unsafe
          (driver.compiler-driver-package-runtime-scope-release! scope)))))
  0)

(define (repl-run-from [start : i64] [count : i64])
  (:cold) : i64
  (if (< start count)
    (begin
      (io.print-error "Error: repl does not accept arguments\n")
      1)
    (repl-run)))