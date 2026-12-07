;; An integer cannot be cast to an enum.
(defenum C
  (A)
  (B))

(define (main) : i64
  (match (cast 1 : C)
    [A 1]
    [B 2]))