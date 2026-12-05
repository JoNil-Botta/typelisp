;; #9292 twin: part 0 moved out of the box by projection is read from the box
;; afterwards.
(define (g) : i32
  (let
    [b (box (tuple (box 1) (box 2)))]
    [c (tuple-ref (deref b) 0)]
    (+ (deref c) (deref (tuple-ref (deref b) 0)))))

(define (main) : i32
  (g))