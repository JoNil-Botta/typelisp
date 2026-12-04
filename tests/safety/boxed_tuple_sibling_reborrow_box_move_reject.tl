;; #10486 twin: `p` reborrows part 1's referent, and moving the whole box takes
;; part 1's `&mut` with it while `p` is still live.
(define (g [y : (&mut t i64)] [z : (&mut t i64)]) : i64
  (let
    [b (box (tuple y z))]
    [p (&mut (deref (tuple-ref (deref b) 1)))]
    [b2 b]
    (set! (deref p) 3)
    (deref p)))

(define (main) : i64
  (let
    [s : i64 0]
    [u : i64 0]
    (g (&mut s) (&mut u))))