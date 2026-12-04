;;; manual-result-propagation: an opt-in semantic lint that reports the exact
;;; manual Result pass-through `match` shape that `(try ...)` expresses.
;;;
;;; The lint parse supplies the syntactic shape; every semantic clause comes
;;; from the one checked typecheck's fact snapshot, joined by source span:
;;; carrier identity and compatibility from the shared `tc-try-query`, the
;;; constructor's resolved enum, early-exit legality, provenance, value use,
;;; and reliability. The recorder stays in its must-use-only mode and records
;;; full facts only inside the candidate match ranges. Rejected candidates are counted by category for the
;;; inventory summary; they are never findings.
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.io)
(import stdlib.hashmap)
(import stdlib.str_cat_runtime as str_cat)
(import (hashmap.hashmap (Tuple i64 i64) i64) as span_index)
(import compiler_ast_types as ast)
(import compiler_intern as ci)
(import compiler_semantic_lint_facts as facts)
(import lint_core)

(defenum ManualResultBinder
  (Plain String)
  (Wildcard)
  (Other))

;; One arm. `pattern` covers the source between the previous sibling and the
;; body, which is where the arm's pattern binder is declared. A pass-through
;; arm's body is `(W x)` or `(return (W x))` with `x` a variable; `own-binder`
;; holds when `x` is spelled as the arm's own single binder.
(defstruct ManualResultArm
  (variant String)
  (binder ManualResultBinder)
  (pattern ast.AstSourceSpan)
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
  (second ManualResultArm))

(defstruct ManualResultScan
  (enabled bool)
  (candidates (__tl_dyn-array ManualResultCandidate))
  (count i64))

;; Rejection categories, in the fixed order of the summary line.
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
(define manual-result-accepted : i64
  -1)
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
  (ManualResultScan false (__tl_make-array ManualResultCandidate 0) 0))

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

(define (manual-result-arm
  [arms : (& ast.AstMatchArmList)]
  [index : i64]
  [previous : i64]) : ManualResultArm
  (match (ast.ast-match-arm-list-get arms index (ast.ast-match-arm-fallback))
    [(Arm pattern body)
      (let
        [before : ast.AstSourceSpan (manual-result-span previous)]
        [body-span : ast.AstSourceSpan (manual-result-span body)]
        [arm : ManualResultArm
          (ManualResultArm
            (manual-result-variant (& pattern))
            (manual-result-binder (& pattern))
            (ast.AstSourceSpan
              before.end-line
              before.end-col
              body-span.start-line
              body-span.start-col)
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

(define (manual-result-arm-body [arms : (& ast.AstMatchArmList)] [index : i64]) : i64
  (match (ast.ast-match-arm-list-get arms index (ast.ast-match-arm-fallback))
    [(Arm _ body) body]))

(define (manual-result-scan-add!
  [scan : (&mut ManualResultScan)]
  [candidate : ManualResultCandidate]) : unit
  (when
    (>= scan.count (array-length scan.candidates))
    (let
      [next : (__tl_dyn-array ManualResultCandidate)
        (__tl_make-array
          ManualResultCandidate
          (+ 8 (* 2 (array-length scan.candidates))))]
      (for [index (iterator.range 0 scan.count)]
        (set!
          (array-ref next index)
          (replace!
            (array-ref scan.candidates index)
            (ManualResultCandidate
              (manual-result-no-span)
              (manual-result-no-span)
              0
              false
              (ManualResultArm
                ""
                ManualResultBinder.Other
                (manual-result-no-span)
                false
                false
                ""
                (manual-result-no-span)
                (manual-result-no-span)
                (manual-result-no-span)
                false)
              (ManualResultArm
                ""
                ManualResultBinder.Other
                (manual-result-no-span)
                false
                false
                ""
                (manual-result-no-span)
                (manual-result-no-span)
                (manual-result-no-span)
                false)))))
      (set! scan.candidates next)))
  (set! (array-ref scan.candidates scan.count) candidate)
  (+= scan.count 1))

;; A candidate is any match with at least two arms and a pass-through arm.
(define (manual-result-scan-match!
  [scan : (&mut ManualResultScan)]
  [id : i64]
  [tail? : bool]
  [scrutinee : i64]
  [arms : (& ast.AstMatchArmList)]) : unit
  (when
    (>= arms.len 2)
    (let
      [first : ManualResultArm (manual-result-arm arms 0 scrutinee)]
      [second : ManualResultArm
        (manual-result-arm arms 1 (manual-result-arm-body arms 0))]
      [pass-through : bool (or first.pass-through second.pass-through)]
      (for [index (iterator.range 2 arms.len)]
        (when
          (manual-result-arm
            arms
            index
            (manual-result-arm-body arms (- index 1))).pass-through
          (set! pass-through true)))
      (when
        pass-through
        (manual-result-scan-add!
          scan
          (ManualResultCandidate
            (manual-result-span id)
            (manual-result-span scrutinee)
            arms.len
            tail?
            first
            second))))))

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
  [scan : (&mut ManualResultScan)]
  [id : i64]
  [tail? : bool]) : unit
  (when
    (>= id 0)
    (let
      [node : ast.AstExpr (ast.ast-node-get id)]
      ;; Each source match is visited once, through its `Spanned` wrapper.
      (match (& node)
        [(ast.AstExpr.Spanned inner _)
          (match (manual-result-unspan inner)
            [(ast.AstExpr.Match match-box)
              (match (__tl-box-place match-box)
                [(Match scrutinee arms)
                  (manual-result-scan-match! scan id tail? scrutinee (& arms))])]
            [_ unit])]
        [_ unit])
      (let
        [children : ast.AstExprList
          (ast.ast-expr-child-ids (ast.ast-node-get id))]
        (for [index (iterator.range 0 children.len)]
          (let
            [child : i64 (ast.ast-expr-list-get (& children) index -1)]
            (manual-result-scan-expr!
              scan
              child
              (match (manual-result-unspan id)
                ;; A lambda body is the tail of the lambda's own return.
                [(ast.AstExpr.Lambda lambda-box)
                  (match (__tl-box-place lambda-box)
                    [(Lambda _ _ body) (= child body)])]
                [_ (and tail? (manual-result-tail-child? (& node) child))]))))))))

(define (manual-result-scan-decl!
  [scan : (&mut ManualResultScan)]
  [decl : (& ast.AstDecl)]) : unit
  (match decl
    [(ast.AstDecl.DefFn _ _ _ _ body _)
      (manual-result-scan-expr! scan body true)]
    [(ast.AstDecl.Def _ _ _ init) (manual-result-scan-expr! scan init false)]
    [(ast.AstDecl.Test _ body _ _) (manual-result-scan-expr! scan body true)]
    [(ast.AstDecl.ModuleBody _ items)
      (manual-result-scan-decls! scan (& (deref items)))]
    [(ast.AstDecl.Unsafe inner)
      (manual-result-scan-decl! scan (& (deref inner)))]
    [_ unit]))

(define (manual-result-scan-decls!
  [scan : (&mut ManualResultScan)]
  [decls : (& ast.AstDeclList)]) : unit
  (for [index (iterator.range decls.offset (+ decls.offset decls.len))]
    (manual-result-scan-decl! scan (& (array-ref decls.slots index)))))

;; Collect the syntactic candidates of one parsed file. Called only when the
;; rule is enabled, before the lint parse's pools are cleared for the check.
(define (manual-result-scan-program [program : (& ast.AstProgram)]) : ManualResultScan
  (let
    [_active : unit (set! manual-result-summary-active true)]
    [scan : ManualResultScan
      (ManualResultScan true (__tl_make-array ManualResultCandidate 0) 0)]
    (match program
      [(Program decls-box)
        (manual-result-scan-decls! (&mut scan) (& (deref decls-box)))])
    scan))

;; The candidate matches as sorted, disjoint packed source ranges `[start end
;; ...]`. The semantic recorder records every expression starting inside one,
;; so the snapshot describes the candidates without recording the whole file.
(define (manual-result-ranges [scan : (& ManualResultScan)]) : (__tl_dyn-array
    i64)
  (let
    [starts : (__tl_dyn-array i64) (__tl_make-array i64 scan.count)]
    [ends : (__tl_dyn-array i64) (__tl_make-array i64 scan.count)]
    [count : i64 0]
    (for [candidate (iterator.range 0 scan.count)]
      (let
        [span : ast.AstSourceSpan
          (manual-result-slot-span (& (array-ref scan.candidates candidate)) 0)]
        [start : i64 (manual-result-pack span.start-line span.start-col)]
        [end : i64 (manual-result-pack span.end-line span.end-col)]
        [at : i64 count]
        (when
          (> span.start-line 0)
          ;; Insertion sort by start: candidates are few and mostly ordered.
          (while (and (> at 0) (> (array-ref starts (- at 1)) start))
            (set! (array-ref starts at) (array-ref starts (- at 1)))
            (set! (array-ref ends at) (array-ref ends (- at 1)))
            (-= at 1))
          (set! (array-ref starts at) start)
          (set! (array-ref ends at) end)
          (+= count 1))))
    (let
      [ranges : (__tl_dyn-array i64) (__tl_make-array i64 (* 2 count))]
      [merged : i64 0]
      (for [index (iterator.range 0 count)]
        (if (and
          (> merged 0)
          (<= (array-ref starts index) (array-ref ranges (- (* 2 merged) 1))))
          (when
            (> (array-ref ends index) (array-ref ranges (- (* 2 merged) 1)))
            (set! (array-ref ranges (- (* 2 merged) 1)) (array-ref ends index)))
          (begin
            (set! (array-ref ranges (* 2 merged)) (array-ref starts index))
            (set! (array-ref ranges (+ (* 2 merged) 1)) (array-ref ends index))
            (+= merged 1))))
      (if (= merged count)
        ranges
        (let
          [compact : (__tl_dyn-array i64) (__tl_make-array i64 (* 2 merged))]
          (for [index (iterator.range 0 (* 2 merged))]
            (set! (array-ref compact index) (array-ref ranges index)))
          compact)))))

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
      [slot-count : i64 (* manual-result-slots scan.count)]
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

(define (manual-result-span-before-or-at?
  [line : i32]
  [col : i32]
  [end-line : i32]
  [end-col : i32]) : bool
  (<= (manual-result-pack line col) (manual-result-pack end-line end-col)))

;; The binder's declaring token lies in the arm's pattern region.
(define (manual-result-declared-in?
  [identity : (& facts.CompilerSemanticFactIdentity)]
  [region : (& ast.AstSourceSpan)]) : bool
  (and
    (> identity.span.start-line 0)
    (manual-result-span-before-or-at?
      region.start-line
      region.start-col
      identity.span.start-line
      identity.span.start-col)
    (manual-result-span-before-or-at?
      identity.span.end-line
      identity.span.end-col
      region.end-line
      region.end-col)))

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
  [enclosing : (& facts.CompilerSemanticTryCarrier)]) : i64
  (let
    [return-declaration : i64
      (match (facts.compiler-semantic-facts-function-at
        snapshot
        match-fact.function)
        [(facts.CompilerSemanticFunctionLookup.Found function)
          function.return-type.nominal.declaration]
        [(facts.CompilerSemanticFunctionLookup.Missing) -1])]
    (match (manual-result-fact snapshot indices candidate call-slot)
      [(Missing) 1]
      [(Found call)
        (match (manual-result-fact snapshot indices candidate (+ call-slot 1))
          [(Missing) 1]
          [(Found argument)
            (match (manual-result-fact
              snapshot
              indices
              candidate
              (+ call-slot 2))
              [(Missing) 1]
              [(Found callee)
                (cond
                  [(not
                      (and
                        (manual-result-reliable? (& call))
                        (manual-result-reliable? (& argument))
                        (manual-result-reliable? (& callee))))
                    3]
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
                          (& enclosing.residual-variant))))
                    11]
                  ;; The argument is lexically the arm's own binder: a
                  ;; variable pattern always binds, and the body is the bare
                  ;; constructor call, so nothing can shadow it in between.
                  ;; Any resolved identity must still be that binding.
                  [(not
                      (and
                        residual.own-binder
                        (match (& argument.resolved-value.kind)
                          [(None) true]
                          [(Local)
                            (and
                              (match (& residual.binder)
                                [(Plain binder)
                                  (string.eq
                                    (& argument.resolved-value.name)
                                    binder)]
                                [_ false])
                              (manual-result-declared-in?
                                (& argument.resolved-value)
                                (& residual.pattern)))]
                          [_ false])))
                    12]
                  [(not
                      (or
                        residual.explicit-return
                        tail?
                        (match (& match-fact.value-use)
                          [(Returned) true]
                          [_ false])))
                    13]
                  [else manual-result-accepted])])])])))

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
  [call-slot : i64]) : i64
  (cond
    [(match (& operand.kind)
        [(Option) true]
        [(Result) false])
      6]
    [(not
        (and
          (string.eq (& residual.variant) (& operand.residual-variant))
          (string.eq (& success.variant) (& operand.success-variant))))
      7]
    [(not residual.pass-through) 8]
    [(match (& success.binder)
        [(Wildcard) true]
        [_ false])
      9]
    [(match (& success.binder)
        [(Plain _) false]
        [_ true])
      10]
    [else
      (manual-result-classify-residual
        snapshot
        indices
        candidate
        tail?
        match-fact
        residual
        call-slot
        enclosing)]))

;; The rejection category of one candidate, or `manual-result-accepted`.
(define (manual-result-classify
  [snapshot : (& facts.CompilerSemanticFacts)]
  [indices : (& (__tl_dyn-array i64))]
  [candidate-index : i64]
  [candidate : (& ManualResultCandidate)]) : i64
  (if (> candidate.arm-count 2)
    0
    (match (manual-result-fact snapshot indices candidate-index 0)
      [(Missing) 1]
      [(Found match-fact)
        (match (manual-result-fact snapshot indices candidate-index 1)
          [(Missing) 1]
          [(Found scrutinee)
            (cond
              [(not (manual-result-editable? (& match-fact))) 2]
              [(not
                  (and
                    (manual-result-reliable? (& match-fact))
                    (manual-result-reliable? (& scrutinee))))
                3]
              [(not match-fact.early-exit-allowed) 4]
              [else
                (match (& match-fact.try-fact)
                  [(Incompatible _) 5]
                  [(or (NotTry) (Missing)) 1]
                  [(Compatible operand enclosing)
                    (if (string.eq
                      (& candidate.first.variant)
                      (& operand.residual-variant))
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
                        2)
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
                        5))])])])])))

(define (manual-result-finding [span : (& ast.AstSourceSpan)]) : lint_core.LintFinding
  (lint_core.LintFinding
    ""
    (lint_core.lint-rule-manual-result-propagation-message)
    (lint_core.lint-rule-manual-result-propagation-id)
    0
    (ast.AstSourceSpan
      span.start-line
      span.start-col
      span.end-line
      span.end-col)
    (lint_core.LintFixUnavailable
      "manual-result-propagation"
      (lint_core.lint-rule-manual-result-propagation-suggestion))))

;; Classify every candidate of `scan` against the checked snapshot of `path`,
;; append accepted findings to `findings`, and count rejections.
(define (manual-result-collect
  [snapshot : (& facts.CompilerSemanticFacts)]
  [path : (& str)]
  [scan : (& ManualResultScan)]
  [findings : lint_core.LintFindings]) : lint_core.LintFindings
  (+= manual-result-file-total 1)
  (+= manual-result-candidate-total scan.count)
  (if (= scan.count 0)
    findings
    (let
      [indices : (__tl_dyn-array i64)
        (manual-result-fact-indices snapshot path scan)]
      [out : lint_core.LintFindings findings]
      (for [index (iterator.range 0 scan.count)]
        (let
          [category : i64
            (with-scratch
              (manual-result-classify
                snapshot
                (& indices)
                index
                (& (array-ref scan.candidates index))))]
          (if (= category manual-result-accepted)
            (begin
              (+= manual-result-finding-total 1)
              (set!
                out
                (lint_core.lint-findings-add
                  (manual-result-finding
                    (& (array-ref scan.candidates index).span))
                  out)))
            (set!
              (array-ref manual-result-rejections category)
              (+ (array-ref manual-result-rejections category) 1)))))
      out)))