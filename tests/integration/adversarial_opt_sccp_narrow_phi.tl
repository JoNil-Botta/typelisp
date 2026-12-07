;; #7063 red-team control: A u8 loop-carried value that wraps past 255 is not folded as if it stayed large.
(define (main) : i64
  (let
    [x : u8 (cast 250 : u8)]
    [i : i64 0]
    [hit : i64 0]
    (while (< i 10)
      (set! x (+ x (cast 1 : u8)))
      (when (< x (cast 5 : u8)) (set! hit (+ hit 1)))
      (set! i (+ i 1)))
    (+ hit (* 10 (cast x : i64)))))