(import stdlib.io)

(define visits : i64
  0)

(define (mark [n : i64]) : i64
  (set! visits (+ (* visits 10) n))
  (io.print "<{}>" n)
  n)

(define (main) : i64
  (io.println "{1}/{0}/{1}" (mark 1) (mark 2))
  (with-arena scratch (io.println "{1}/{0}/{1}" (mark 3) (mark 4)))
  (if (= visits 1234)
    0
    1))