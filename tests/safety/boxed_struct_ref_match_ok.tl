;; #10433: the reborrow of the referent is dead before `(box (H c))` moves
;; a struct holding a `&mut` out of the box, so the match is accepted (exit 5).
(defstruct H
  (:lifetimes t)
  (r (&mut t i64)))

(define (g [y : (&mut t i64)]) : i64
  (let
    [b (box (H y))]
    [p (&mut (deref (deref b).r))]
    [_done : unit (set! (deref p) 3)]
    (match b
      [(box (H c))
        (begin
          (set! (deref c) 5)
          (deref c))])))

(define (main) : i64
  (let
    [s : i64 1]
    (g (&mut s))))