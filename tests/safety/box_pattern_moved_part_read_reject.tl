;; #9292 twin: the `box` pattern moved part 0 out; part 0 is read from the box
;; afterwards.
(define (g) : i32
  (let
    [b (box (tuple (box 1) (box 2)))]
    (match b
      [(box (tuple c _)) (+ (deref c) (deref (tuple-ref (deref b) 0)))])))

(define (main) : i32
  (g))