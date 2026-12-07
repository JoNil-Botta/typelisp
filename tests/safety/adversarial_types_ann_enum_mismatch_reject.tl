;; `ann` does not convert one enum into another with the same variant names.
(defenum C
  (A)
  (B))

(defenum D
  (A)
  (B)
  (X))

(define (main) : i64
  (match (ann (C.A) : D)
    [A 1]
    [B 2]
    [X 3]))