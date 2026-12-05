;; #9292 twin: part 1 is borrowed, and the whole box moves while the borrow is
;; still live.
(define (g) : i32
  (let
    [b (box (tuple (box 1) (box 2)))]
    [p (& (tuple-ref (deref b) 1))]
    [b2 b]
    (deref (deref p))))

(define (main) : i32
  (g))