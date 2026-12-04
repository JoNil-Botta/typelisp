;; #9292: part 1 is borrowed; the `box` pattern moves only part 0 out, as a
;; tuple pattern does, so the borrow stays valid (exit 3).
(define (g) : i32
  (let
    [b (box (tuple (box 1) (box 2)))]
    [p (& (tuple-ref (deref b) 1))]
    (match b
      [(box (tuple c _)) (+ (deref c) (deref (deref p)))])))

(define (main) : i32
  (g))