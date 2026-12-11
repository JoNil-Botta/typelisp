;: #11395 sibling: a macro around a scan value expression does not admit a
;: broadcast there.
; Compatibility exception for #3772: SPMD value operands still use bare
; array-ref so the checker sees the compiler array-read AST.
(defmacro (id [e : Expr]) : Expr
  e)

(define (bad [xs : (__tl_dyn-array i64)] [n : i64]) : unit
  (spmd-scan
    sum
    ([i : i64 0 n] [prefix : i64 0])
    (id (spmd-broadcast (array-ref xs i) 0))
    unit))