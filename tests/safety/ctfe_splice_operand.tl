(import stdlib.comptime)

(defmacro (bad-splice) : Expr
  `(begin
    1
    ,@(comptime.comptime-error "bad splice")))

(define (main) : i64
  (bad-splice))