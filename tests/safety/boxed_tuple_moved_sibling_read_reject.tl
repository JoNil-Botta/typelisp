;; #10486 twin: moving part 0 out by projection consumes the box; part 1 is
;; read from it afterwards.
(define (g) : i32
  (let
    [b (box (tuple (box 1) (box 2)))]
    [c (tuple-ref (deref b) 0)]
    (+ (deref c) (deref (tuple-ref (deref b) 1)))))

(define (main) : i32
  (g))