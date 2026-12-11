;: A scalar-shaped body with one owned parameter still has its moves checked:
;: the second call reads `b` after the first moved it.
(define (eat [b : (Box i64)]) : i64
  (deref b))

(define (twice [b : (Box i64)] [n : i64]) : i64
  (+ (eat b) (eat b) n))

(define (main) : i64
  (twice (box 20) 2))