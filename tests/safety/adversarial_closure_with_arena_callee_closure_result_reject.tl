;; A closure built by a callee inside with-arena is the with-arena result.
(define (mk [n : i64]) : (-> i64)
  (lambda () : i64
    n))

(define (main) : i64
  (let
    [f : (-> i64) (with-arena phase (mk 42))]
    (f)))