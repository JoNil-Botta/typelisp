;; #7063 red-team control: A remainder by zero in a loop that runs zero times does not trap.
(define (f [d : i64] [n : i64]) : i64
  (let
    [s : i64 0]
    [i : i64 0]
    (while (< i n)
      (set! s (+ s (% i d)))
      (set! i (+ i 1)))
    s))

(define (main) : i64
  (+ (f 0 0) (f 3 7)))