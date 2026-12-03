;; #10433: the reborrow of the referent is dead before `(box c)` moves
;; the `&mut` out of the box, so the match is accepted (exit 5).
(define (g [y : (&mut t i64)]) : i64
  (let
    [b (box y)]
    [p (&mut (deref (deref b)))]
    [_done : unit (set! (deref p) 3)]
    (match b
      [(box c)
        (begin
          (set! (deref c) 5)
          (deref c))])))

(define (main) : i64
  (let
    [s : i64 1]
    (g (&mut s))))