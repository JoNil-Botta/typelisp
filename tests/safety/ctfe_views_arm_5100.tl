(define (main) : i64
  (comptime
    (let
      [n : i64 0]
      (while (< n 5100)
        (match true
          [true (set! n (+ n 1))]
          [false unit]))
      n)))