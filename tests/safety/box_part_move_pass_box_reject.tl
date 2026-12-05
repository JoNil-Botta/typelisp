;; #9292 twin: part 0 moved out of the box, which is then passed by value.
(define (take [b : (Box (Tuple (Box i32) (Box i32)))]) : i32
  0)

(define (g) : i32
  (let
    [b (box (tuple (box 1) (box 2)))]
    [c (tuple-ref (deref b) 0)]
    (+ (deref c) (take b))))

(define (main) : i32
  (g))