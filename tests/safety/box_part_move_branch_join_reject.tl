;; #9292 twin: one branch moves part 0 out, the other moves the whole box;
;; after the join part 1 may be gone with the box.
(define (g [flag : bool]) : i32
  (let
    [b (box (tuple (box 1) (box 2)))]
    (if flag
      (let
        [c (tuple-ref (deref b) 0)]
        (deref c))
      (let
        [b2 b]
        0))
    (deref (tuple-ref (deref b) 1))))

(define (main) : i32
  (g true))