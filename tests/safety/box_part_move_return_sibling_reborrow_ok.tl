;; #9292: part 0 moves out of the boxed tuple, and a reborrow of part 1's
;; referent is returned (exit 42).
(define (g [y : (&mut t i64)] [z : (&mut t i64)]) : (&mut t i64)
  (let
    [b (box (tuple y z))]
    [c (tuple-ref (deref b) 0)]
    (set! (deref c) 5)
    (&mut (deref (tuple-ref (deref b) 1)))))

(define (k [y : (&mut t i64)] [z : (&mut t i64)]) : unit
  (set! (deref (g y z)) 37))

(define (main) : i64
  (let
    [s : i64 0]
    [u : i64 0]
    (k (&mut s) (&mut u))
    (+ s u)))