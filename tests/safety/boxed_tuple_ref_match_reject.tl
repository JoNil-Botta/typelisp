;; #10433: matching `(box (tuple c d))` moves a tuple of `&mut` out of the box,
;; so it writes the referent that `p` reborrows while `p` is still live.
(define (g [y : (&mut t i64)] [z : (&mut t i64)]) : i64
  (let
    [b (box (tuple y z))]
    [p (&mut (deref (tuple-ref (deref b) 0)))]
    (match b
      [(box (tuple c d))
        (begin
          (set! (deref c) 5)
          (set! (deref p) 3)
          (deref c))])))

(define (main) : i64
  (let
    [s : i64 1]
    [u : i64 1]
    (g (&mut s) (&mut u))))