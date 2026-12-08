;; #7063 adversarial stdlib: is-string-prefix-at at negative, past-end and i64 extreme starts.
(import stdlib.string)

(define (main) : i64
  (+
    (if (string.is-string-prefix-at "hello" "lo" 3)
      42
      0)
    (if (string.is-string-prefix-at "hello" "lo" 4)
      100
      0)
    (if (string.is-string-prefix-at "hello" "" 5)
      0
      100)
    (if (string.is-string-prefix-at "hello" "" 6)
      100
      0)
    (if (string.is-string-prefix-at "lo" "hello" 0)
      100
      0)
    (if (string.is-string-prefix-at "hello" "h" 9223372036854775807)
      100
      0)
    (if (string.is-string-prefix-at "hello" "h" -9223372036854775808)
      100
      0)
    (if (string.is-string-prefix-at "hello" "hello" -1)
      100
      0)))