;; An enum value cannot be cast to an integer.
(defenum C
  (A)
  (B))

(define (main) : i64
  (cast B : i64))