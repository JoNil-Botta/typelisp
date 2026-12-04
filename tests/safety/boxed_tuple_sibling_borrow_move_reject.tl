;; #10486 twin: part 1 is borrowed; moving part 0 out consumes the whole box,
;; part 1 with it, while the borrow is still live.
(define (g) : i32
  (let
    [b (box (tuple (box 1) (box 2)))]
    [p (& (tuple-ref (deref b) 1))]
    (match b
      [(box (tuple c _)) (+ (deref c) (deref (deref p)))])))

(define (main) : i32
  (g))