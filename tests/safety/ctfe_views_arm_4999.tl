(define (main) : i64
  (comptime
    (let
      [n : i64 0]
      (while (< n 4999)
        (match true
          [true (set! n (+ n 1))]
          [false unit]))
      n)))