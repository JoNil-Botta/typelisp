;; A division whose result is unused still traps.
(define g : i64
  0)

(define (main) : i64
  (let
    [x (/ 10 g)]
    7))