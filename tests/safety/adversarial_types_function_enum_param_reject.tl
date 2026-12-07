;; A function over one enum is not a function over another enum with identical variants.
(defenum C
  (A i64)
  (B))

(defenum D
  (A i64)
  (B))

(define (fc [c : C]) : i64
  (match c
    [(A n) n]
    [B 0]))

(define (use [f : (-> D i64)]) : i64
  (f (D.A 3)))

(define (main) : i64
  (use fc))