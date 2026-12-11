;; compiler_comptime_diagnostics_core.tl - Shared interpreted/native messages,
;; and the route journal `typelisp expand` reads (#7067).
(import compiler_ast_types as ast)
(import compiler_intern as ci)
(import stdlib.iterator)
(import stdlib.string)

(define (compiler-comptime-fuel-diagnostic-message) : String
  "compile-time evaluation limit exceeded")

;; While `typelisp expand` inspects a source, the journal holds rows of
;; `compiler-comptime-journal-row-words` words: a kind, two ids and a span's
;; four coordinates (1-based, inclusive end). A native row is one macro
;; invocation whose transformer ran as native TLCI code: the interned macro
;; identity (`module/name`), the invocation path id and the call span; every
;; other invocation ran in source CTFE. A generated row is a struct or enum a
;; declaration macro generated, which has no body to carry its expansion
;; frames: the declaration name id and a unit expression framed as a generated
;; body would be. Off otherwise: typecheck tests the flag and records nothing.
;; The rows are allocated when the journal begins, because the notes are taken
;; inside macro-expansion storage that does not outlive the expansion.
(define compiler-comptime-route-journal? : bool
  false)
(define compiler-comptime-journal-rows : (__tl_dyn-array i64)
  (__tl_make-array i64 0))
(define compiler-comptime-journal-row-count : i64
  0)

;; Set when a row arrived after the journal was full, so an invocation it does
;; not hold ran on an unknown route.
(define compiler-comptime-journal-truncated? : bool
  false)

;; The most rows a journal records.
(define compiler-comptime-journal-row-limit : i64
  4096)
(define compiler-comptime-journal-row-words : i64
  7)
(define compiler-comptime-journal-native-kind : i64
  1)
(define compiler-comptime-journal-generated-kind : i64
  2)

(define (compiler-comptime-route-journal-begin!)
  (:cold) : unit
  (set!
    compiler-comptime-journal-rows
    (__tl_make-array
      i64
      (*
        compiler-comptime-journal-row-limit
        compiler-comptime-journal-row-words)))
  (set! compiler-comptime-journal-row-count 0)
  (set! compiler-comptime-journal-truncated? false)
  (set! compiler-comptime-route-journal? true))

(define (compiler-comptime-route-journal-end!)
  (:cold) : unit
  (set! compiler-comptime-route-journal? false))

;: Word `offset` of journal row `row`.
(define (compiler-comptime-journal-word [row : i64] [offset : i64])
  (:cold) : i64
  (array-ref
    compiler-comptime-journal-rows
    (+ (* row compiler-comptime-journal-row-words) offset)))

(define (compiler-comptime-journal-set-word!
  [row : i64]
  [offset : i64]
  [value : i64])
  (:cold) : unit
  (set!
    (array-ref
      compiler-comptime-journal-rows
      (+ (* row compiler-comptime-journal-row-words) offset))
    value))

;; Whether row `row` holds `kind`, ids `a` and `b`, and `span`.
(define (compiler-comptime-journal-row?
  [row : i64]
  [kind : i64]
  [a : i64]
  [b : i64]
  [span : ast.AstSourceSpan])
  (:cold) : bool
  (and
    (= (compiler-comptime-journal-word row 0) kind)
    (= (compiler-comptime-journal-word row 1) a)
    (= (compiler-comptime-journal-word row 2) b)
    (= (compiler-comptime-journal-word row 3) (cast span.start-line : i64))
    (= (compiler-comptime-journal-word row 4) (cast span.start-col : i64))
    (= (compiler-comptime-journal-word row 5) (cast span.end-line : i64))
    (= (compiler-comptime-journal-word row 6) (cast span.end-col : i64))))

(define (compiler-comptime-journal-note!
  [kind : i64]
  [a : i64]
  [b : i64]
  [span : ast.AstSourceSpan])
  (:cold) : unit
  (let
    [row : i64 0]
    (while (and
      (< row compiler-comptime-journal-row-count)
      (not (compiler-comptime-journal-row? row kind a b span)))
      (set! row (+ row 1)))
    (cond
      [(< row compiler-comptime-journal-row-count) unit]
      [(< row compiler-comptime-journal-row-limit)
        (set! compiler-comptime-journal-row-count (+ row 1))
        (compiler-comptime-journal-set-word! row 0 kind)
        (compiler-comptime-journal-set-word! row 1 a)
        (compiler-comptime-journal-set-word! row 2 b)
        (compiler-comptime-journal-set-word! row 3 (cast span.start-line : i64))
        (compiler-comptime-journal-set-word! row 4 (cast span.start-col : i64))
        (compiler-comptime-journal-set-word! row 5 (cast span.end-line : i64))
        (compiler-comptime-journal-set-word! row 6 (cast span.end-col : i64))]
      [else (set! compiler-comptime-journal-truncated? true)])))

;: Whether the invocation of macro `name-id` written in `path-id` at `span`
;: ran as native TLCI code in the last journal.
(define (compiler-comptime-route-native?
  [name-id : i64]
  [path-id : i64]
  [span : ast.AstSourceSpan])
  (:cold) : bool
  (let
    [row : i64 0]
    (while (and
      (< row compiler-comptime-journal-row-count)
      (not
        (compiler-comptime-journal-row?
          row
          compiler-comptime-journal-native-kind
          name-id
          path-id
          span)))
      (set! row (+ row 1)))
    (< row compiler-comptime-journal-row-count)))

;; Note that the invocation of macro `name` written in `path-id` at `span` ran
;; its transformer as native TLCI code.
(define (compiler-comptime-route-note-native!
  [name : (& str)]
  [path-id : i64]
  [span : ast.AstSourceSpan])
  (:cold) : unit
  (compiler-comptime-journal-note!
    compiler-comptime-journal-native-kind
    (ci.intern (string.copy name))
    path-id
    span))

;; The span a transformer sees for its call `call-id`: the call's own, or for a
;; bare call its callee's; start line 0 when it has none.
(define (compiler-comptime-call-span
  [pools : (& pools ast.AstNodePoolContext)]
  [call-id : i64])
  (:cold) : ast.AstSourceSpan
  (if (< call-id 0)
    (ast.AstSourceSpan 0 0 0 0)
    (let
      [node : ast.AstExpr (ast.ast-node-pool-context-expr-get pools call-id)]
      (match (match (ast.ast-node-pool-context-expr-own-span pools call-id)
        [(Some _) (ast.ast-node-pool-context-expr-view-span pools call-id)]
        [(No) (ast.AstMaybeSourceSpan.No)])
        [(Some span) span]
        [(No)
          (match (& node)
            [(or (MacroExpansion inner _ _) (Call inner _))
              (compiler-comptime-call-span pools inner)]
            [_ (ast.AstSourceSpan 0 0 0 0)])]))))

;; When the invocation of macro `name-id` whose native row is at the span
;; `call-id` has in `path-id` ran native, note it at `span` in `framed-path-id`
;; too, where its expansion frame reports it.
(define (compiler-comptime-route-renote!
  [name-id : i64]
  [path-id : i64]
  [pools : (& pools ast.AstNodePoolContext)]
  [call-id : i64]
  [framed-path-id : i64]
  [span : ast.AstSourceSpan])
  (:cold) : unit
  (when
    (compiler-comptime-route-native?
      name-id
      path-id
      (compiler-comptime-call-span pools call-id))
    (compiler-comptime-journal-note!
      compiler-comptime-journal-native-kind
      name-id
      framed-path-id
      span)))

;; An expression macro's transformer sees its bare call, so its native row is
;; at the callee; renote it once its expansion `expanded` of call `call-id` is
;; framed at `span`.
(define (compiler-comptime-route-note-framed!
  [pools : (& pools ast.AstNodePoolContext)]
  [call-id : i64]
  [expanded : i64]
  [span : ast.AstSourceSpan])
  (:cold) : unit
  (match (ast.ast-node-pool-context-expr-get pools expanded)
    [(MacroExpansion _ provenance name-id)
      (let
        [path-id : i64 (ci.intern-composite-left-id-unchecked provenance)]
        (compiler-comptime-route-renote!
          name-id
          path-id
          pools
          call-id
          path-id
          span))]
    [_ unit]))

;: `expr-id` framed as the invocation of macro `macro-name-id` at `span`.
(define (compiler-comptime-frame
  [expr-id : i64]
  [provenance : i64]
  [macro-name-id : i64]
  [span : ast.AstSourceSpan])
  (:cold) : i64
  (let
    [framed : i64
      (ast.ast-expr-macro-expansion expr-id provenance macro-name-id)]
    (if (ast.ast-node-pool-compat-context-active?)
      (let
        [pools : ast.AstNodePoolContext
          (ast.ast-node-pool-compat-context-current)]
        (ast.ast-expr-source-view-with-pools pools framed span))
      (let
        [pools : ast.AstNodePoolContext
          (ast.ast-node-pool-context-capture-active)]
        [view : i64 (ast.ast-expr-source-view-with-pools pools framed span)]
        (unsafe
          (ast.ast-node-pool-context-install! pools))
        view))))

;: The name id of struct or enum `decl`, or -1.
(define (compiler-comptime-aggregate-name [decl : (& ast.AstDecl)])
  (:cold) : i64
  (match decl
    [(or (DefStruct _ name _ _ _) (DefStructLifetimes _ name _ _ _ _)
         (DefEnum _ name _ _) (DefEnumLifetimes _ name _ _ _))
      name]
    [_ -1]))

;; Note generated declaration `decl`, when it is a struct or enum, as the
;; invocation of macro `macro-name-id` at `span` with `provenance` generated
;; it.
(define (compiler-comptime-generated-note!
  [decl : (& ast.AstDecl)]
  [provenance : i64]
  [macro-name-id : i64]
  [span : ast.AstSourceSpan])
  (:cold) : unit
  (let
    [name : i64 (compiler-comptime-aggregate-name decl)]
    (when
      (>= name 0)
      (compiler-comptime-journal-note!
        compiler-comptime-journal-generated-kind
        name
        (compiler-comptime-frame
          (ast.ast-node-push (ast.AstExpr.Literal ast.AstLiteral.Unit))
          provenance
          macro-name-id
          span)
        (ast.AstSourceSpan 0 0 0 0)))))

;; Frame the noted frames of the structs and enums in generated `decls` with
;; an outer invocation.
(define (compiler-comptime-generated-reframe!
  [decls : (& ast.AstDeclList)]
  [provenance : i64]
  [macro-name-id : i64]
  [span : ast.AstSourceSpan])
  (:cold) : unit
  (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
    (let
      [name : i64
        (compiler-comptime-aggregate-name
          (& (ast.ast-decl-list-get decls index (ast.ast-decl-fallback))))]
      [row : i64 (- compiler-comptime-journal-row-count 1)]
      (while (and
        (>= row 0)
        (not
          (and
            (>= name 0)
            (=
              (compiler-comptime-journal-word row 0)
              compiler-comptime-journal-generated-kind)
            (= (compiler-comptime-journal-word row 1) name))))
        (set! row (- row 1)))
      (when
        (>= row 0)
        (compiler-comptime-journal-set-word!
          row
          2
          (compiler-comptime-frame
            (compiler-comptime-journal-word row 2)
            provenance
            macro-name-id
            span))))))