;; #9292: moving part 0 out by projection leaves the box partly moved; part 1
;; is still there to read afterwards (exit 3).
(define (g) : i32
  (let
    [b (box (tuple (box 1) (box 2)))]
    [c (tuple-ref (deref b) 0)]
    (+ (deref c) (deref (tuple-ref (deref b) 1)))))

(define (main) : i32
  (g))