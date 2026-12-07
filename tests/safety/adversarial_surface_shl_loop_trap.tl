;; A loop-carried shift count traps when it reaches the width.
(define (main) : i64
  (let
    [acc : i64 0]
    [i : i64 0]
    (while (< i 100)
      (set! acc (bit-or acc (shl 1 i)))
      (set! i (+ i 1)))
    (bit-and acc 1)))