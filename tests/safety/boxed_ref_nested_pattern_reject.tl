;; #10433: a `box` pattern nested in a tuple pattern moves the `&mut` out of
;; the box, so it writes the referent that `p` reborrows while `p` is live.
(define (set3 [p : (&mut i64)]) : unit
  (set! (deref p) 3))

(define (g [y : (&mut t i64)] [z : (&mut t i64)]) : i64
  (let
    [t (tuple (box y) z)]
    [p (&mut (deref (deref (tuple-ref t 0))))]
    (match t
      [(tuple (box c) d)
        (begin
          (set! (deref c) 5)
          (set3 p)
          (deref c))])))

(define (main) : i64
  (let
    [s : i64 1]
    [u : i64 1]
    (g (&mut s) (&mut u))))