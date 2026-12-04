;; #10486 twin: `p` reborrows part 0's referent, and the `box` pattern moves
;; part 0's `&mut` out while `p` is still live.
(define (g [y : (&mut t i64)] [z : (&mut t i64)]) : i64
  (let
    [b (box (tuple y z))]
    [p (&mut (deref (tuple-ref (deref b) 0)))]
    (match b
      [(box (tuple c _))
        (begin
          (set! (deref c) 5)
          (set! (deref p) 3)
          (deref c))])))

(define (main) : i64
  (let
    [s : i64 0]
    [u : i64 0]
    (g (&mut s) (&mut u))))