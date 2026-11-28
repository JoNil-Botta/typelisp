(defstruct Small
  (value i64))

(define (main) : i64
  (let
    [outer : Small (Small 0)]
    (with-arena
      r
      (let
        [n : (in r i64) 3]
        (set! outer (Small n))))
    0))