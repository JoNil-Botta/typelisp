;; #11045: a macro transformer whose `while` never ends stops with the CTFE
;; fuel diagnostic instead of hanging the compiler.
(import stdlib.comptime)

(defmacro (spin [item : Expr]) : Expr
  (let
    [n : i64 0]
    (while true
      (set! n (+ n 1)))
    (comptime.expr-int n)))

(define (main) : i64
  (spin 0))
