;; #7063 red-team control: An out-of-range shift count guarded inside a loop is not hoisted past its guard.
(define (f [k : i64] [n : i64]) : i64
  (let
    [s : i64 0]
    [i : i64 0]
    (while (< i n)
      (if (< k 64)
        (set! s (+ s (shl i k)))
        (set! s (+ s 1)))
      (set! i (+ i 1)))
    s))

(define (main) : i64
  (+ (f 70 5) (f 2 4)))