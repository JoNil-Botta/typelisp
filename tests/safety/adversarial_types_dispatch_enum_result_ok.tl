;; A defdispatch over enum-returning variants returns the variant the selected body built.
(defenum C
  (A i64)
  (B))

(define (fs [x : i64]) : C
  (C.A x))

(define (fa [x : i64]) : C
  (C.A x))

(defdispatch f (scalar fs) (avx2 fa))

(define (main) : i64
  (match (f 6)
    [(A n) n]
    [B 0]))