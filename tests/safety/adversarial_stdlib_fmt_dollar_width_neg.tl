;; #7063 adversarial stdlib: a negative dynamic format width traps.
(import stdlib.format)
(import stdlib.string)

(define (main) : i64
  (let
    [w : i64 -5]
    (+ 39 (string.string-length (& (format.format "{:>1$}" "abc" w))))))