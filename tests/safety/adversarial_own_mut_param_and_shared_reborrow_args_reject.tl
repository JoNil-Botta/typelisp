;; A &mut parameter must not be passed as both &mut and & arguments.
(define (h [a : (&mut i64)] [b : (& i64)]) : i64
  (set! (deref a) 7)
  (deref b))

(define (f [m : (&mut i64)]) : i64
  (h m m))

(define (main) : i64
  (let
    [x : i64 0]
    (f (&mut x))))