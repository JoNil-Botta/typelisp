;; #8750 soundness guard (c): returning & of a mutable global as (& program T) must fail.
(define g : i64
  42)

(define (leak) : (& program i64)
  (& g))

(define (main) : i64
  0)