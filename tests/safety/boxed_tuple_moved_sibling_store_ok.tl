;; #9292: the `box` pattern moved part 0 out, leaving the box partly moved;
;; part 1 is stored afterwards and read back (exit 6).
(define (g) : i32
  (let
    [b (box (tuple (box 1) (box 2)))]
    (match b
      [(box (tuple c _))
        (begin
          (set! (tuple-ref (deref b) 1) (box 5))
          (+ (deref c) (deref (tuple-ref (deref b) 1))))])))

(define (main) : i32
  (g))