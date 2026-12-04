(import stdlib.vector)
(import (vector.vector i64))

(defmacro (twice [e : Expr]) : Expr
  `(+ ,e ,e))

(define (count) : i64
  (let
    [v : Vec (new)]
    (push! v 1)
    (twice (len (& v)))))