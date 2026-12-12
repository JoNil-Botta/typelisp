(define (main) : i64
  (comptime
    (let
      [n : i64 0]
      (while (< n 5881)
        (set! n (+ n (string-length "x"))))
      n)))