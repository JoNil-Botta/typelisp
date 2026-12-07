;; A variant qualified with another enum is not the declared return enum.
(defenum C
  (A i64)
  (B))

(defenum D
  (B)
  (A i64))

(define (mk) : D
  (C.A 20))

(define (main) : i64
  (match (mk)
    [(A n) n]
    [B 1]))