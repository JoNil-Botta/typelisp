(import stdlib.string)

(define (main) : i64
  (unless
    (match (string.parse-i64 "-9223372036854775808")
      [(OkParseI64 n) (= n (- -9223372036854775807 1))]
      [_ false])
    (return 1))
  (unless
    (match (string.parse-i64 "+9223372036854775807")
      [(OkParseI64 n) (= n 9223372036854775807)]
      [_ false])
    (return 2))
  (unless
    (match (string.parse-i64 "-")
      [(ErrParseI64 (ParseI64Empty)) true]
      [_ false])
    (return 3))
  (unless
    (match (string.parse-i64 "9223372036854775808")
      [(ErrParseI64 (ParseI64Overflow)) true]
      [_ false])
    (return 4))
  (unless
    (match (string.parse-i64 "-9223372036854775809x")
      [(ErrParseI64 (ParseI64InvalidDigit offset)) (= offset 20)]
      [_ false])
    (return 5))
  42)