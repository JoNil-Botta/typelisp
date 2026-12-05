(import stdlib.format)
(import stdlib.string)

(define (main) : i64
  (let
    [null : (Ptr i64) (ptr-null : (Ptr i64))]
    [address : String
      (unsafe
        (format.format "{:p}" null))]
    [quoted (format.format "{:?}" "a\n\"")]
    [empty (format.format "{:?}" "")]
    [field (format.format "{:>6.2}" "abcd")]
    (if (and
      (string.eq address "0x0")
      (string.eq quoted "\"a\\n\\\"\"")
      (string.eq empty "\"\"")
      (string.eq field "    ab"))
      42
      1)))