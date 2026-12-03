;; #10433: the whole box holding a `&mut` moves after the last use of the
;; reborrow of its referent, so the move is accepted (exit 5).
(define (set3 [p : (&mut i64)]) : unit
  (set! (deref p) 3))

(define (g [y : (&mut t i64)]) : i64
  (let
    [b (box y)]
    [p (&mut (deref (deref b)))]
    [_done : unit (set3 p)]
    [c b]
    (set! (deref (deref c)) 5)
    (deref (deref c))))

(define (main) : i64
  (let
    [s : i64 1]
    (g (&mut s))))