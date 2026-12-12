;; Test-only coverage for persistent lifetime-substitution storage.
(import stdlib.iterator)
(import compiler_typecheck_core as tc_core)
(import compiler_ast_types as ast)
(import stdlib.io)
(import stdlib.string)
(import compiler_diagnostic as cdiag)
(import compiler_intern as ci)
(import stdlib.str_cat_runtime as str_cat)

(define (tc-lifetime-subst-must-bind
  [subst : tc_core.TcLifetimeSubst]
  [from : i64]
  [to : i64]) : tc_core.TcLifetimeSubst
  (match (tc_core.tc-lifetime-subst-bind subst from to)
    [(Ok next) next]
    [(Err message) (io.panic message)]))

(define (tc-lifetime-subst-lookup-eq?
  [subst : tc_core.TcLifetimeSubst]
  [from : i64]
  [to : i64]) : bool
  (match (tc_core.tc-lifetime-subst-lookup subst from)
    [(Some actual) (= actual to)]
    [(No) false]))

(define (tc-lifetime-subst-lookup-missing?
  [subst : tc_core.TcLifetimeSubst]
  [from : i64]) : bool
  (match (tc_core.tc-lifetime-subst-lookup subst from)
    [(Some _) false]
    [(No) true]))

(define (tc-lifetime-subst-build [count : i64] [reverse? : bool]) : tc_core.TcLifetimeSubst
  (let
    [subst : tc_core.TcLifetimeSubst Nil]
    (for [index (iterator.range 0 count)]
      (let
        [from : i64
          (if reverse?
            (- (- count index) 1)
            index)]
        (set! subst (tc-lifetime-subst-must-bind subst from (+ from 100000)))))
    subst))

(define (tc-lifetime-subst-len [subst : tc_core.TcLifetimeSubst]) : i64
  (match subst
    [(Nil) 0]
    [(One _ _) 1]
    [(Dense _ _ len) len]
    [(Table _) 0]))

(define (tc-lifetime-subst-wide-and-order-ok?) : bool
  (let
    [count : i64 2048]
    [forward : tc_core.TcLifetimeSubst (tc-lifetime-subst-build count false)]
    [reverse : tc_core.TcLifetimeSubst (tc-lifetime-subst-build count true)]
    [index : i64 0]
    [ok : bool true]
    (while (and ok (< index count))
      (if (and
        (tc-lifetime-subst-lookup-eq? forward index (+ index 100000))
        (tc-lifetime-subst-lookup-eq? reverse index (+ index 100000)))
        unit
        (set! ok false))
      (+= index 1))
    (and
      ok
      (= (tc-lifetime-subst-len forward) count)
      (= (tc-lifetime-subst-len reverse) count))))

(test
  ordered-nominal-lifetimes
  (let
    [formal : ast.AstLifetimeList (ast.ast-lifetime-list-new)]
    [actual : ast.AstLifetimeList (ast.ast-lifetime-list-new)]
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [bases : i64 (ast.ast-node-pool-context-type-segment-bases (& pools))]
    [visits : i64 tc_core.tc-lifetime-subst-lookup-visits]
    (match (tc_core.tc-ordered-lifetime-subst (& formal) bases 0)
      [(Ok (Nil)) unit]
      [_ (io.panic "empty ordered lifetime substitution")])
    (for [index (iterator.range 0 128)]
      (ast.ast-lifetime-list-push (&mut formal) index)
      (ast.ast-lifetime-list-push (&mut actual) (- 127 index)))
    (ast.ast-lifetime-list-push (&mut formal) 0)
    (match (tc_core.tc-ordered-lifetime-subst
      (& formal)
      bases
      (ast.ast-id-list-intern-with-pools (& pools) (& actual.slots) actual.len))
      [(Err _) unit]
      [_ (io.panic "ordered lifetime arity")])
    (ast.ast-lifetime-list-push (&mut actual) 127)
    (match (tc_core.tc-ordered-lifetime-subst
      (& formal)
      bases
      (ast.ast-id-list-intern-with-pools (& pools) (& actual.slots) actual.len))
      [(Ok subst)
        (for [index (iterator.range 0 128)]
          (unless
            (tc-lifetime-subst-lookup-eq? subst index (- 127 index))
            (io.panic "ordered lifetime binding")))]
      [(Err message) (io.panic message)])
    (unless
      (<= (- tc_core.tc-lifetime-subst-lookup-visits visits) 257)
      (io.panic "ordered lifetime lookup bound"))
    (ast.ast-lifetime-list-push (&mut formal) 0)
    (ast.ast-lifetime-list-push (&mut actual) 0)
    (match (tc_core.tc-ordered-lifetime-subst
      (& formal)
      bases
      (ast.ast-id-list-intern-with-pools (& pools) (& actual.slots) actual.len))
      [(Err _) unit]
      [_ (io.panic "conflicting repeated lifetime")])
    (ast.ast-node-pool-context-destroy-storage! pools)))

(test
  lifetime-subst-reads-installed-lists-and-writes-reader
  (let
    [explicit? : bool ast.ast-node-pool-reader-explicit?]
    [reader : ast.AstNodePoolContext (ast.ast-node-pool-reader-context-current)]
    [dest : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [bases : i64 (ast.ast-node-pool-context-type-segment-bases (& dest))]
    [names : ast.AstLifetimeList (ast.ast-lifetime-list-new)]
    [params : ast.AstTypeList (ast.ast-type-list-new)]
    (ast.ast-lifetime-list-push (&mut names) 7)
    (ast.ast-lifetime-list-push (&mut names) 8)
    (let
      [args : i64 (ast.ty-node-list-intern (& names.slots) names.len)]
      [param : i64 (ast.ty-node-push (& (ast.AstType.StructArgs 1 args)))]
      [ret : i64 (ast.ty-node-push (& (ast.AstType.EnumArgs 2 0)))]
      [_ (ast.ast-type-list-push (&mut params) param)]
      [ids : i64 (ast.ty-node-list-intern (& params.slots) params.len)]
      [_ (ast.ast-node-pool-reader-use! dest)]
      [result : ast.AstType
        (tc_core.tc-lifetime-subst-type
          (tc-lifetime-subst-must-bind Nil 7 17)
          (ast.AstType.Func ids ret))]
      (if explicit?
        (ast.ast-node-pool-reader-use! reader)
        (ast.ast-node-pool-reader-clear!))
      (unless
        (match result
          [(Func inputs output)
            (and
              (= (ast.ty-node-list-get args 0) 7)
              (= (ast.ast-type-list-store-len bases inputs) 1)
              (match (ast.ast-type-segment-bases-get
                bases
                (ast.ast-type-list-store-get bases inputs 0))
                [(StructArgs 1 mapped)
                  (and
                    (= (ast.ast-type-list-store-len bases mapped) 2)
                    (= (ast.ast-type-list-store-get bases mapped 0) 17)
                    (= (ast.ast-type-list-store-get bases mapped 1) 8))]
                [_ false])
              (match (ast.ast-type-segment-bases-get bases output)
                [(EnumArgs 2 0) true]
                [_ false]))]
          [_ false])
        (io.panic "substitution crossed list owners")))
    (ast.ast-node-pool-context-destroy-storage! dest)))

(define (tc-lifetime-subst-list-ok?) : bool
  (let
    [subst : tc_core.TcLifetimeSubst
      (tc-lifetime-subst-must-bind
        (tc-lifetime-subst-must-bind Nil 1 101)
        3
        103)]
    [input : ast.AstLifetimeList (ast.ast-lifetime-list-new)]
    (ast.ast-lifetime-list-push (&mut input) 1)
    (ast.ast-lifetime-list-push (&mut input) 2)
    (ast.ast-lifetime-list-push (&mut input) 3)
    (let
      [output : ast.AstLifetimeList
        (tc_core.tc-lifetime-subst-list subst input)]
      (and
        (= (ast.ast-lifetime-list-len (& output)) 3)
        (= (ast.ast-lifetime-list-get (& output) 0 -1) 101)
        (= (ast.ast-lifetime-list-get (& output) 1 -1) 2)
        (= (ast.ast-lifetime-list-get (& output) 2 -1) 103)))))

;; An empty substitution renames nothing, so each entry point returns its input:
;; the same lifetimes and the same child type ids, with no rebuilt nodes.
(define (tc-lifetime-subst-nil-identity-ok?) : bool
  (let
    [lifetimes : ast.AstLifetimeList (ast.ast-lifetime-list-new)]
    [ref-id : i64 (ast.ty-node-push (& (ast.ast-ty-ref 7 (& (String)))))]
    [ret-id : i64 (ast.ty-node-push (& (ast.ast-ty-mut-ref 8 (& (I64)))))]
    [types : ast.AstTypeList (ast.ast-type-list-new)]
    [fn-args : ast.AstTypeList (ast.ast-type-list-new)]
    (ast.ast-lifetime-list-push (&mut lifetimes) 7)
    (ast.ast-lifetime-list-push (&mut lifetimes) 8)
    (ast.ast-type-list-push (&mut types) ref-id)
    (ast.ast-type-list-push (&mut types) ret-id)
    (ast.ast-type-list-push (&mut fn-args) ref-id)
    (let
      [same-lifetimes : ast.AstLifetimeList
        (tc_core.tc-lifetime-subst-list Nil lifetimes)]
      [same-types : ast.AstTypeList
        (tc_core.tc-lifetime-subst-type-list Nil types)]
      (and
        (= (ast.ast-lifetime-list-len (& same-lifetimes)) 2)
        (= (ast.ast-lifetime-list-get (& same-lifetimes) 0 -1) 7)
        (= (ast.ast-lifetime-list-get (& same-lifetimes) 1 -1) 8)
        (= (ast.ast-type-list-len (& same-types)) 2)
        (= (ast.ast-type-list-get (& same-types) 0 -1) ref-id)
        (= (ast.ast-type-list-get (& same-types) 1 -1) ret-id)
        (match (tc_core.tc-lifetime-subst-type
          Nil
          (ast.AstType.Func
            (ast.ast-id-list-intern (& fn-args.slots) fn-args.len)
            ret-id))
          [(Func _ ret) (= ret ret-id)]
          [_ false])))))

(define (tc-lifetime-subst-storage-ok?) : bool
  (let
    [one : tc_core.TcLifetimeSubst (tc-lifetime-subst-must-bind Nil 10 110)]
    [root : tc_core.TcLifetimeSubst (tc-lifetime-subst-must-bind one 20 120)]
    ;; Retain the shared root while extending two siblings. The append-only
    ;; store may be shared, but neither sibling's tail may leak into the other.
    [left : tc_core.TcLifetimeSubst (tc-lifetime-subst-must-bind root 30 130)]
    [right : tc_core.TcLifetimeSubst (tc-lifetime-subst-must-bind root 40 140)]
    [duplicate : tc_core.TcLifetimeSubst
      (tc-lifetime-subst-must-bind left 30 130)]
    (and
      (= (tc-lifetime-subst-len Nil) 0)
      (= (tc-lifetime-subst-len one) 1)
      (= (tc-lifetime-subst-len root) 2)
      (= (tc-lifetime-subst-len left) 3)
      (= (tc-lifetime-subst-len right) 3)
      (tc-lifetime-subst-lookup-eq? root 10 110)
      (tc-lifetime-subst-lookup-eq? root 20 120)
      (tc-lifetime-subst-lookup-missing? root 30)
      (tc-lifetime-subst-lookup-missing? root 40)
      (tc-lifetime-subst-lookup-eq? left 30 130)
      (tc-lifetime-subst-lookup-missing? left 40)
      (tc-lifetime-subst-lookup-eq? right 40 140)
      (tc-lifetime-subst-lookup-missing? right 30)
      (match left
        [(Dense left-address left-tail left-len)
          (match right
            [(Dense right-address _ _)
              (and
                (= left-address right-address)
                (match duplicate
                  [(Dense duplicate-address duplicate-tail duplicate-len)
                    (and
                      (= duplicate-address left-address)
                      (= duplicate-tail left-tail)
                      (= duplicate-len left-len))]
                  [_ false]))]
            [_ false])]
        [_ false])
      (match (tc_core.tc-lifetime-subst-bind left 30 999)
        [(Ok _) false]
        [(Err message)
          (string.eq
            message
            (cdiag.compiler-diagnostic-typecheck-tagged
              (LifetimeMismatch)
              "typecheck: constructor lifetime mismatch"))])
      (tc-lifetime-subst-list-ok?)
      (tc-lifetime-subst-nil-identity-ok?)
      (tc-lifetime-subst-wide-and-order-ok?))))

(test
  compiler-typecheck-lifetime-subst-storage
  (unless
    (tc-lifetime-subst-storage-ok?)
    (io.panic "typecheck: dense lifetime-substitution storage failed")))

;; A call constraint log over formals 1000 + i for i below COUNT: each formal
;; meets the covariant and contravariant bound 5000 + i and a covariant result.
(define (tc-call-lifetime-scaling-log [count : i64]) : tc_core.TcLifetimeSubst
  (let
    [log : tc_core.TcLifetimeSubst Nil]
    (for [index (iterator.range 0 count)]
      (set!
        log
        (tc_core.tc-call-lifetime-record
          (tc_core.tc-call-lifetime-record
            log
            (+ 1000 index)
            (+ 5000 index)
            (tc_core.TcVariance.TcVarianceCovariant))
          (+ 1000 index)
          (+ 5000 index)
          (tc_core.TcVariance.TcVarianceContravariant))))
    (set!
      log
      (tc_core.tc-lifetime-subst-push-kind
        log
        0
        0
        (tc_core.tc-call-lifetime-shape-marker)))
    (for [index (iterator.range 0 count)]
      (set!
        log
        (tc_core.tc-call-lifetime-record
          log
          (+ 1000 index)
          (+ 1000 index)
          (tc_core.TcVariance.TcVarianceCovariant))))
    log))

;; Solve and apply steps for COUNT distinct formals, or -1 when a formal's
;; substituted reference type is wrong.
(define (tc-call-lifetime-scaling-steps [count : i64]) : i64
  (let
    [env : tc_core.TcTypeEnv (tc_core.tc-default-env)]
    [lifetimes : ast.AstLifetimeList (ast.ast-lifetime-list-new)]
    [types : ast.AstTypeList (ast.ast-type-list-new)]
    [log : tc_core.TcLifetimeSubst (tc-call-lifetime-scaling-log count)]
    (for [index (iterator.range 0 count)]
      (ast.ast-lifetime-list-push (&mut lifetimes) (+ 1000 index))
      (ast.ast-type-list-push
        (&mut types)
        (ast.ty-node-push (& (ast.ast-ty-ref (+ 1000 index) (& (I64)))))))
    (let
      [before : i64
        (+
          tc_core.tc-call-lifetime-solve-steps
          tc_core.tc-lifetime-subst-lookup-visits)]
      [solved : tc_core.TcLifetimeSubst
        (tc_core.tc-call-lifetime-solve env (& lifetimes) log)]
      [applied : ast.AstTypeList
        (tc_core.tc-lifetime-subst-type-list solved types)]
      [steps : i64
        (-
          (+
            tc_core.tc-call-lifetime-solve-steps
            tc_core.tc-lifetime-subst-lookup-visits)
          before)]
      [ok : bool true]
      (for [index (iterator.range 0 count)]
        (match (ast.ty-node-get (ast.ast-type-list-get (& applied) index -1))
          [(Ref lifetime _)
            (unless (= lifetime (+ 5000 index)) (set! ok false))]
          [_ (set! ok false)]))
      (if ok
        steps
        -1))))

(test
  compiler-typecheck-call-lifetime-solve-linear
  ;; Collection, solving and applying stay linear in distinct formals: 16x
  ;; the formals may cost at most 16x the steps, plus a small constant.
  (let
    [small : i64 (tc-call-lifetime-scaling-steps 64)]
    [large : i64 (tc-call-lifetime-scaling-steps 1024)]
    (unless
      (and (> small 0) (> large 0) (<= large (+ (* small 16) 64)))
      (io.panic "typecheck: call lifetime solving is not linear in formals"))))

;; Solve steps for formal 7 against COUNT covariant bounds named by locals
;; bound oldest first, the newest with the smallest id, so trying each bound in
;; id order would fail late on every one; or -1 when the meet is not the
;; newest local.
(define (tc-call-lifetime-many-bounds-steps [count : i64]) : i64
  (let
    [env : tc_core.TcTypeEnv (tc_core.tc-default-env)]
    [names : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [lifetimes : ast.AstLifetimeList (ast.ast-lifetime-list-new)]
    [log : tc_core.TcLifetimeSubst Nil]
    (ast.ast-lifetime-list-push (&mut lifetimes) 7)
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref names index)
        (ci.intern (str_cat.str-cat "call-bound-" (string.int->string index)))))
    (for [index (iterator.range 0 count)]
      (let
        [name : i64 (array-ref names (- (- count 1) index))]
        (set! env (tc_core.tc-bind-id env name (I64)))
        (set!
          log
          (tc_core.tc-call-lifetime-record
            log
            7
            name
            (tc_core.TcVariance.TcVarianceCovariant)))))
    (let
      [before : i64 tc_core.tc-call-lifetime-solve-steps]
      [solved : tc_core.TcLifetimeSubst
        (tc_core.tc-call-lifetime-solve env (& lifetimes) log)]
      [steps : i64 (- tc_core.tc-call-lifetime-solve-steps before)]
      (if (tc-lifetime-subst-lookup-eq? solved 7 (array-ref names 0))
        steps
        -1))))

(test
  compiler-typecheck-call-lifetime-solve-many-bounds-linear
  ;; One formal's fitting bound is found in one pass and verified once, so
  ;; 16x its distinct bounds may cost at most 16x the steps, plus a constant.
  (let
    [small : i64 (tc-call-lifetime-many-bounds-steps 64)]
    [large : i64 (tc-call-lifetime-many-bounds-steps 1024)]
    (unless
      (and (> small 0) (> large 0) (<= large (+ (* small 16) 64)))
      (io.panic
        "typecheck: call lifetime solving is not linear in one formal's bounds"))))

;; Steps for COUNT Region-tagged argument hints for formal 7, bound once, while
;; each argument adds two constraints on its own formal; or -1 when a hint is
;; not instantiated at 70.
(define (tc-call-lifetime-region-hint-steps [count : i64]) : i64
  (let
    [env : tc_core.TcTypeEnv (tc_core.tc-default-env)]
    [lifetimes : ast.AstLifetimeList (ast.ast-lifetime-list-new)]
    [chains : tc_core.TcCallLifetimeChains
      (tc_core.tc-call-lifetime-chains-new)]
    [log : tc_core.TcLifetimeSubst
      (tc_core.tc-call-lifetime-record
        Nil
        7
        70
        (tc_core.TcVariance.TcVarianceCovariant))]
    [ok : bool true]
    (ast.ast-lifetime-list-push (&mut lifetimes) 7)
    (for [index (iterator.range 0 count)]
      (ast.ast-lifetime-list-push (&mut lifetimes) (+ 1000 index)))
    (let
      [before : i64 tc_core.tc-call-lifetime-solve-steps]
      (for [index (iterator.range 0 count)]
        (set!
          log
          (tc_core.tc-call-lifetime-record
            (tc_core.tc-call-lifetime-record
              log
              (+ 1000 index)
              (+ 5000 index)
              (tc_core.TcVariance.TcVarianceCovariant))
            (+ 1000 index)
            (+ 5000 index)
            (tc_core.TcVariance.TcVarianceContravariant)))
        (match (tc_core.tc-call-want-region-inferred
          env
          (& lifetimes)
          (&mut chains)
          (& log)
          (ast.ast-ty-region 7 (& (I64))))
          [(Region instance _) (unless (= instance 70) (set! ok false))]
          [_ (set! ok false)]))
      (if ok
        (- tc_core.tc-call-lifetime-solve-steps before)
        -1))))

(test
  compiler-typecheck-call-lifetime-region-hint-linear
  ;; Each hint reads only the log nodes recorded since the previous one and
  ;; solves only its own formal, so 16x the arguments cost at most 16x.
  (let
    [small : i64 (tc-call-lifetime-region-hint-steps 64)]
    [large : i64 (tc-call-lifetime-region-hint-steps 1024)]
    (unless
      (and (> small 0) (> large 0) (<= large (+ (* small 16) 64)))
      (io.panic "typecheck: call region hints are not linear in arguments"))))

(define (tc-call-lifetime-solved-eq?
  [lifetimes : (& lifetimes ast.AstLifetimeList)]
  [log : tc_core.TcLifetimeSubst]
  [formal : i64]
  [actual : i64]) : bool
  (tc-lifetime-subst-lookup-eq?
    (tc_core.tc-call-lifetime-solve (tc_core.tc-default-env) lifetimes log)
    formal
    actual))

(define (tc-call-lifetime-record-all
  [log : tc_core.TcLifetimeSubst]
  [actuals : (& actuals (__tl_dyn-array i64))]
  [variances : (& variances (__tl_dyn-array i64))]) : tc_core.TcLifetimeSubst
  (let
    [out : tc_core.TcLifetimeSubst log]
    (for [index (iterator.range 0 (array-length actuals))]
      (set!
        out
        (tc_core.tc-call-lifetime-record
          out
          7
          (array-ref actuals index)
          (tc_core.tc-variance-of-code (array-ref variances index)))))
    out))

(test
  compiler-typecheck-call-lifetime-solve-order-independent
  ;; Formal 7 against unrelated names 70 and 71 and the extreme lifetimes:
  ;; the unconstrained lifetime outlives all, the call temporary none.
  (let
    [lifetimes : ast.AstLifetimeList (ast.ast-lifetime-list-new)]
    [top : i64 (tc_core.tc-unconstrained-lifetime-id)]
    [bottom : i64 (tc_core.tc-call-temporary-lifetime-id)]
    (ast.ast-lifetime-list-push (&mut lifetimes) 7)
    (let
      ;; Incomparable lower bounds 70, 71 meet the upper bound `top`.
      [lowers : (__tl_dyn-array i64) (__tl_make-array (cast 70 : i64) 71 top)]
      [lowers-swapped : (__tl_dyn-array i64)
        (__tl_make-array (cast 71 : i64) top 70)]
      [lower-kinds : (__tl_dyn-array i64) (__tl_make-array (cast 2 : i64) 2 1)]
      [lower-kinds-swapped : (__tl_dyn-array i64)
        (__tl_make-array (cast 2 : i64) 1 2)]
      ;; Incomparable upper bounds 70, 71 meet the lower bound `bottom`.
      [uppers : (__tl_dyn-array i64)
        (__tl_make-array (cast 70 : i64) 71 bottom)]
      [uppers-swapped : (__tl_dyn-array i64)
        (__tl_make-array (cast bottom : i64) 71 70)]
      [upper-kinds : (__tl_dyn-array i64) (__tl_make-array (cast 1 : i64) 1 2)]
      [upper-kinds-swapped : (__tl_dyn-array i64)
        (__tl_make-array (cast 2 : i64) 1 1)]
      ;; Bounds `bottom` and `top` leave both endpoints, so the result decides.
      [range : (__tl_dyn-array i64) (__tl_make-array (cast top : i64) bottom)]
      [range-swapped : (__tl_dyn-array i64)
        (__tl_make-array (cast bottom : i64) top)]
      [range-kinds : (__tl_dyn-array i64) (__tl_make-array (cast 1 : i64) 2)]
      [range-kinds-swapped : (__tl_dyn-array i64)
        (__tl_make-array (cast 2 : i64) 1)]
      [expected : tc_core.TcLifetimeSubst
        (tc_core.tc-lifetime-subst-push-kind
          Nil
          0
          0
          (tc_core.tc-call-lifetime-expected-marker))]
      [shape : tc_core.TcLifetimeSubst
        (tc_core.tc-lifetime-subst-push-kind
          Nil
          0
          0
          (tc_core.tc-call-lifetime-shape-marker))]
      (unless
        (and
          (tc-call-lifetime-solved-eq?
            (& lifetimes)
            (tc-call-lifetime-record-all Nil (& lowers) (& lower-kinds))
            7
            top)
          (tc-call-lifetime-solved-eq?
            (& lifetimes)
            (tc-call-lifetime-record-all
              Nil
              (& lowers-swapped)
              (& lower-kinds-swapped))
            7
            top)
          (tc-call-lifetime-solved-eq?
            (& lifetimes)
            (tc-call-lifetime-record-all Nil (& uppers) (& upper-kinds))
            7
            bottom)
          (tc-call-lifetime-solved-eq?
            (& lifetimes)
            (tc-call-lifetime-record-all
              Nil
              (& uppers-swapped)
              (& upper-kinds-swapped))
            7
            bottom)
          ;; Without a result, the upper endpoint in either order.
          (tc-call-lifetime-solved-eq?
            (& lifetimes)
            (tc-call-lifetime-record-all Nil (& range) (& range-kinds))
            7
            top)
          (tc-call-lifetime-solved-eq?
            (& lifetimes)
            (tc-call-lifetime-record-all
              Nil
              (& range-swapped)
              (& range-kinds-swapped))
            7
            top)
          ;; A contravariant result takes the lower endpoint.
          (tc-call-lifetime-solved-eq?
            (& lifetimes)
            (tc_core.tc-call-lifetime-record
              (tc_core.tc-lifetime-subst-push-kind
                (tc-call-lifetime-record-all
                  Nil
                  (& range-swapped)
                  (& range-kinds-swapped))
                0
                0
                (tc_core.tc-call-lifetime-shape-marker))
              7
              7
              (tc_core.TcVariance.TcVarianceContravariant))
            7
            bottom)
          ;; An invariant expected result pins an interior lifetime.
          (tc-call-lifetime-solved-eq?
            (& lifetimes)
            (tc_core.tc-call-lifetime-record
              (tc_core.tc-lifetime-subst-push-kind
                (tc-call-lifetime-record-all Nil (& range) (& range-kinds))
                0
                0
                (tc_core.tc-call-lifetime-expected-marker))
              7
              70
              (tc_core.TcVariance.TcVarianceInvariant))
            7
            70)
          ;; An expected pin no candidate fits leaves the arguments' choice.
          (tc-call-lifetime-solved-eq?
            (& lifetimes)
            (tc_core.tc-call-lifetime-record
              (tc_core.tc-lifetime-subst-push-kind
                (tc-call-lifetime-record-all Nil (& uppers) (& upper-kinds))
                0
                0
                (tc_core.tc-call-lifetime-expected-marker))
              7
              top
              (tc_core.TcVariance.TcVarianceInvariant))
            7
            bottom)
          ;; Markers alone leave the formal unbound.
          (tc-lifetime-subst-lookup-missing?
            (tc_core.tc-call-lifetime-solve
              (tc_core.tc-default-env)
              (& lifetimes)
              expected)
            7)
          (tc-lifetime-subst-lookup-missing?
            (tc_core.tc-call-lifetime-solve
              (tc_core.tc-default-env)
              (& lifetimes)
              shape)
            7))
        (io.panic "typecheck: call lifetime solving depends on argument order")))))