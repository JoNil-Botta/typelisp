;; #9292 twin: each iteration moves part 0 out of the same box; the second
;; iteration finds it gone.
(define (g) : i32
  (let
    [b (box (tuple (box 1) (box 2)))]
    [sum : i32 0]
    [i : i64 0]
    (while (< i 2)
      (let
        [c (tuple-ref (deref b) 0)]
        (set! sum (+ sum (deref c))))
      (set! i (+ i 1)))
    sum))

(define (main) : i32
  (g))