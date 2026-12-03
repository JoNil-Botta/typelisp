;; #10433: the reborrow through the boxed tuple is dead before the tuple moves
;; out of the box, so the move is accepted (exit 5).
(define (set3 [p : (&mut i64)]) : unit
  (set! (deref p) 3))

(define (g [y : (&mut t i64)] [z : (&mut t i64)]) : i64
  (let
    [b (box (tuple y z))]
    [p (&mut (deref (tuple-ref (deref b) 0)))]
    [_done : unit (set3 p)]
    [c (deref b)]
    (set! (deref (tuple-ref c 0)) 5)
    (deref (tuple-ref c 0))))

(define (main) : i64
  (let
    [s : i64 1]
    [u : i64 1]
    (g (&mut s) (&mut u))))