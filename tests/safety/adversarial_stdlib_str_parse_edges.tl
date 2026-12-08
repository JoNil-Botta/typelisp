;; #7063 adversarial stdlib: parse-i64 at the i64 limits, overflow, empty and lone minus.
(import stdlib.string)

(define (main) : i64
  (let
    [ok-min : bool
      (match (string.parse-i64 "-9223372036854775808")
        [(string.ResultParseI64.OkParseI64 v) (= v -9223372036854775808)]
        [_ false])]
    [ok-max : bool
      (match (string.parse-i64 "9223372036854775807")
        [(string.ResultParseI64.OkParseI64 v) (= v 9223372036854775807)]
        [_ false])]
    [over : bool
      (match (string.parse-i64 "9223372036854775808")
        [(string.ResultParseI64.OkParseI64 _) true]
        [_ false])]
    [under : bool
      (match (string.parse-i64 "-9223372036854775809")
        [(string.ResultParseI64.OkParseI64 _) true]
        [_ false])]
    [empty : bool
      (match (string.parse-i64 "")
        [(string.ResultParseI64.OkParseI64 _) true]
        [_ false])]
    [dash : bool
      (match (string.parse-i64 "-")
        [(string.ResultParseI64.OkParseI64 _) true]
        [_ false])]
    [huge : bool
      (match (string.parse-i64 "99999999999999999999999999999")
        [(string.ResultParseI64.OkParseI64 _) true]
        [_ false])]
    (if (and
      ok-min
      ok-max
      (not over)
      (not under)
      (not empty)
      (not dash)
      (not huge))
      42
      1)))