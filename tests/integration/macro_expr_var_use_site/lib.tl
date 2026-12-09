;; A computed `expr-var` spelling resolves at the macro's use site, even when
;; this module declares the same name (#11197).
(module lib)

(import stdlib.comptime)

(define (scale-impl [x : i64]) : i64
  (+ (* x 2) 2))

(defmacro (scale [kind : Expr] [x : Expr]) : Expr
  (let
    [callee : Expr
      (comptime.expr-var
        (comptime.string-append (comptime.expr-string-value kind) "-impl"))]
    `(,callee ,x)))