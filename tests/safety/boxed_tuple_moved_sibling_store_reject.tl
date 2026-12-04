;; #10486 twin: the `box` pattern moved part 0 out, consuming the box; part 1
;; of the consumed box is stored afterwards.
(define (g) : i32
  (let
    [b (box (tuple (box 1) (box 2)))]
    (match b
      [(box (tuple c _))
        (begin
          (set! (tuple-ref (deref b) 1) (box 5))
          (deref c))])))

(define (main) : i32
  (g))