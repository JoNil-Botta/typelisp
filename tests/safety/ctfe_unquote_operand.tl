(import stdlib.comptime)

(defmacro (bad-unquote) : Expr
  `(+ 1 ,(comptime.comptime-error "bad unquote")))

(define (main) : i64
  (bad-unquote))