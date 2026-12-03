;; #10433: the reborrow of the boxed reference's referent is dead before the
;; reference moves out of the box, so the move is accepted (exit 5).
(define (set3 [p : (&mut i64)]) : unit
  (set! (deref p) 3))

(define (g [y : (&mut t i64)]) : i64
  (let
    [b (box y)]
    [p (&mut (deref (deref b)))]
    [_done : unit (set3 p)]
    [c (deref b)]
    (set! (deref c) 5)
    (deref c)))

(define (main) : i64
  (let
    [s : i64 1]
    (g (&mut s))))