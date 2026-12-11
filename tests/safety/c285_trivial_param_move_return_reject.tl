;: An owned parameter moved on one branch of a scalar condition, then returned:
;: it may already be moved.
(define (eat [b : (Box i64)]) : i64
  (deref b))

(define (pick [b : (Box i64)] [n : i64]) : (Box i64)
  (let
    [_v : i64
      (if (> n 0)
        (eat b)
        n)]
    b))

(define (main) : i64
  (deref (pick (box 42) 1)))