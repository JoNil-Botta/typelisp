;; #10433: the reborrow of the referent is dead before `(box (tuple c d))` moves
;; a tuple of `&mut` out of the box, so the match is accepted (exit 5).
(define (g [y : (&mut t i64)] [z : (&mut t i64)]) : i64
  (let
    [b (box (tuple y z))]
    [p (&mut (deref (tuple-ref (deref b) 0)))]
    [_done : unit (set! (deref p) 3)]
    (match b
      [(box (tuple c d))
        (begin
          (set! (deref c) 5)
          (deref c))])))

(define (main) : i64
  (let
    [s : i64 1]
    [u : i64 1]
    (g (&mut s) (&mut u))))