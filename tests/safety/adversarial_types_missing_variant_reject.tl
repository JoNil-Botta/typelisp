;; A top-level match that omits a variant is rejected.
(defenum C
  (A)
  (B)
  (D))

(define (f [c : C]) : i64
  (match c
    [A 1]
    [B 2]))

(define (main) : i64
  (f D))