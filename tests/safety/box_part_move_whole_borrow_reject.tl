;; #9292 twin: part 0 moved out of the box; the whole contents are borrowed
;; afterwards.
(define (g) : i32
  (let
    [b (box (tuple (box 1) (box 2)))]
    [c (tuple-ref (deref b) 0)]
    [r (& (deref b))]
    (+ (deref c) (deref (tuple-ref (deref r) 1)))))

(define (main) : i32
  (g))