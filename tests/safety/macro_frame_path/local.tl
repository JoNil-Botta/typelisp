(defmacro (local-add [delta : Expr]) : Expr
  `(let
    [total : i64 0]
    (+= total ,delta)
    total))

(define (main) : i64
  (local-add "x"))