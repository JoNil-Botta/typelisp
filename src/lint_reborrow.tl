;;; redundant-reborrow: a default-on semantic lint that reports a call argument
;;; `(& r)` or `(&mut r)` whose operand `r` is already a reference of the
;;; needed kind, and offers to pass `r` itself.
;;;
;;; The lint parse lists each candidate: a direct argument of a call form with
;;; a named head that borrows a plain, undotted name with an inferred lifetime,
;;; outside any top-level form that holds a `(cfg` form (the name's type may
;;; differ on another target). The one checked typecheck then decides at each listed
;;; call: the call must be source code (or a source macro argument) of a
;;; declared function or a function value, which reborrow a `&mut` argument
;;; passed bare and weaken it where a `&` is expected, and the name must be a
;;; `&` (for `(& r)`) or `&mut` (for either) reference. Positions where a bare
;;; `&mut` moves (`let` initializers, builtins such as `tuple`) are never
;;; candidates.
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.hashmap)
(import stdlib.clone)
(import stdlib.str_cat_runtime as str_cat)
(import (hashmap.hashmap i64 i64) as position_index)
(import compiler_ast_types as ast)
(import compiler_diagnostic as cdiag)
(import compiler_intern as ci)
(import compiler_semantic_lint_facts as facts)
(import lint_core)
(import lint_manual_result)
(import source_text_core as source_text)
(import lex as lexer)
(import token)

(defstruct ReborrowCandidate
  (span ast.AstSourceSpan)
  ;; The packed start of the call the borrow is a direct argument of.
  (call i64)
  (name String)
  (mutable bool)
  ;; The borrow's source text holds no comment, so the edit drops none.
  (fixable bool))

(defstruct ReborrowScan
  (enabled bool)
  (candidates (__tl_dyn-array ReborrowCandidate)))

(clone.gen-clone ReborrowCandidate)

(clone.gen-clone ReborrowScan)

(define (reborrow-scan-disabled) : ReborrowScan
  (ReborrowScan false (__tl_make-array ReborrowCandidate 0)))

;; The scan is built in two walks of the file: the first counts candidates,
;; the second fills an array of exactly that length by index
;; (`__tl_array-push!` copies its whole array).
(defstruct ReborrowBuild
  (fill? bool)
  (scan ReborrowScan)
  (count i64)
  ;; The byte offset of each source line.
  (line-starts (__tl_dyn-array i64))
  ;; Whether each 1-based line lies in a top-level form that holds a `(cfg`
  ;; form, read from the file's tokens: the parsed program keeps only the
  ;; selected branch of a `cfg` form and no trace of the form itself.
  (cfg-lines (__tl_dyn-array bool)))

(define (reborrow-build
  [source : (& source str)]
  [fill? : bool]
  [count : i64]
  [cfg-lines : (__tl_dyn-array bool)]) : ReborrowBuild
  (ReborrowBuild
    fill?
    (if fill?
      (ReborrowScan true (__tl_make-array ReborrowCandidate count))
      (reborrow-scan-disabled))
    0
    (source_text.source-text-line-starts source)
    cfg-lines))

;; Mark the lines of every top-level form that holds a `(cfg ...)` form.
(define (reborrow-cfg-lines [source : (& source str)]) : (__tl_dyn-array bool)
  (let
    [lines : (__tl_dyn-array bool)
      (__tl_make-array
        bool
        (+ (array-length (source_text.source-text-line-starts source)) 2))]
    (when
      (string.contains source "(cfg")
      (match (lexer.spanned-result source)
        [(Ok toks)
          (let
            [depth : i64 0]
            [first : i64 0]
            [cfg? : bool false]
            [index : i64 0]
            (while (and
              (< index (array-length toks))
              (!= (lint_core.lint-token-tag-at (& toks) index) (token.tag-end)))
              (let
                [tag : i64 (lint_core.lint-token-tag-at (& toks) index)]
                (cond
                  [(lint_core.lint-token-open-tag? tag)
                    (when
                      (= depth 0)
                      (set! first (lint_core.lint-token-line-at (& toks) index))
                      (set! cfg? false))
                    (when
                      (and
                        (= tag (token.tag-lparen))
                        (string.eq
                          (lint_core.lint-token-name-at (& toks) (+ index 1))
                          "cfg"))
                      (set! cfg? true))
                    (+= depth 1)]
                  [(and (lint_core.lint-token-close-tag? tag) (> depth 0))
                    (-= depth 1)
                    (when
                      (and (= depth 0) cfg?)
                      (for [line
                        (iterator.range
                          first
                          (+ (lint_core.lint-token-line-at (& toks) index) 1))]
                        (when
                          (and (>= line 0) (< line (array-length lines)))
                          (set! (array-ref lines line) true))))]
                  [else unit]))
              (+= index 1)))]
        [(Err _) unit]))
    lines))

;; The byte offset of 1-based `line` and `col`, or -1.
(define (reborrow-offset
  [build : (& build ReborrowBuild)]
  [line : i64]
  [col : i64]) : i64
  (let
    [start : i64
      (source_text.source-text-line-start (& build.line-starts) line)]
    (if (or (< start 0) (<= col 0))
      -1
      (+ start (- col 1)))))

;; The name `(& name)` or `(&mut name)` borrows with an inferred lifetime, or
;; -1. Wrapper spans are looked through.
(define (reborrow-operand-name [id : i64]) : i64
  (match (ast.ast-node-get id)
    [(Spanned inner _) (reborrow-operand-name inner)]
    [(Borrow _ lifetime operand)
      (if (= lifetime ast.ast-borrow-lifetime-id-absent)
        (match (ast.ast-node-get operand)
          [(Spanned inner _)
            (match (ast.ast-node-get inner)
              [(Var name) name]
              [_ -1])]
          [(Var name) name]
          [_ -1])
        -1)]
    [_ -1]))

(define (reborrow-mutable? [id : i64]) : bool
  (match (ast.ast-node-get id)
    [(Spanned inner _) (reborrow-mutable? inner)]
    [(Borrow mutable _ _) mutable]
    [_ false]))

(define (reborrow-head-name? [id : i64]) : bool
  (match (ast.ast-node-get id)
    [(Spanned inner _) (reborrow-head-name? inner)]
    [(Var _) true]
    [_ false]))

(define (reborrow-scan-call!
  [build : (&mut build ReborrowBuild)]
  [source : (& source str)]
  [call : ast.AstSourceSpan]
  [head : i64]
  [args : (& args ast.AstExprList)]) : unit
  (when
    (reborrow-head-name? head)
    (for [index (iterator.range 0 args.len)]
      (let
        [arg : i64 (ast.ast-expr-list-get args index 0)]
        [name : i64 (reborrow-operand-name arg)]
        (when
          (and (>= name 0) (not (string.contains (ci.intern-str name) ".")))
          (let
            [span : ast.AstSourceSpan
              (lint_manual_result.manual-result-span arg)]
            [at : i64
              (reborrow-offset
                build
                (ast.ast-source-span-start-line span)
                (ast.ast-source-span-start-col span))]
            [last : i64
              (reborrow-offset
                build
                (ast.ast-source-span-end-line span)
                (ast.ast-source-span-end-col span))]
            (when
              (and
                (>= at 0)
                (>= last at)
                (< last (string.string-length source))
                (not
                  (array-ref
                    build.cfg-lines
                    (ast.ast-source-span-start-line span))))
              (when
                build.fill?
                (set!
                  (array-ref build.scan.candidates build.count)
                  (ReborrowCandidate
                    span
                    (reborrow-pack (& call))
                    (string.copy (ci.intern-str name))
                    (reborrow-mutable? arg)
                    (not
                      (string.contains
                        (& (string.substring source at (+ (- last at) 1)))
                        ";")))))
              (set! build.count (+ build.count 1)))))))))

(define (reborrow-scan-expr!
  [build : (&mut build ReborrowBuild)]
  [source : (& source str)]
  [node-id : i64]) : unit
  (match (ast.ast-node-get node-id)
    [(or (Quote _) (Quasiquote _)) unit]
    ;; A call's source span is on its `Spanned` wrapper.
    [(Spanned inner span)
      (match (ast.ast-node-get inner)
        [(Call head args)
          (when
            (> (ast.ast-source-span-start-line span) 0)
            (reborrow-scan-call! build source span head (& args)))
          (reborrow-scan-children! build source inner)]
        [_ (reborrow-scan-children! build source node-id)])]
    [_ (reborrow-scan-children! build source node-id)]))

(define (reborrow-scan-children!
  [build : (&mut build ReborrowBuild)]
  [source : (& source str)]
  [node-id : i64]) : unit
  (let
    [children : ast.AstExprList
      (ast.ast-expr-child-ids (ast.ast-node-get node-id))]
    (for [index (iterator.range 0 children.len)]
      (reborrow-scan-expr!
        build
        source
        (ast.ast-expr-list-get (& children) index 0)))))

(define (reborrow-scan-decl!
  [build : (&mut build ReborrowBuild)]
  [source : (& source str)]
  [decl : (& decl ast.AstDecl)]) : unit
  (match decl
    [(or (Def _ _ _ body) (DefFn _ _ _ _ body _) (Test _ body _ _))
      (reborrow-scan-expr! build source body)]
    [(Unsafe inner) (reborrow-scan-decl! build source (& (deref inner)))]
    [(ModuleBody _ items) (reborrow-scan-decls! build source (& (deref items)))]
    [_ unit]))

(define (reborrow-scan-decls!
  [build : (&mut build ReborrowBuild)]
  [source : (& source str)]
  [decls : (& decls ast.AstDeclList)]) : unit
  (for [index (iterator.range decls.offset (+ decls.offset decls.len))]
    (reborrow-scan-decl! build source (& (array-ref decls.slots index)))))

(define (reborrow-scan-walk!
  [build : (&mut build ReborrowBuild)]
  [source : (& source str)]
  [program : (& program ast.AstProgram)]) : unit
  (match program
    [(Program decls-box)
      (reborrow-scan-decls! build source (& (deref decls-box)))]))

(define (reborrow-scan-build
  [source : (& source str)]
  [program : (& program ast.AstProgram)]
  [cfg-lines : (__tl_dyn-array bool)]) : ReborrowScan
  (let
    [counts : ReborrowBuild (reborrow-build source false 0 cfg-lines)]
    (reborrow-scan-walk! (&mut counts) source program)
    (let
      [build : ReborrowBuild
        (reborrow-build source true counts.count counts.cfg-lines)]
      (reborrow-scan-walk! (&mut build) source program)
      build.scan)))

;; Collect the candidate borrows of one parsed file. Called only when the rule
;; is enabled, before the lint parse's pools are cleared for the check. The
;; walk runs in a scratch arena, so only the compact scan outlives it; the
;; tokens for `cfg` are read before it, since the lexer keeps its buffer.
(define (reborrow-scan-program
  [source : (& source str)]
  [program : (& program ast.AstProgram)]) : ReborrowScan
  (let
    [cfg-lines : (__tl_dyn-array bool) (reborrow-cfg-lines source)]
    (with-scratch (reborrow-scan-build source program cfg-lines))))

(define (reborrow-pack [span : (& ast.AstSourceSpan)]) : i64
  (lint_manual_result.manual-result-pack span.start-line span.start-col))

;; The sorted, distinct packed start positions of the candidates' calls.
(define (reborrow-positions [scan : (& scan ReborrowScan)]) : (__tl_dyn-array
    i64)
  (let
    [count : i64 (array-length scan.candidates)]
    [sorted : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    (for [index (iterator.range 0 count)]
      (set! (array-ref sorted index) (array-ref scan.candidates index).call))
    ;; Candidates arrive in walk order, which is nearly source order.
    (for [index (iterator.range 1 count)]
      (let
        [value : i64 (array-ref sorted index)]
        [at : i64 index]
        (while (and (> at 0) (> (array-ref sorted (- at 1)) value))
          (set! (array-ref sorted at) (array-ref sorted (- at 1)))
          (-= at 1))
        (set! (array-ref sorted at) value)))
    (let
      [distinct : i64 0]
      (for [index (iterator.range 0 count)]
        (when
          (or
            (= index 0)
            (!= (array-ref sorted index) (array-ref sorted (- distinct 1))))
          (set! (array-ref sorted distinct) (array-ref sorted index))
          (+= distinct 1)))
      (let
        [out : (__tl_dyn-array i64) (__tl_make-array i64 distinct)]
        (for [index (iterator.range 0 distinct)]
          (set! (array-ref out index) (array-ref sorted index)))
        out))))

(define (reborrow-finding
  [candidate : (& ReborrowCandidate)]
  [source-mutable : bool]) : lint_core.LintFinding
  (let
    [span : ast.AstSourceSpan
      (ast.AstSourceSpan
        candidate.span.start-line
        candidate.span.start-col
        candidate.span.end-line
        candidate.span.end-col)]
    (lint_core.lint-finding-new
      ""
      (str_cat.str-cat
        "redundant reborrow: `"
        (string.copy (& candidate.name))
        "` is already "
        (if source-mutable
          "a `&mut`"
          "a `&`")
        " reference; pass it directly")
      (lint_core.lint-rule-redundant-reborrow-id)
      0
      span
      (if (not candidate.fixable)
        (lint_core.LintFixUnavailable
          "comment-in-replaced-region"
          "the borrow holds a comment; remove it by hand")
        (lint_core.LintFixAvailable
          (cdiag.compiler-diagnostic-fix-new
            (str_cat.str-cat "pass " (string.copy (& candidate.name)))
            CompilerDiagnosticMachineApplicable
            (cdiag.CompilerDiagnosticTextEditSeq
              (__tl_make-array
                (cdiag.compiler-diagnostic-text-edit-new
                  (cdiag.CompilerDiagnosticSpan
                    ""
                    (ast.ast-source-span-start-line span)
                    (ast.ast-source-span-start-col span)
                    (ast.ast-source-span-end-line span)
                    (+ (ast.ast-source-span-end-col span) 1))
                  (string.copy (& candidate.name))))
              1)))))))

;; Add a finding for every candidate that every check of it found redundant
;; with the same reference kind. A borrow may be checked more than once, as in
;; a generic body or a macro argument, and any dissenting check keeps it.
(define (reborrow-collect
  [snapshot : (& snapshot facts.CompilerSemanticFacts)]
  [scan : (& scan ReborrowScan)]
  [findings : lint_core.LintFindings]) : lint_core.LintFindings
  (let
    [count : i64 (facts.compiler-semantic-facts-reborrow-count snapshot)]
    (if (or (= count 0) (= (array-length scan.candidates) 0))
      findings
      (let
        [index : position_index.Map
          (position_index.with-capacity (* 2 (array-length scan.candidates)))]
        ;; Per candidate: -1 unchecked, 0 or 1 redundant from a `&` or a
        ;; `&mut` in every check so far, 2 kept by some check.
        [verdict : (__tl_dyn-array i64)
          (__tl_make-array i64 (array-length scan.candidates))]
        [out : lint_core.LintFindings findings]
        (for [candidate (iterator.range 0 (array-length scan.candidates))]
          (set! (array-ref verdict candidate) -1)
          (position_index.insert-ref!
            (&mut index)
            (reborrow-pack (& (array-ref scan.candidates candidate).span))
            candidate))
        (for [fact-index (iterator.range 0 count)]
          (let
            [fact : facts.CompilerSemanticReborrowFact
              (facts.compiler-semantic-facts-reborrow-at snapshot fact-index)]
            [candidate : i64
              (position_index.get-value-or
                (& index)
                (reborrow-pack (& fact.span))
                -1)]
            (when
              (>= candidate 0)
              (let
                [kind : i64
                  (if fact.source-mutable
                    1
                    0)]
                [prior : i64 (array-ref verdict candidate)]
                (set!
                  (array-ref verdict candidate)
                  (if (and fact.redundant (or (= prior -1) (= prior kind)))
                    kind
                    2))))))
        (for [candidate (iterator.range 0 (array-length scan.candidates))]
          (let
            [kind : i64 (array-ref verdict candidate)]
            (when
              (or (= kind 0) (= kind 1))
              (set!
                out
                (lint_core.lint-findings-add
                  (reborrow-finding
                    (& (array-ref scan.candidates candidate))
                    (= kind 1))
                  out)))))
        out))))