;; A &mut element and a & of its array must not be passed together.
(define (f [e : (&mut i64)] [xs : (& (Array i64 2))]) : i64
  (set! (deref e) 5)
  (array-ref (deref xs) 0))

(define (main) : i64
  (let
    [xs : (Array i64 2) (array 1 2)]
    (f (&mut (array-ref xs 0)) (& xs))))