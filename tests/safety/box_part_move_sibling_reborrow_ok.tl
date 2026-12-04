;; #9292: part 0 moves out of the boxed tuple; part 1 is still in the box, so
;; a reborrow of its referent taken afterwards is fine (exit 42).
(define (g [y : (&mut t i64)] [z : (&mut t i64)]) : i64
  (let
    [b (box (tuple y z))]
    [c (tuple-ref (deref b) 0)]
    [p (&mut (deref (tuple-ref (deref b) 1)))]
    (set! (deref c) 5)
    (set! (deref p) 3)
    (+ (deref c) (deref p))))

(define (main) : i64
  (let
    [s : i64 0]
    [u : i64 0]
    (+ (g (&mut s) (&mut u)) 34)))