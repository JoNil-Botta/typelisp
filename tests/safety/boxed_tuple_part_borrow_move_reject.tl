;; #10486 twin: part 0 is borrowed, then moved out by the `box` pattern while
;; the borrow is still live.
(define (g) : i32
  (let
    [b (box (tuple (box 1) (box 2)))]
    [p (& (tuple-ref (deref b) 0))]
    (match b
      [(box (tuple c _)) (+ (deref c) (deref (deref p)))])))

(define (main) : i32
  (g))