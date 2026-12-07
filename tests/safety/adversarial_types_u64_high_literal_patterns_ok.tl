;; u64 literal patterns at and above 2^63 match by unsigned value.
(define (f [x : u64]) : i64
  (match x
    [18446744073709551615 1]
    [9223372036854775808 2]
    [_ 0]))

(define (main) : i64
  (+ (f (cast -1 : u64)) (f (cast -9223372036854775808 : u64))))