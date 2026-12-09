;; One source index per lint input. Offsets and delimiter links are lookup
;; aids only. Neither escapes the source job or enters a persistent key.
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.text_buf)
(import stdlib.str_cat_runtime as cat)
(import cli_option_core as cli)
(import compiler_ir_types as ir)
(import compiler_ast_types as ast)
(import compiler_module_name as modules)
(import compiler_diagnostic as diag)
(import format_tokens as tokens)
(import package_source_core as packages)
(import compiler_semantic_lint_facts as facts)
(import lint_baseline_core as baseline)

(defstruct Paths
  (cwd String)
  (root String)
  (mapped-root String)
  (remap ir.CompilerDebugPathRemap))

(define (paths
  [cwd : (& str)]
  [root : (& str)]
  [remap : ir.CompilerDebugPathRemap]) : Paths
  (let
    [physical (cli.compiler-invocation-path root cwd)]
    (Paths
      (string.copy cwd)
      (string.copy (& physical))
      (ir.compiler-debug-path-remap (& remap) physical)
      remap)))

(define (relative-path [paths : (& Paths)] [path : (& str)]) : String
  (let
    [physical (cli.compiler-invocation-path path (& paths.cwd))]
    (when
      (string.eq
        (packages.package-source-binding-relative-path
          (& paths.root)
          (& physical))
        "")
      (return ""))
    (packages.package-source-binding-relative-path
      (& paths.mapped-root)
      (& (ir.compiler-debug-path-remap (& paths.remap) physical)))))

(define (frame [text : (& str)]) : String
  (cat.str-cat (string.int->string (string-length text)) ":" (string.copy text)))

(defstruct Source
  (path String)
  (stream tokens.FormatTokenStream)
  (lines diag.CompilerDiagnosticSource)
  (parents (__tl_dyn-array i64))
  (ends (__tl_dyn-array i64)))

(defenum Indexed
  (:must-use)
  (Ok Source)
  (Invalid))

(define (index-source [path : String] [text : (& str)]) : Indexed
  (match (tokens.format-lex-result (string.copy text))
    [(Err _) Invalid]
    [(Ok stream)
      (let
        [parents (__tl_make-array i64 stream.count)]
        [ends (__tl_make-array i64 stream.count)]
        [parent : i64 -1]
        (for [i (iterator.range 0 stream.count)]
          (set! (array-ref parents i) parent)
          (set! (array-ref ends i) i)
          (match (& (array-ref stream.tokens i))
            [(or (LParen) (LBracket)) (set! parent i)]
            [(or (RParen) (RBracket))
              (when (< parent 0) (return Invalid))
              (set! (array-ref ends parent) i)
              (set! parent (array-ref parents parent))]
            [_ unit]))
        (if (>= parent 0)
          Invalid
          (Ok
            (Source
              path
              stream
              (diag.compiler-diagnostic-source-index (string.copy text))
              parents
              ends))))]))

(define (next-code [source : (& Source)] [i : i64]) : i64
  (while (and
    (< i source.stream.count)
    (match (& (array-ref source.stream.tokens i))
      [(Comment _) true]
      [_ false]))
    (+= i 1))
  i)

(define (symbol [source : (& Source)] [i : i64]) : String
  (if (and (>= i 0) (< i source.stream.count))
    (match (& (array-ref source.stream.tokens i))
      [(Symbol name) (string.copy name)]
      [_ ""])
    ""))

;; The token that starts at `line`/`col`, or -1. With `inside`, a position
;; within a token (an escape inside a string literal) resolves to that token.
(define (offset-token-at
  [source : (& Source)]
  [line : i32]
  [col : i32]
  [inside : bool]) : i64
  (when
    (or (< line 1) (> (cast line : i64) source.lines.lines) (< col 1))
    (return -1))
  (let
    [offset
      (+
        (array-ref source.lines.line-starts (- (cast line : i64) 1))
        (- (cast col : i64) 1))]
    [lo : i64 0]
    [hi source.stream.count]
    (while (< lo hi)
      (let
        [mid (+ lo (/ (- hi lo) 2))]
        (if (< (array-ref source.stream.starts mid) offset)
          (set! lo (+ mid 1))
          (set! hi mid))))
    (cond
      [(and
          (< lo (- source.stream.count 1))
          (= (array-ref source.stream.starts lo) offset))
        lo]
      [(and inside (> lo 0)) (- lo 1)]
      [else -1])))

(define (offset-token [source : (& Source)] [line : i32] [col : i32]) : i64
  (offset-token-at source line col false))

(define (token-form [source : (& Source)] [first : i64]) : String
  (when (or (< first 0) (>= first (- source.stream.count 1))) (return ""))
  (let
    [last (array-ref source.ends first)]
    [out (text_buf.empty)]
    [bytes : i64 0]
    [count : i64 0]
    (for [i (iterator.range first (+ last 1))]
      (let
        [tok (tokens.format-token-at (& source.stream) i)]
        (unless
          (match (& tok)
            [(Comment _) true]
            [_ false])
          (let
            [text (tokens.format-token-text tok)]
            [tag
              (tokens.format-token-tag
                (tokens.format-token-at (& source.stream) i))]
            (+= count 1)
            (+= bytes (+ (string-length text) 10))
            (when (or (> count 256) (> bytes baseline.max-field)) (return ""))
            (set!
              out
              (text_buf.append
                out
                (cat.str-cat (string.int->string tag) "/" (frame (& text)))))))))
    (text_buf.render out)))

(define (declaration-head? [head : (& str)]) : bool
  (or
    (string.eq head "define")
    (string.eq head "defstruct")
    (string.eq head "defenum")
    (string.eq head "defmacro")
    (string.eq head "extern")
    (string.eq head "test")))

(define (owner [source : (& Source)] [start : i64]) : String
  (let
    [i start]
    (while (>= i 0)
      (when
        (match (& (array-ref source.stream.tokens i))
          [(LParen) true]
          [_ false])
        (let
          [head (next-code source (+ i 1))]
          [kind (symbol source head)]
          (when
            (declaration-head? (& kind))
            (let
              [name (next-code source (+ head 1))]
              (when
                (and
                  (< name source.stream.count)
                  (match (& (array-ref source.stream.tokens name))
                    [(LParen) true]
                    [_ false]))
                (set! name (next-code source (+ name 1))))
              (let
                [id (symbol source name)]
                (return
                  (if (string.eq (& id) "")
                    ""
                    (cat.str-cat "decl-v1/" (frame (& kind)) (frame (& id))))))))))
      (set! i (array-ref source.parents i)))
    "file-v1"))

;; A binder's containing bracket carries its name/type/initializer. Nested
;; same-spelled bindings retain lexical depth without counting earlier locals.
(define (binding-form [source : (& Source)] [i : i64]) : String
  (let
    [site i]
    [depth : i64 0]
    [branches (text_buf.empty)]
    [child i]
    [parent (array-ref source.parents i)]
    (when
      (and
        (>= parent 0)
        (match (& (array-ref source.stream.tokens parent))
          [(LBracket) true]
          [_ false]))
      (set! site parent))
    (while (>= parent 0)
      (when
        (match (& (array-ref source.stream.tokens parent))
          [(LParen) true]
          [_ false])
        (let
          [head (symbol source (next-code source (+ parent 1)))]
          (when
            (string.eq (& head) "if")
            (let
              [condition
                (next-code source (+ (next-code source (+ parent 1)) 1))]
              [then (next-code source (+ (array-ref source.ends condition) 1))]
              (set!
                branches
                (text_buf.append
                  branches
                  (cond [(< child then) "C"] [(= child then) "T"] [else "E"])))))
          (when
            (or (string.eq (& head) "let") (string.eq (& head) "lambda"))
            (+= depth 1))))
      (set! child parent)
      (set! parent (array-ref source.parents parent)))
    (let
      [form (token-form source site)]
      (if (string.eq (& form) "")
        ""
        (cat.str-cat
          (string.int->string depth)
          (text_buf.render branches)
          "/"
          form)))))

(define (parameter-token [source : (& Source)] [i : i64] [name : (& str)]) : i64
  (let
    [parent i]
    (while (>= parent 0)
      (let
        [head (next-code source (+ parent 1))]
        (when
          (and
            (match (& (array-ref source.stream.tokens parent))
              [(LParen) true]
              [_ false])
            (declaration-head? (symbol source head)))
          (let
            [signature (next-code source (+ head 1))]
            (when (>= signature source.stream.count) (return -1))
            (let
              [end (array-ref source.ends signature)]
              (for [j (iterator.range (+ signature 1) end)]
                (when
                  (and
                    (= (array-ref source.parents j) signature)
                    (match (& (array-ref source.stream.tokens j))
                      [(LBracket) true]
                      [_ false]))
                  (let
                    [binder (next-code source (+ j 1))]
                    (when
                      (string.eq (symbol source binder) name)
                      (return binder)))))))
          (return -1)))
      (set! parent (array-ref source.parents parent)))
    -1))

(define (source-key
  [source : (& Source)]
  [rule : (& str)]
  [span : ast.AstSourceSpan]
  [provenance : (& str)]
  [subject : (& str)]) : String
  (let
    [i
      (offset-token-at
        source
        span.start-line
        span.start-col
        (string.eq rule "unknown-string-escape"))]
    (when
      (and
        (>= i 0)
        (string.eq rule "unused-variable")
        (not (string.eq (symbol source i) subject)))
      (let
        [candidate (parameter-token source i subject)]
        (when (>= candidate 0) (set! i candidate))))
    (if (< i 0)
      ""
      (let
        [enclosing (owner source i)]
        [form (binding-form source i)]
        [anchor
          (if (or (string.eq (& form) "") (string.eq subject ""))
            form
            (cat.str-cat (frame subject) form))]
        (baseline.key
          (& source.path)
          (& enclosing)
          rule
          "tokens-v1"
          (& anchor)
          provenance)))))

(define (provenance [kind : (& facts.CompilerSemanticFactProvenance)]) : String
  (match kind
    [(Source) "editable-source"]
    [(MacroArgument) "macro-argument"]
    [(CheckedGenerated) "checked-generated"]
    [_ ""]))

(define (call-parents [source : (& Source)] [i : i64]) : String
  (let
    [parent (array-ref source.parents i)]
    [out (text_buf.empty)]
    [depth : i64 0]
    (while (>= parent 0)
      (let
        [head (symbol source (next-code source (+ parent 1)))]
        (when (declaration-head? (& head)) (break))
        (unless
          (string.eq (& head) "")
          (+= depth 1)
          (when (> depth 32) (return ""))
          (set! out (text_buf.append out (frame (& head))))))
      (set! parent (array-ref source.parents parent)))
    (text_buf.render out)))

;; A resolved member's name/path in the fact identify the owning nominal
;; declaration. Its child slot is snapshot-local. The call-site token form
;; supplies the physical member spelling.
(define (declaration-key
  [paths : (& Paths)]
  [value : (& facts.CompilerSemanticFactIdentity)]) : String
  (let
    [kind
      (match (& value.kind)
        [(Field) "field"]
        [(Variant) "variant"]
        [(Function) "function"]
        [(Value) "value"]
        [(Struct) "struct"]
        [(Enum) "enum"]
        [(CoreOperation) "core"]
        [_ ""])]
    (when (string.eq (& kind) "") (return ""))
    (let
      [module
        (if (modules.compiler-module-name-valid? (& value.module))
          (string.copy (& value.module))
          "")]
      [path
        (if (string.eq (& value.path) "")
          ""
          (relative-path paths (& value.path)))]
      (if (or
        (string.eq (& kind) "core")
        (not (string.eq (& module) ""))
        (not (string.eq (& path) "")))
        (cat.str-cat
          (frame (& kind))
          (frame (& module))
          (frame (& path))
          (frame (& value.nominal-owner))
          (frame (& value.name)))
        ""))))

(define (semantic-key
  [source : (& Source)]
  [rule : (& str)]
  [fact : (& facts.CompilerSemanticExpressionFact)]
  [function-name : (& str)]
  [paths : (& Paths)]
  [value : (& facts.CompilerSemanticFactIdentity)]
  [local-form : (& str)]) : String
  (unless (facts.compiler-semantic-fact-editable? fact) (return ""))
  (let
    [origin (provenance (& fact.provenance))]
    [i (offset-token source fact.span.start-line fact.span.start-col)]
    (when (< i 0) (return ""))
    (let
      [site (token-form source i)]
      [enclosing (owner source i)]
      (when
        (or (string.eq (& site) "") (string.eq (& enclosing) ""))
        (return ""))
      (let
        [owner-key
          (cat.str-cat
            "semantic-v1/"
            (frame (& enclosing))
            (frame function-name))]
        [binding
          (match (& value.kind)
            [(or (Local) (Parameter)) (string.copy local-form)]
            [_ (declaration-key paths value)])]
        [macro-call
          (if (string.eq (& origin) "macro-argument")
            (call-parents source i)
            "")]
        [payload
          (cat.str-cat
            (frame (& site))
            (frame (& binding))
            (frame (& value.name))
            (frame (& macro-call)))]
        (when
          (and
            (string.eq (& origin) "macro-argument")
            (string.eq (& macro-call) ""))
          (return ""))
        (baseline.key
          (& source.path)
          (& owner-key)
          rule
          (if (string.eq (& binding) "")
            "tokens-v1"
            "binding-v1")
          (& payload)
          (& origin))))))