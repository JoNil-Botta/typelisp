;; #8750 soundness guard: a mutable global borrow cannot smuggle out under a param lifetime.
(define g : i64
  42)

(define (leak [x : (& a i64)]) : (& a i64)
  (& g))

(define (main) : i64
  0)