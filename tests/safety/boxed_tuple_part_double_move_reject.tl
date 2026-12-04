;; #10486 twin: part 0 is moved out of the box twice.
(define (g [y : (&mut t i64)] [z : (&mut t i64)]) : i64
  (let
    [b (box (tuple y z))]
    [c (tuple-ref (deref b) 0)]
    [d (tuple-ref (deref b) 0)]
    (set! (deref c) 1)
    (set! (deref d) 2)
    0))

(define (main) : i64
  (let
    [s : i64 0]
    [u : i64 0]
    (g (&mut s) (&mut u))))