;: Reassigning a reference parameter from another of a shorter lifetime, then
;: returning it.
(define (pick [x : (& a i64)] [y : (& b i64)] [n : i64]) : (& a i64)
  (when (> n 0) (set! x y))
  x)

(define (main) : i64
  (let
    [one : i64 1]
    [two : i64 2]
    (deref (pick (& one) (& two) 1))))