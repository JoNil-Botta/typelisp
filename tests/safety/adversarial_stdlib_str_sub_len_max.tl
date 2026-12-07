;; #7063 adversarial stdlib: substring with len i64-max traps.
(import stdlib.string)

(define (main) : i64
  (string.string-length (& (string.substring "hello" 1 9223372036854775807))))