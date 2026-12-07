;; #7063 adversarial stdlib: a huge dynamic float precision traps before allocating.
(import stdlib.format)
(import stdlib.string)

(define (main) : i64
  (let
    [p : i64 9223372036854775807]
    (string.string-length (& (format.format "{:.*}" p 1.5)))))