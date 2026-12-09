(module lib)

(import stdlib.comptime)

(define base-offset : i64
  1)

(define (step-helper [x : i64]) : i64
  (+ x base-offset))

;; The literal names resolve in this module, where the macro is used.
(defmacro (gen-step [name : Expr]) : Decls
  (let
    [callee : Expr (comptime.expr-var "step-helper")]
    [offset : Expr (comptime.expr-var "base-offset")]
    `(begin
      (define (,name [x : i64]) : i64
        (- (,callee x) ,offset)))))

(gen-step probe)

(define (answer) : i64
  (probe 42))