;;; manual-result-propagation: an opt-in semantic lint that reports the exact
;;; manual Result pass-through `match` shape that `(try ...)` expresses.
;;;
;;; The lint parse supplies the syntactic shape; every semantic clause comes
;;; from the one checked typecheck's fact snapshot, joined by source span:
;;; carrier identity and compatibility from the shared `tc-try-query`, the
;;; constructor's resolved enum, early-exit legality, provenance, value use,
;;; and reliability. The recorder stays in its must-use-only mode and records
;;; full facts only inside the candidate match ranges. Rejected candidates are
;;; counted by category for the inventory summary; they are never findings.
;;;
;;; A finding's machine-applicable fix keeps the operand and the success arm's
;;; body byte for byte and replaces only the scaffold around them: the match
;;; becomes `(try operand)` when the success arm returns its bare binder, else
;;; `(let [binder (try operand)] body)`. The binder scopes over exactly the same
;;; body, the operand still runs once before it, and `tc-try-query` admits only
;;; an enclosing residual payload type equal to the operand's, so `try`
;;; returns the very residual the arm rebuilt. A fix is withheld, with a stable
;;; reason, for a macro argument, a residual arm written first, a comment in
;;; the removed scaffold, a top-level form holding `(cfg ...)`, a multi-form
;;; success arm, or parts without an exact source span.
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.io)
(import stdlib.hashmap)
(import stdlib.str_cat_runtime as str_cat)
(import (hashmap.hashmap (Tuple i64 i64) i64) as span_index)
(import compiler_ast_types as ast)
(import compiler_diagnostic as cdiag)
(import compiler_intern as ci)
(import compiler_semantic_lint_facts as facts)
(import lint_core)
(import source_text_core as source_text)

(defenum ManualResultBinder
  (Plain String)
  (Wildcard)
  (Other))

;; One arm. A pass-through arm's body is `(W x)` or `(return (W x))` with `x` a
;; variable; `own-binder` holds when `x` is spelled as the arm's own single
;; binder. `bare-binder` holds when the body is exactly that binder. `pattern`
;; and `body` locate the arm's parts; `body` has no span (line 0) unless the
;; body is a single form with a source span of its own.
(defstruct ManualResultArm
  (variant String)
  (binder ManualResultBinder)
  (bare-binder bool)
  (pattern ast.AstSourceSpan)
  (body ast.AstSourceSpan)
  (pass-through bool)
  (own-binder bool)
  (constructor String)
  (call ast.AstSourceSpan)
  (callee ast.AstSourceSpan)
  (argument ast.AstSourceSpan)
  (explicit-return bool))

(defstruct ManualResultCandidate
  (span ast.AstSourceSpan)
  (scrutinee ast.AstSourceSpan)
  (arm-count i64)
  ;; The match is in its function's tail: a let body, the last form of a
  ;; begin, an if branch, or a match arm of a tail form.
  (tail bool)
  (first ManualResultArm)
  (second ManualResultArm)
  ;; Why the source rules out the fix, read with the success arm first, or
  ;; empty when they admit it.
  (fix-block String)
  ;; The success body is itself a `(let ...)` form: the fix binds the success
  ;; value as that let's first binding instead of nesting a let around it.
  (merge-let bool))

(defstruct ManualResultScan
  (enabled bool)
  (candidates (__tl_dyn-array ManualResultCandidate)))

;; A candidate's verdict: accepted, or one rejection category. An accepted
;; candidate records whether the match is ordinary source (not a macro
;; argument) and whether its success arm comes first.
(defenum ManualResultVerdict
  (Accepted bool bool)
  (ExtraArms)
  (MissingFact)
  (MacroGenerated)
  (Unreliable)
  (EarlyExitForbidden)
  (Incompatible)
  (OptionCarrier)
  (VariantMismatch)
  (TransformedResidual)
  (WildcardPayload)
  (SuccessShape)
  (ResidualConstructor)
  (BinderMismatch)
  (NotReturned))

;; The summary position of a rejection category, or -1 when accepted.
(define (manual-result-category-index [verdict : (& ManualResultVerdict)]) : i64
  (match verdict
    [(Accepted _ _) -1]
    [(ExtraArms) 0]
    [(MissingFact) 1]
    [(MacroGenerated) 2]
    [(Unreliable) 3]
    [(EarlyExitForbidden) 4]
    [(Incompatible) 5]
    [(OptionCarrier) 6]
    [(VariantMismatch) 7]
    [(TransformedResidual) 8]
    [(WildcardPayload) 9]
    [(SuccessShape) 10]
    [(ResidualConstructor) 11]
    [(BinderMismatch) 12]
    [(NotReturned) 13]))

;; A verdict as one number: its rejection category, or for an accepted
;; candidate -1 (source, success arm first), -2 (macro argument, success arm
;; first), -3 (source, residual arm first), or -4.
(define (manual-result-verdict-code [verdict : (& ManualResultVerdict)]) : i64
  (match verdict
    [(Accepted source-owned success-first)
      (-
        (-
          0
          (if source-owned
            1
            2))
        (if success-first
          0
          2))]
    [_ (manual-result-category-index verdict)]))

;; Rejection category names, in the fixed order of the summary line.
(define manual-result-category-names : (__tl_dyn-array String)
  (__tl_make-array
    "extra-arms"
    "missing-fact"
    "macro-generated"
    "unreliable"
    "early-exit-forbidden"
    "incompatible"
    "option-carrier"
    "variant-mismatch"
    "transformed-residual"
    "wildcard-payload"
    "success-shape"
    "residual-constructor"
    "binder-mismatch"
    "not-returned"))
(define manual-result-category-count : i64
  14)
(define manual-result-rejections : (__tl_dyn-array i64)
  (__tl_make-array i64 14))
(define manual-result-candidate-total : i64
  0)
(define manual-result-finding-total : i64
  0)
(define manual-result-file-total : i64
  0)
(define manual-result-summary-active : bool
  false)

(define (manual-result-reset-summary!) : unit
  (set! manual-result-summary-active false)
  (set! manual-result-candidate-total 0)
  (set! manual-result-finding-total 0)
  (set! manual-result-file-total 0)
  (for [index (iterator.range 0 manual-result-category-count)]
    (set! (array-ref manual-result-rejections index) 0)))

;; One deterministic line: totals, then every category in fixed order.
(define (manual-result-summary-line) : String
  (let
    [line : String
      (str_cat.str-cat
        "manual-result-propagation: files "
        (string.int->string manual-result-file-total)
        " candidates "
        (string.int->string manual-result-candidate-total)
        " findings "
        (string.int->string manual-result-finding-total))]
    (for [index (iterator.range 0 manual-result-category-count)]
      (set!
        line
        (str_cat.str-cat
          line
          " "
          (string.copy (& (array-ref manual-result-category-names index)))
          " "
          (string.int->string (array-ref manual-result-rejections index)))))
    line))

(define (manual-result-finish-summary!) : unit
  (when
    manual-result-summary-active
    (io.print-error (str_cat.str-cat (manual-result-summary-line) "\n")))
  (manual-result-reset-summary!))

(define (manual-result-scan-disabled) : ManualResultScan
  (ManualResultScan false (__tl_make-array ManualResultCandidate 0)))

(define (manual-result-no-span) : ast.AstSourceSpan
  (ast.ast-source-span 0 0 0 0))

(define (manual-result-own-span [id : i64]) : ast.AstSourceSpan
  (match (ast.ast-expr-view-span id)
    [(No) (manual-result-no-span)]
    [(Some span) span]))

;; The span of the innermost `Spanned` wrapper of `id`: a match-arm body is
;; wrapped once more with its arm's pattern location.
(define (manual-result-span [id : i64]) : ast.AstSourceSpan
  (match (ast.ast-node-get id)
    [(ast.AstExpr.Spanned inner _)
      (match (ast.ast-node-get inner)
        [(ast.AstExpr.Spanned _ _) (manual-result-span inner)]
        [_ (manual-result-own-span id)])]
    [_ (manual-result-own-span id)]))

;; The span of a match arm's body `id`, which is wrapped in its pattern's span:
;; the body's own span, or none when the body has no span of its own or is
;; several forms (an implicit `begin`).
(define (manual-result-body-span [id : i64]) : ast.AstSourceSpan
  (match (ast.ast-node-get id)
    [(ast.AstExpr.Spanned inner _)
      (match (ast.ast-node-get inner)
        [(ast.AstExpr.Spanned _ _)
          (match (manual-result-unspan inner)
            [(ast.AstExpr.Begin _) (manual-result-no-span)]
            [_ (manual-result-span inner)])]
        [_ (manual-result-no-span)])]
    [_ (manual-result-no-span)]))

;; The variant spelling after any enum or module qualifier.
(define (manual-result-last-segment [text : (& text str)]) : String
  (let
    [start : i64 0]
    (for [index (iterator.range 0 (string.string-length text))]
      (when (= (string.string-ref text index) '.') (set! start (+ index 1))))
    (string.substring text start (- (string.string-length text) start))))

(define (manual-result-unspan [id : i64]) : ast.AstExpr
  (ast.ast-expr-unspan (& (ast.ast-node-get id))))

(define (manual-result-payload-binder [subs : (& ast.AstPatternList)]) : ManualResultBinder
  (if (= subs.len 1)
    (match (& (array-ref subs.slots 0))
      [(or (ast.AstPattern.Binding name)
           (ast.AstPattern.Var name (ast.AstMaybeType.No)))
        (ManualResultBinder.Plain (string.copy (ci.intern-str name)))]
      [(ast.AstPattern.Wildcard) ManualResultBinder.Wildcard]
      [_ ManualResultBinder.Other])
    ManualResultBinder.Other))

(define (manual-result-binder [pattern : (& ast.AstPattern)]) : ManualResultBinder
  (match pattern
    [(ast.AstPattern.Variant _ items)
      (manual-result-payload-binder (& (deref items)))]
    [_ ManualResultBinder.Other]))

(define (manual-result-variant [pattern : (& ast.AstPattern)]) : String
  (match pattern
    [(ast.AstPattern.Variant name _)
      (manual-result-last-segment (ci.intern-str name))]
    [_ ""]))

;; `(W x)` where `x` is a variable; records whether it is `binder`.
(define (manual-result-reconstruction
  [call-id : i64]
  [binder : (& binder str)]
  [explicit-return : bool]
  [arm : (&mut ManualResultArm)]) : bool
  (match (manual-result-unspan call-id)
    [(ast.AstExpr.Call callee args)
      (match (manual-result-unspan callee)
        [(ast.AstExpr.Var name)
          (if (= args.len 1)
            (let
              [argument : i64 (ast.ast-expr-list-get (& args) 0 -1)]
              (match (manual-result-unspan argument)
                [(ast.AstExpr.Var value)
                  (set! arm.pass-through true)
                  (set! arm.own-binder (string.eq (ci.intern-str value) binder))
                  (set!
                    arm.constructor
                    (manual-result-last-segment (ci.intern-str name)))
                  (set! arm.call (manual-result-span call-id))
                  (set! arm.callee (manual-result-span callee))
                  (set! arm.argument (manual-result-span argument))
                  (set! arm.explicit-return explicit-return)
                  true]
                [_ false]))
            false)]
        [_ false])]
    [_ false]))

(define (manual-result-arm [arms : (& ast.AstMatchArmList)] [index : i64]) : ManualResultArm
  (match (ast.ast-match-arm-list-get arms index (ast.ast-match-arm-fallback))
    [(Arm pattern body)
      (let
        [arm : ManualResultArm
          (ManualResultArm
            (manual-result-variant (& pattern))
            (manual-result-binder (& pattern))
            false
            (manual-result-own-span body)
            (manual-result-body-span body)
            false
            false
            ""
            (manual-result-no-span)
            (manual-result-no-span)
            (manual-result-no-span)
            false)]
        [binder : String
          (match (& arm.binder)
            [(Plain name) (string.copy name)]
            [_ ""])]
        (when
          (not (string.eq (& binder) ""))
          (set!
            arm.bare-binder
            (match (manual-result-unspan body)
              [(ast.AstExpr.Var name)
                (string.eq (ci.intern-str name) (& binder))]
              [_ false]))
          (let
            [direct : bool
              (manual-result-reconstruction body (& binder) false (&mut arm))]
            [_returned : bool
              (and
                (not direct)
                (match (manual-result-unspan body)
                  [(ast.AstExpr.Return inner)
                    (manual-result-reconstruction
                      inner
                      (& binder)
                      true
                      (&mut arm))]
                  [_ false]))]
            unit))
        arm)]))

;; The scan is built in two walks of the file: the first, in a scratch arena,
;; only counts the candidates; the second fills an array of exactly that
;; length by index (`__tl_array-push!` copies its whole array). `count` is the
;; number of candidates so far.
(defstruct ManualResultBuild
  (fill? bool)
  (scan ManualResultScan)
  (count i64))

(define (manual-result-scan-add!
  [build : (&mut ManualResultBuild)]
  [candidate : ManualResultCandidate]) : unit
  (when
    build.fill?
    (set! (array-ref build.scan.candidates build.count) candidate))
  (set! build.count (+ build.count 1)))

;; A candidate is any match with at least two arms and a pass-through arm.
(define (manual-result-scan-match!
  [build : (&mut ManualResultBuild)]
  [id : i64]
  [tail? : bool]
  [scrutinee : i64]
  [arms : (& ast.AstMatchArmList)]) : unit
  (when
    (>= arms.len 2)
    (let
      [first : ManualResultArm (manual-result-arm arms 0)]
      [second : ManualResultArm (manual-result-arm arms 1)]
      [pass-through : bool (or first.pass-through second.pass-through)]
      (for [index (iterator.range 2 arms.len)]
        (when
          (manual-result-arm arms index).pass-through
          (set! pass-through true)))
      (when
        pass-through
        (manual-result-scan-add!
          build
          (ManualResultCandidate
            (manual-result-span id)
            (manual-result-span scrutinee)
            arms.len
            tail?
            first
            second
            ""
            false))))))

(define (manual-result-tail-child? [expr : (& ast.AstExpr)] [child : i64]) : bool
  (match expr
    [(ast.AstExpr.Spanned inner _) (= child inner)]
    [(ast.AstExpr.Let let-box)
      (match (& (deref let-box))
        [(Let _ body) (= child body)])]
    [(ast.AstExpr.Begin items)
      (= child (ast.ast-expr-list-get items (- items.len 1) -1))]
    [(ast.AstExpr.If _ then-branch else-branch)
      (or (= child then-branch) (= child else-branch))]
    [(ast.AstExpr.Match match-box)
      (match (& (deref match-box))
        [(Match scrutinee _) (!= child scrutinee)])]
    [_ false]))

(define (manual-result-scan-expr!
  [build : (&mut ManualResultBuild)]
  [id : i64]
  [tail? : bool]) : unit
  (when
    (>= id 0)
    (let
      [node : ast.AstExpr (ast.ast-node-get id)]
      ;; Each source match is visited once, through the `Spanned` wrapper
      ;; directly around it: an arm body holds a second wrapper (the pattern's
      ;; span) around that one, which must not see the match again.
      (match (& node)
        [(ast.AstExpr.Spanned inner _)
          (match (ast.ast-node-get inner)
            [(ast.AstExpr.Match match-box)
              (match (__tl-box-place match-box)
                [(Match scrutinee arms)
                  (manual-result-scan-match! build id tail? scrutinee (& arms))])]
            [_ unit])]
        [_ unit])
      (let
        [children : ast.AstExprList
          (ast.ast-expr-child-ids (ast.ast-node-get id))]
        (for [index (iterator.range 0 children.len)]
          (let
            [child : i64 (ast.ast-expr-list-get (& children) index -1)]
            (manual-result-scan-expr!
              build
              child
              (match (manual-result-unspan id)
                ;; A lambda body is the tail of the lambda's own return.
                [(ast.AstExpr.Lambda lambda-box)
                  (match (__tl-box-place lambda-box)
                    [(Lambda _ _ body) (= child body)])]
                [_ (and tail? (manual-result-tail-child? (& node) child))]))))))))

(define (manual-result-scan-decl!
  [build : (&mut ManualResultBuild)]
  [decl : (& ast.AstDecl)]) : unit
  (match decl
    [(ast.AstDecl.DefFn _ _ _ _ body _)
      (manual-result-scan-expr! build body true)]
    [(ast.AstDecl.Def _ _ _ init) (manual-result-scan-expr! build init false)]
    [(ast.AstDecl.Test _ body _ _) (manual-result-scan-expr! build body true)]
    [(ast.AstDecl.ModuleBody _ items)
      (manual-result-scan-decls! build (& (deref items)))]
    [(ast.AstDecl.Unsafe inner)
      (manual-result-scan-decl! build (& (deref inner)))]
    [_ unit]))

(define (manual-result-scan-decls!
  [build : (&mut ManualResultBuild)]
  [decls : (& ast.AstDeclList)]) : unit
  (for [index (iterator.range decls.offset (+ decls.offset decls.len))]
    (manual-result-scan-decl! build (& (array-ref decls.slots index)))))

;; Walk one parsed file for its candidate matches.
(define (manual-result-scan-walk!
  [build : (&mut ManualResultBuild)]
  [program : (& ast.AstProgram)]) : unit
  (match program
    [(Program decls-box)
      (manual-result-scan-decls! build (& (deref decls-box)))]))

(define (manual-result-scan-count [program : (& ast.AstProgram)]) : i64
  (let
    [build : ManualResultBuild
      (ManualResultBuild false (manual-result-scan-disabled) 0)]
    (manual-result-scan-walk! (&mut build) program)
    build.count))

;; Collect the syntactic candidates of one parsed file and read each one's
;; fix blocker from `source`. Called only when the rule is enabled, before the
;; lint parse's pools are cleared for the check.
(define (manual-result-scan-program
  [source : (& source str)]
  [program : (& ast.AstProgram)]) : ManualResultScan
  (let
    [_active : unit (set! manual-result-summary-active true)]
    ;; The tokens for `cfg` are read before the walks, as for the reborrow
    ;; scan: the lexer keeps its buffer.
    [cfg-lines : (__tl_dyn-array bool) (lint_core.lint-cfg-lines source)]
    [line-starts : (__tl_dyn-array i64)
      (source_text.source-text-line-starts source)]
    [count : i64 (with-scratch (manual-result-scan-count program))]
    [build : ManualResultBuild
      (ManualResultBuild
        true
        (ManualResultScan true (__tl_make-array ManualResultCandidate count))
        0)]
    (manual-result-scan-walk! (&mut build) program)
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref build.scan.candidates index).fix-block
        (manual-result-fix-block
          source
          (& line-starts)
          (& cfg-lines)
          (& (array-ref build.scan.candidates index))))
      (set!
        (array-ref build.scan.candidates index).merge-let
        (manual-result-let-body?
          source
          (& line-starts)
          (& (array-ref build.scan.candidates index)))))
    build.scan))

;; The success arm's body is written as `(let` and a blank, so a let form
;; whose sequential bindings may take the success binder first.
(define (manual-result-let-body?
  [source : (& source str)]
  [line-starts : (& line-starts (__tl_dyn-array i64))]
  [candidate : (& candidate ManualResultCandidate)]) : bool
  (let
    [success : (& candidate ManualResultArm) (& candidate.first)]
    [at : i64 (manual-result-start-offset line-starts (& success.body))]
    (and
      (not success.bare-binder)
      (> (cast success.body.start-line : i64) 0)
      (>= at 0)
      (< (+ at 4) (string.string-length source))
      (string.eq (& (string.substring source at 4)) "(let")
      (let
        [next : char (string.string-ref source (+ at 4))]
        (or (= next ' ') (= next '\n') (= next '\r') (= next '\t'))))))

;; The byte offset of 1-based `line` and `col`, or -1.
(define (manual-result-offset
  [line-starts : (& line-starts (__tl_dyn-array i64))]
  [line : i64]
  [col : i64]) : i64
  (let
    [start : i64 (source_text.source-text-line-start line-starts line)]
    (if (or (< start 0) (<= col 0))
      -1
      (+ start (- col 1)))))

(define (manual-result-start-offset
  [line-starts : (& line-starts (__tl_dyn-array i64))]
  [span : (& ast.AstSourceSpan)]) : i64
  (manual-result-offset
    line-starts
    (cast span.start-line : i64)
    (cast span.start-col : i64)))

;; The offset of a span's last byte.
(define (manual-result-end-offset
  [line-starts : (& line-starts (__tl_dyn-array i64))]
  [span : (& ast.AstSourceSpan)]) : i64
  (manual-result-offset
    line-starts
    (cast span.end-line : i64)
    (cast span.end-col : i64)))

;; Whether `source[start, end)` holds a comment.
(define (manual-result-comment?
  [source : (& source str)]
  [start : i64]
  [end : i64]) : bool
  (string.contains (& (string.substring source start (- end start))) ";"))

;; Why the source rules out the fix of `candidate`, read with its first arm as
;; the success arm (a residual arm written first withholds the fix anyway), or
;; empty. The removed scaffold is everything of the match outside the operand
;; and, for a continuation, the success arm's body; it must lie in order
;; around them and hold no comment.
(define (manual-result-fix-block
  [source : (& source str)]
  [line-starts : (& line-starts (__tl_dyn-array i64))]
  [cfg-lines : (& cfg-lines (__tl_dyn-array bool))]
  [candidate : (& candidate ManualResultCandidate)]) : String
  (let
    [success : (& candidate ManualResultArm) (& candidate.first)]
    [continuation? : bool (not success.bare-binder)]
    [start : i64 (manual-result-start-offset line-starts (& candidate.span))]
    [last : i64 (manual-result-end-offset line-starts (& candidate.span))]
    [operand-start : i64
      (manual-result-start-offset line-starts (& candidate.scrutinee))]
    [operand-last : i64
      (manual-result-end-offset line-starts (& candidate.scrutinee))]
    [pattern-last : i64
      (manual-result-end-offset line-starts (& success.pattern))]
    [body-start : i64
      (if continuation?
        (manual-result-start-offset line-starts (& success.body))
        last)]
    [body-last : i64
      (if continuation?
        (manual-result-end-offset line-starts (& success.body))
        (- last 1))]
    [line : i64 (cast candidate.span.start-line : i64)]
    (cond
      [(and
          (> line 0)
          (< line (array-length (deref cfg-lines)))
          (array-ref (deref cfg-lines) line))
        "target-dependent"]
      [(and
          continuation?
          (= (cast success.body.start-line : i64) 0)
          (> (cast success.pattern.start-line : i64) 0))
        "multi-form-arm"]
      [(not
          (and
            (>= start 0)
            (< start operand-start)
            (<= operand-start operand-last)
            (< operand-last pattern-last)
            (< pattern-last body-start)
            (<= body-start (+ body-last 1))
            (< body-last last)
            (< last (string.string-length source))))
        "noncontiguous-source"]
      [(or
          (manual-result-comment? source start operand-start)
          (manual-result-comment? source (+ operand-last 1) body-start)
          (manual-result-comment? source (+ body-last 1) (+ last 1)))
        "unmappable-trivia"]
      [else ""])))

;; The candidate matches as sorted, disjoint packed source ranges `[start end
;; ...]`. The semantic recorder records every expression starting inside one,
;; so the snapshot describes the candidates without recording the whole file.
;; The scan adds candidates in preorder over source-ordered children, so their
;; starts are already sorted and a nested match lies inside its parent's range.
;; An out-of-order start could only lose facts (the candidate is then rejected
;; as missing-fact); it never adds a finding.
(define (manual-result-ranges [scan : (& ManualResultScan)]) : (__tl_dyn-array
    i64)
  (let
    [empty : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    [ranges : (__tl_dyn-array i64)
      (__tl_make-array i64 (manual-result-ranges-fill! scan false (&mut empty)))]
    (manual-result-ranges-fill! scan true (&mut ranges))
    ranges))

;; Merge the candidates' ranges into `ranges` when `fill?`, else only count
;; them; returns the merged length. `manual-result-ranges` calls it twice to
;; fill an array of exactly that length (`__tl_array-push!` copies its array).
(define (manual-result-ranges-fill!
  [scan : (& ManualResultScan)]
  [fill? : bool]
  [ranges : (&mut ranges (__tl_dyn-array i64))]) : i64
  (let
    [length : i64 0]
    [previous-end : i64 0]
    (for [candidate (iterator.range 0 (array-length scan.candidates))]
      (let
        [span : ast.AstSourceSpan
          (manual-result-slot-span (& (array-ref scan.candidates candidate)) 0)]
        [start : i64 (manual-result-pack span.start-line span.start-col)]
        [end : i64 (manual-result-pack span.end-line span.end-col)]
        (when
          (> span.start-line 0)
          (if (and (> length 0) (<= start previous-end))
            (when (> end previous-end) (set! previous-end end))
            (begin
              (when fill? (set! (array-ref ranges length) start))
              (+= length 2)
              (set! previous-end end)))
          (when fill? (set! (array-ref ranges (- length 1)) previous-end)))))
    length))

;; Span join keys: each candidate needs eight facts.
(define manual-result-slots : i64
  8)

(define (manual-result-pack [line : i32] [col : i32]) : i64
  (+ (* (cast line : i64) 1048576) (cast col : i64)))

(define (manual-result-key [span : ast.AstSourceSpan]) : (Tuple i64 i64)
  (tuple
    (manual-result-pack span.start-line span.start-col)
    (manual-result-pack span.end-line span.end-col)))

(define (manual-result-slot-span
  [candidate : (& ManualResultCandidate)]
  [slot : i64]) : ast.AstSourceSpan
  (cond
    [(= slot 0) candidate.span]
    [(= slot 1) candidate.scrutinee]
    [(= slot 2) candidate.first.call]
    [(= slot 3) candidate.first.argument]
    [(= slot 4) candidate.first.callee]
    [(= slot 5) candidate.second.call]
    [(= slot 6) candidate.second.argument]
    [else candidate.second.callee]))

;; Several facts can share one source span (a source owner and its wrapper,
;; or a callee and a macro invocation). Prefer the record that carries the
;; requested semantic fact: a try query, then a resolved identity.
(define (manual-result-fact-score
  [fact : (& facts.CompilerSemanticExpressionFact)]) : i64
  (+
    1
    (match (& fact.try-fact)
      [(NotTry) 0]
      [_ 2])
    (match (& fact.resolved-value.kind)
      [(None) 0]
      [_ 1])))

;; The fact index for every candidate slot, or -1. Facts are cloned only in
;; a scratch arena; the result is plain indices.
(define (manual-result-fact-indices
  [snapshot : (& facts.CompilerSemanticFacts)]
  [path : (& str)]
  [scan : (& ManualResultScan)]) : (__tl_dyn-array i64)
  (with-scratch
    (let
      [slot-count : i64 (* manual-result-slots (array-length scan.candidates))]
      [best : (__tl_dyn-array i64) (__tl_make-array i64 slot-count)]
      [scores : (__tl_dyn-array i64) (__tl_make-array i64 slot-count)]
      [chain : (__tl_dyn-array i64) (__tl_make-array i64 slot-count)]
      [heads : span_index.Map (span_index.with-capacity (+ 16 slot-count))]
      (for [slot (iterator.range 0 slot-count)]
        (set! (array-ref best slot) -1)
        (let
          [span : ast.AstSourceSpan
            (manual-result-slot-span
              (& (array-ref scan.candidates (/ slot manual-result-slots)))
              (% slot manual-result-slots))]
          (when
            (> span.start-line 0)
            (let
              [key : (Tuple i64 i64) (manual-result-key span)]
              (set!
                (array-ref chain slot)
                (span_index.get-value-or (& heads) key -1))
              (span_index.insert-ref! (&mut heads) key slot)))))
      (for [index
        (iterator.range
          0
          (facts.compiler-semantic-facts-expression-count snapshot))]
        (match (facts.compiler-semantic-facts-expression-at snapshot index)
          [(facts.CompilerSemanticFactLookup.Found fact)
            (when
              (string.eq (& fact.path) path)
              (let
                [score : i64 (manual-result-fact-score (& fact))]
                [slot : i64
                  (span_index.get-value-or
                    (& heads)
                    (manual-result-key fact.span)
                    -1)]
                (while (>= slot 0)
                  (when
                    (> score (array-ref scores slot))
                    (set! (array-ref best slot) index)
                    (set! (array-ref scores slot) score))
                  (set! slot (array-ref chain slot)))))]
          [(facts.CompilerSemanticFactLookup.Missing) unit]))
      best)))

(defenum ManualResultFact
  (Missing)
  (Found facts.CompilerSemanticExpressionFact))

(define (manual-result-fact
  [snapshot : (& facts.CompilerSemanticFacts)]
  [indices : (& (__tl_dyn-array i64))]
  [candidate : i64]
  [slot : i64]) : ManualResultFact
  (let
    [index : i64 (array-ref indices (+ (* candidate manual-result-slots) slot))]
    (if (< index 0)
      ManualResultFact.Missing
      (match (facts.compiler-semantic-facts-expression-at snapshot index)
        [(facts.CompilerSemanticFactLookup.Found fact)
          (ManualResultFact.Found fact)]
        [(facts.CompilerSemanticFactLookup.Missing) ManualResultFact.Missing]))))

(define (manual-result-reliable?
  [fact : (& facts.CompilerSemanticExpressionFact)]) : bool
  (match (& fact.reliability)
    [(Reliable) true]
    [_ false]))

;; Exact editable source only: ordinary source or an exact macro argument.
(define (manual-result-editable?
  [fact : (& facts.CompilerSemanticExpressionFact)]) : bool
  (match (& fact.provenance)
    [(or (Source) (MacroArgument)) true]
    [_ false]))

;; Ordinary source, not a macro argument a macro may inspect or repeat.
(define (manual-result-source?
  [fact : (& facts.CompilerSemanticExpressionFact)]) : bool
  (match (& fact.provenance)
    [(Source) true]
    [_ false]))

(define (manual-result-identity-local?
  [identity : (& facts.CompilerSemanticFactIdentity)]) : bool
  (match (& identity.kind)
    [(or (Local) (Parameter)) true]
    [_ false]))

;; The residual arm rebuilds the enclosing carrier's residual variant from its
;; own binder, and that value leaves the function. The constructor's enum is
;; the call's resolved nominal type (an explicit `return` is checked against
;; the enclosing return type itself); its variant is the `tc-try-query`
;; residual variant of that carrier, and the callee must not be a local.
(define (manual-result-classify-residual
  [snapshot : (& facts.CompilerSemanticFacts)]
  [indices : (& (__tl_dyn-array i64))]
  [candidate : i64]
  [tail? : bool]
  [match-fact : (& facts.CompilerSemanticExpressionFact)]
  [residual : (& ManualResultArm)]
  [call-slot : i64]
  [enclosing : (& facts.CompilerSemanticTryCarrier)]
  [source-owned : bool]
  [success-first : bool]) : ManualResultVerdict
  (let
    [return-declaration : i64
      (match (facts.compiler-semantic-facts-function-at
        snapshot
        match-fact.function)
        [(facts.CompilerSemanticFunctionLookup.Found function)
          function.return-type.nominal.declaration]
        [(facts.CompilerSemanticFunctionLookup.Missing) -1])]
    (match (manual-result-fact snapshot indices candidate call-slot)
      [(Missing) ManualResultVerdict.MissingFact]
      [(Found call)
        (match (manual-result-fact snapshot indices candidate (+ call-slot 1))
          [(Missing) ManualResultVerdict.MissingFact]
          [(Found argument)
            (match (manual-result-fact
              snapshot
              indices
              candidate
              (+ call-slot 2))
              [(Missing) ManualResultVerdict.MissingFact]
              [(Found callee)
                (cond
                  [(not
                      (and
                        (manual-result-reliable? (& call))
                        (manual-result-reliable? (& argument))
                        (manual-result-reliable? (& callee))))
                    ManualResultVerdict.Unreliable]
                  [(not
                      (and
                        (>= return-declaration 0)
                        (or
                          residual.explicit-return
                          (=
                            call.resolved-type.nominal.declaration
                            return-declaration))
                        (not
                          (manual-result-identity-local?
                            (& callee.resolved-value)))
                        (string.eq
                          (& residual.constructor)
                          (ci.intern-str enclosing.residual-variant))))
                    ManualResultVerdict.ResidualConstructor]
                  ;; The argument is lexically the arm's own binder: a
                  ;; variable pattern always binds, and the body is the bare
                  ;; constructor call, so nothing can shadow it in between.
                  [(not residual.own-binder) ManualResultVerdict.BinderMismatch]
                  [(not
                      (or
                        residual.explicit-return
                        tail?
                        (match (& match-fact.value-use)
                          [(Returned) true]
                          [_ false])))
                    ManualResultVerdict.NotReturned]
                  [else
                    (ManualResultVerdict.Accepted source-owned success-first)])])])])))

(define (manual-result-classify-arms
  [snapshot : (& facts.CompilerSemanticFacts)]
  [indices : (& (__tl_dyn-array i64))]
  [candidate : i64]
  [tail? : bool]
  [match-fact : (& facts.CompilerSemanticExpressionFact)]
  [operand : (& facts.CompilerSemanticTryCarrier)]
  [enclosing : (& facts.CompilerSemanticTryCarrier)]
  [residual : (& ManualResultArm)]
  [success : (& ManualResultArm)]
  [call-slot : i64]
  [source-owned : bool]) : ManualResultVerdict
  (cond
    [(match (& operand.kind)
        [(Option) true]
        [(Result) false])
      ManualResultVerdict.OptionCarrier]
    [(not
        (and
          (string.eq
            (& residual.variant)
            (ci.intern-str operand.residual-variant))
          (string.eq
            (& success.variant)
            (ci.intern-str operand.success-variant))))
      ManualResultVerdict.VariantMismatch]
    [(not residual.pass-through) ManualResultVerdict.TransformedResidual]
    [(match (& success.binder)
        [(Wildcard) true]
        [_ false])
      ManualResultVerdict.WildcardPayload]
    ;; The success arm binds its whole payload to one plain name.
    [(match (& success.binder)
        [(Plain _) false]
        [_ true])
      ManualResultVerdict.SuccessShape]
    [else
      (manual-result-classify-residual
        snapshot
        indices
        candidate
        tail?
        match-fact
        residual
        call-slot
        enclosing
        source-owned
        (= call-slot 5))]))

;; The verdict for one candidate.
(define (manual-result-classify
  [snapshot : (& facts.CompilerSemanticFacts)]
  [indices : (& (__tl_dyn-array i64))]
  [candidate-index : i64]
  [candidate : (& ManualResultCandidate)]) : ManualResultVerdict
  (if (> candidate.arm-count 2)
    ManualResultVerdict.ExtraArms
    (match (manual-result-fact snapshot indices candidate-index 0)
      [(Missing) ManualResultVerdict.MissingFact]
      [(Found match-fact)
        (match (manual-result-fact snapshot indices candidate-index 1)
          [(Missing) ManualResultVerdict.MissingFact]
          [(Found scrutinee)
            (cond
              [(not (manual-result-editable? (& match-fact)))
                ManualResultVerdict.MacroGenerated]
              [(not
                  (and
                    (manual-result-reliable? (& match-fact))
                    (manual-result-reliable? (& scrutinee))))
                ManualResultVerdict.Unreliable]
              [(not match-fact.early-exit-allowed)
                ManualResultVerdict.EarlyExitForbidden]
              [else
                (match (& match-fact.try-fact)
                  [(Incompatible _) ManualResultVerdict.Incompatible]
                  [(or (NotTry) (Missing)) ManualResultVerdict.MissingFact]
                  [(Compatible operand enclosing)
                    (if (string.eq
                      (& candidate.first.variant)
                      (ci.intern-str operand.residual-variant))
                      (manual-result-classify-arms
                        snapshot
                        indices
                        candidate-index
                        candidate.tail
                        (& match-fact)
                        operand
                        enclosing
                        (& candidate.first)
                        (& candidate.second)
                        2
                        (manual-result-source? (& match-fact)))
                      (manual-result-classify-arms
                        snapshot
                        indices
                        candidate-index
                        candidate.tail
                        (& match-fact)
                        operand
                        enclosing
                        (& candidate.second)
                        (& candidate.first)
                        5
                        (manual-result-source? (& match-fact))))])])])])))

;; The equivalent `let`-plus-`try` form `success` rewrites to. A `bare` arm,
;; whose body is just its binder, rewrites to `try` alone; a target-dependent
;; arm is never taken as bare, since another target's `cfg` branch may give it
;; a different body.
(define (manual-result-rewrite [success : (& ManualResultArm)] [bare : bool]) : String
  (match (& success.binder)
    [(Plain name)
      (if bare
        "(try operand)"
        (str_cat.str-cat "(let [" (string.copy name) " (try operand)] body)"))]
    [_ "(try operand)"]))

(define (manual-result-edit
  [start-line : i64]
  [start-col : i64]
  [end-line : i64]
  [end-col : i64]
  [text : String]) : cdiag.CompilerDiagnosticTextEdit
  (cdiag.compiler-diagnostic-text-edit-new
    (cdiag.CompilerDiagnosticSpan "" start-line start-col end-line end-col)
    text))

;; Replace the scaffold before the operand, between the operand and the
;; success body, and after that body; the operand and body stay untouched,
;; except that a body `(let ...)` gives up its `(let` and closing paren to
;; the new let.
(define (manual-result-fix [candidate : (& candidate ManualResultCandidate)]) : cdiag.CompilerDiagnosticFix
  (let
    [span : (& candidate ast.AstSourceSpan) (& candidate.span)]
    [operand : (& candidate ast.AstSourceSpan) (& candidate.scrutinee)]
    [success : (& candidate ManualResultArm) (& candidate.first)]
    [body : (& candidate ast.AstSourceSpan) (& success.body)]
    [bare? : bool success.bare-binder]
    [edits : (__tl_dyn-array cdiag.CompilerDiagnosticTextEdit)
      (__tl_make-array
        cdiag.CompilerDiagnosticTextEdit
        (if bare?
          2
          3))]
    (set!
      (array-ref edits 0)
      (manual-result-edit
        (cast span.start-line : i64)
        (cast span.start-col : i64)
        (cast operand.start-line : i64)
        (cast operand.start-col : i64)
        (if bare?
          "(try "
          (match (& success.binder)
            [(Plain name)
              (str_cat.str-cat "(let [" (string.copy name) " (try ")]
            [_ "(try "]))))
    (if bare?
      (set!
        (array-ref edits 1)
        (manual-result-edit
          (cast operand.end-line : i64)
          (+ (cast operand.end-col : i64) 1)
          (cast span.end-line : i64)
          (+ (cast span.end-col : i64) 1)
          ")"))
      (begin
        (set!
          (array-ref edits 1)
          (manual-result-edit
            (cast operand.end-line : i64)
            (+ (cast operand.end-col : i64) 1)
            (cast body.start-line : i64)
            ;; A merged let keeps its own bindings after the new one.
            (if candidate.merge-let
              (+ (cast body.start-col : i64) 4)
              (cast body.start-col : i64))
            (if candidate.merge-let
              ")]"
              ")] ")))
        (set!
          (array-ref edits 2)
          (manual-result-edit
            (cast body.end-line : i64)
            (if candidate.merge-let
              (cast body.end-col : i64)
              (+ (cast body.end-col : i64) 1))
            (cast span.end-line : i64)
            (+ (cast span.end-col : i64) 1)
            ")"))))
    (cdiag.compiler-diagnostic-fix-new
      (str_cat.str-cat
        "rewrite the match as "
        (manual-result-rewrite success bare?))
      CompilerDiagnosticMachineApplicable
      (cdiag.CompilerDiagnosticTextEditSeq
        edits
        (if bare?
          2
          3)))))

;; Why a fix is withheld, as the help a reader acts on.
(define (manual-result-block-message [block : (& block str)]) : String
  (cond
    [(string.eq block "synthetic-origin") "the match is a macro argument"]
    [(string.eq block "reordered-arms") "the residual arm comes first"]
    [(string.eq block "target-dependent")
      "the match is in a top-level form that holds (cfg ...)"]
    [(string.eq block "multi-form-arm") "the success arm holds several forms"]
    [(string.eq block "unmappable-trivia")
      "a comment lies in the replaced match scaffold"]
    [else "the match's parts have no exact source span"]))

;; A finding with its fix, or with the stable reason it is withheld and the
;; equivalent form to write by hand.
(define (manual-result-finding
  [candidate : (& candidate ManualResultCandidate)]
  [source-owned : bool]
  [success-first : bool]) : lint_core.LintFinding
  (let
    [span : (& candidate ast.AstSourceSpan) (& candidate.span)]
    [block : String
      (cond
        [(not source-owned) "synthetic-origin"]
        [(not success-first) "reordered-arms"]
        [else (string.copy (& candidate.fix-block))])]
    (lint_core.lint-finding-new
      ""
      (lint_core.lint-rule-manual-result-propagation-message)
      (lint_core.lint-rule-manual-result-propagation-id)
      0
      (ast.AstSourceSpan
        span.start-line
        span.start-col
        span.end-line
        span.end-col)
      (if (string.eq (& block) "")
        (lint_core.LintFixAvailable (manual-result-fix candidate))
        (lint_core.LintFixUnavailable
          (string.copy (& block))
          (str_cat.str-cat
            "no fix ("
            (string.copy (& block))
            "): "
            (manual-result-block-message (& block))
            "; rewrite it by hand as "
            (let
              [success : (& candidate ManualResultArm)
                (if success-first
                  (& candidate.first)
                  (& candidate.second))]
              (manual-result-rewrite
                success
                (and
                  success.bare-binder
                  (not (string.eq (& block) "target-dependent")))))))))))

;; Classify every candidate of `scan` against the checked snapshot of `path`,
;; append accepted findings to `findings`, and count rejections.
(define (manual-result-collect
  [snapshot : (& facts.CompilerSemanticFacts)]
  [path : (& str)]
  [scan : (& ManualResultScan)]
  [findings : lint_core.LintFindings]) : lint_core.LintFindings
  (+= manual-result-file-total 1)
  (+= manual-result-candidate-total (array-length scan.candidates))
  (if (= (array-length scan.candidates) 0)
    findings
    (let
      [indices : (__tl_dyn-array i64)
        (manual-result-fact-indices snapshot path scan)]
      [out : lint_core.LintFindings findings]
      (for [index (iterator.range 0 (array-length scan.candidates))]
        (let
          [code : i64
            (with-scratch
              (manual-result-verdict-code
                (&
                  (manual-result-classify
                    snapshot
                    (& indices)
                    index
                    (& (array-ref scan.candidates index))))))]
          [category : i64
            (if (< code 0)
              -1
              code)]
          (if (< category 0)
            (begin
              (+= manual-result-finding-total 1)
              (set!
                out
                (lint_core.lint-findings-add
                  (manual-result-finding
                    (& (array-ref scan.candidates index))
                    (or (= code -1) (= code -3))
                    (or (= code -1) (= code -2)))
                  out)))
            (set!
              (array-ref manual-result-rejections category)
              (+ (array-ref manual-result-rejections category) 1)))))
      out)))