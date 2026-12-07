;; A shared call result must not be passed beside a &mut of its owner.
(define (first [x : (& (Array i64 2))]) : (& i64)
  (& (array-ref (deref x) 0)))

(define (write [x : (&mut (Array i64 2))] [r : (& i64)]) : i64
  (set! (array-ref (deref x) 0) 5)
  (deref r))

(define (main) : i64
  (let
    [xs : (Array i64 2) (array 1 2)]
    (write (&mut xs) (first (& xs)))))