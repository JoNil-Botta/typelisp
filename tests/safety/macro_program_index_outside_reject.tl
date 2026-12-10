;: #11395 sibling: program-index behind a macro is still outside SPMD scope.
(defmacro (id [e : Expr]) : Expr
  e)

(define (main) : i64
  (id (program-index)))