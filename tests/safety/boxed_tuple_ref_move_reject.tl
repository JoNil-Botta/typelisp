;; #10433: moving a tuple of `&mut` out of a box takes the reference whose
;; referent `p` reborrows while `p` is still live.
(define (set3 [p : (&mut i64)]) : unit
  (set! (deref p) 3))

(define (g [y : (&mut t i64)] [z : (&mut t i64)]) : i64
  (let
    [b (box (tuple y z))]
    [p (&mut (deref (tuple-ref (deref b) 0)))]
    [c (deref b)]
    (set! (deref (tuple-ref c 0)) 5)
    (set3 p)
    (deref (tuple-ref c 0))))

(define (main) : i64
  (let
    [s : i64 1]
    [u : i64 1]
    (g (&mut s) (&mut u))))