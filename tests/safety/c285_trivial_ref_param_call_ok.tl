;: Shared reference parameters passed straight to calls, with scalar results,
;: are admitted and lowered exactly as before.
(define (get [r : (& i64)]) : i64
  (deref r))

(define (sum [a : (& i64)] [b : (& i64)] [n : i64]) : i64
  (when (= n 0) (return (get a)))
  (+ (get a) (get b) n))

(define (main) : i64
  (let
    [x : i64 10]
    [y : i64 30]
    (sum (& x) (& y) 2)))