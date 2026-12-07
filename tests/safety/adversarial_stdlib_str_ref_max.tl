;; #7063 adversarial stdlib: char-at with index i64-max traps.
(import stdlib.string)

(define (main) : i64
  (cast (string.char-at "hello" 9223372036854775807) : i64))