(defstruct Label
  (text String))

(define (different? [a : Label] [b : Label]) : bool
  (!= a b))

(define (main) : i64
  0)