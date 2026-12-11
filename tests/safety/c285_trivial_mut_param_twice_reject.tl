;: A scalar-result body passing one mutable reference parameter twice to a
;: call: the second argument conflicts with the first.
(define (both [a : (&mut i64)] [b : (&mut i64)]) : i64
  (set! (deref a) 1)
  (set! (deref b) 2)
  (deref a))

(define (twice [m : (&mut i64)]) : i64
  (both m m))

(define (main) : i64
  (let
    [v : i64 0]
    (twice (&mut v))))