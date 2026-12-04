;; #9292: the `box` pattern moves part 0 out as a tuple pattern would; part 1
;; is still in the box and is read afterwards (exit 3).
(define (g) : i32
  (let
    [b (box (tuple (box 1) (box 2)))]
    (match b
      [(box (tuple c _)) (+ (deref c) (deref (tuple-ref (deref b) 1)))])))

(define (main) : i32
  (g))