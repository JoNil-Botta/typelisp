;; #9292 twin: part 0 moved out of the box, which is then returned.
(define (g) : (Box (Tuple (Box i32) (Box i32)))
  (let
    [b (box (tuple (box 1) (box 2)))]
    [c (tuple-ref (deref b) 0)]
    b))

(define (main) : i32
  (deref (tuple-ref (deref (g)) 1)))