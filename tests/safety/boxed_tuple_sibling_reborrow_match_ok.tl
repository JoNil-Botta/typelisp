;; #10486: matching `(box (tuple c _))` moves only part 0 out of the box; `p`
;; reborrows the referent of part 1, which the pattern leaves in the box, so
;; both stay usable, as with a plain tuple (exit 42).
(define (g [y : (&mut t i64)] [z : (&mut t i64)]) : i64
  (let
    [b (box (tuple y z))]
    [p (&mut (deref (tuple-ref (deref b) 1)))]
    (match b
      [(box (tuple c _))
        (begin
          (set! (deref c) 5)
          (set! (deref p) 3)
          (+ (deref c) (deref p)))])))

(define (main) : i64
  (let
    [s : i64 0]
    [u : i64 0]
    (+ (g (&mut s) (&mut u)) 34)))