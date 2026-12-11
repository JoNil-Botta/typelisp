;; As helper_user.tl, with the entry file as the caller.
(import helper_lib)
(import helper_decoy)

(define bias : i64
  7)

;; Another type than the helper's own `lane`.
(define (lane [x : i64]) : bool
  (> x 3))

(define (large [x : i64]) : i64
  (* x 79))

(defmacro (fill-case [name : Expr] [helper : Expr]) : Decls
  `(define (,name [out : (&mut out (__tl_dyn-array i64))] [bias : i64]) : unit
    (foreach
      ([i : i64 0 8])
      (set! (array-ref out i) (- (+ (,helper i) bias) bias)))))

(fill-case fill-chained helper_lib.chained)

(fill-case fill-global helper_lib.reads-global)

(fill-case fill-call helper_lib.keeps-call)

(fill-case fill-qualified helper_lib.qualified)

(define (failures) : i64
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 8)]
    (fill-chained (&mut out) bias)
    (when (!= (array-ref out 1) 42) (return 1))
    ;; A local of the caller does not capture the helper's global.
    (fill-global (&mut out) 5)
    (when (!= (array-ref out 1) 42) (return 2))
    (fill-call (&mut out) bias)
    (when (!= (array-ref out 1) 42) (return 3))
    (fill-qualified (&mut out) bias)
    (when (!= (array-ref out 1) 42) (return 4))
    (if (or (lane 1) (!= (large 1) 79))
      5
      0)))

(define (main) : i64
  (if (= helper_decoy.bias 900)
    (- 42 (failures))
    0))