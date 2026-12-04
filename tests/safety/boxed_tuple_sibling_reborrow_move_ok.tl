;; #10486: moving part 0 out of the boxed tuple by projection consumes the box
;; but takes only part 0's reference; `p` reborrows part 1's referent and stays
;; usable (exit 42).
(define (g [y : (&mut t i64)] [z : (&mut t i64)]) : i64
  (let
    [b (box (tuple y z))]
    [p (&mut (deref (tuple-ref (deref b) 1)))]
    [c (tuple-ref (deref b) 0)]
    (set! (deref c) 5)
    (set! (deref p) 3)
    (+ (deref c) (deref p))))

(define (main) : i64
  (let
    [s : i64 0]
    [u : i64 0]
    (+ (g (&mut s) (&mut u)) 34)))